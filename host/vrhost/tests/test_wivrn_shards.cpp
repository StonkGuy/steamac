// SPDX-License-Identifier: GPL-3.0-or-later
// WiVRn video shards on the wire (src/wivrn/video_shards.cpp): one encoded eye is captured on a loopback socket and
// compared byte for byte with the packets WiVRn's serializer gives for the same shards, on the stream socket (UDP, one
// datagram per shard, AES-128-CTR with the IV counter in front) and on the control socket (TCP, one length-prefixed
// packet, one continuous AES-128-CTR stream). A SHA-256 of the plaintext packets pins the bytes as the sender produced
// them before its send path was optimised (any change to the wire shows up here first). Last, both eyes are sent at
// once from two threads on one socket, as WivrnSession does now.
#include "check.h"

#include "wivrn/video_shards.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <openssl/evp.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>

#include <array>
#include <cstring>
#include <map>
#include <set>
#include <string>
#include <thread>
#include <vector>

using namespace vrhost;
namespace th = wivrn::to_headset;
using Bytes = std::vector<uint8_t>;

static std::array<uint8_t, 16> aes_key = {0x10, 0x21, 0x32, 0x43, 0x54, 0x65, 0x76, 0x87, 0x98, 0xa9, 0xba, 0xcb, 0xdc, 0xed, 0xfe, 0x0f};
static std::array<uint8_t, 8> recv_header = {1, 2, 3, 4, 5, 6, 7, 8};
static std::array<uint8_t, 8> send_header = {0xf1, 0xe2, 0xd3, 0xc4, 0xb5, 0xa6, 0x97, 0x88};
static std::array<uint8_t, 16> tcp_recv_iv = {9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9};
static std::array<uint8_t, 16> tcp_send_iv = {0xa0, 0xa1, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xab, 0xac, 0xad, 0xae, 0xaf};
static constexpr XrTime send_end_time = 4'444'444;

static Bytes eye_data(size_t n, uint32_t seed)
{
	Bytes d(n);
	for (auto & b: d)
	{
		seed = seed * 1664525u + 1013904223u;
		b = uint8_t(seed >> 24);
	}
	return d;
}

static th::video_stream_data_shard first_shard(uint8_t eye, uint64_t frame)
{
	th::video_stream_data_shard s{};
	s.stream_item_idx = eye;
	s.frame_idx = frame;
	s.shard_idx = 0;
	th::video_stream_data_shard::view_info_t vi{};
	vi.display_time = 123'456'789;
	for (int i = 0; i < 2; ++i)
	{
		vi.pose[i] = XrPosef{{0.1f * i, 0.2f, 0.3f, 0.9f}, {0.03f * i, 1.6f, -0.01f}};
		vi.fov[i] = XrFovf{-0.9f, 0.8f, 0.85f, -0.95f};
		vi.foveation[i].x = {120, 678, 120};
		vi.foveation[i].y = {130, 702, 130};
	}
	vi.alpha = false;
	s.view_info = vi;
	return s;
}

static constexpr th::video_stream_data_shard::timing_info_t timing{.encode_begin = 1000, .encode_end = 2000, .send_begin = 3000, .send_end = 0};

// The packets the sender must produce, built shard by shard with WiVRn's serializer (variant index + packet).
static std::vector<Bytes> reference_packets(th::video_stream_data_shard s, Bytes data, bool on_control)
{
	std::vector<Bytes> out;
	size_t max_payload = on_control ? std::numeric_limits<uint32_t>::max() : th::video_stream_data_shard::max_payload_size;
	size_t pos = 0;
	while (pos < data.size())
	{
		size_t room = max_payload - std::min(max_payload, wivrn::serialized_size(s.view_info));
		size_t n = std::min(room, data.size() - pos);
		th::video_stream_data_shard p = s;
		if (pos + n == data.size())
		{
			p.timing_info = timing;
			p.timing_info->send_end = send_end_time;
		}
		p.payload = {data.data() + pos, n};
		wivrn::serialization_packet sp;
		stream_socket::serialize(sp, p);
		Bytes flat;
		for (auto & span: static_cast<std::vector<std::span<uint8_t>> &>(sp))
			flat.insert(flat.end(), span.begin(), span.end());
		out.push_back(std::move(flat));
		pos += n;
		++s.shard_idx;
		s.view_info.reset();
	}
	return out;
}

static std::string sha256_hex(const std::vector<Bytes> & packets)
{
	EVP_MD_CTX * c = EVP_MD_CTX_new();
	EVP_DigestInit_ex(c, EVP_sha256(), nullptr);
	for (auto & p: packets)
	{
		uint32_t n = uint32_t(p.size());
		EVP_DigestUpdate(c, &n, sizeof n);
		EVP_DigestUpdate(c, p.data(), p.size());
	}
	unsigned char md[32];
	unsigned len = 0;
	EVP_DigestFinal_ex(c, md, &len);
	EVP_MD_CTX_free(c);
	std::string hex;
	char b[3];
	for (unsigned i = 0; i < len; ++i)
	{
		snprintf(b, sizeof b, "%02x", md[i]);
		hex += b;
	}
	return hex;
}

// AES-128-CTR, as WiVRn's crypto::encrypt_context (decrypting = encrypting)
static void ctr(EVP_CIPHER_CTX * c, std::span<uint8_t> d)
{
	int n = 0;
	REQUIRE(EVP_EncryptUpdate(c, d.data(), &n, d.data(), int(d.size())) == 1 and n == int(d.size()));
}

struct UdpPeer
{
	int fd = -1;
	sockaddr_in6 addr{};
	UdpPeer()
	{
		fd = socket(AF_INET6, SOCK_DGRAM, 0);
		REQUIRE(fd >= 0);
		int big = 8 << 20;
		setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &big, sizeof big);
		addr.sin6_family = AF_INET6;
		addr.sin6_addr = in6addr_loopback;
		REQUIRE(bind(fd, (sockaddr *)&addr, sizeof addr) == 0);
		socklen_t len = sizeof addr;
		getsockname(fd, (sockaddr *)&addr, &len);
	}
	~UdpPeer() { close(fd); }
	// datagrams until none arrives for timeout_ms
	std::vector<Bytes> receive(size_t want, int timeout_ms = 2000)
	{
		std::vector<Bytes> out;
		Bytes buf(4096);
		while (out.size() < want)
		{
			pollfd p{fd, POLLIN, 0};
			if (poll(&p, 1, timeout_ms) <= 0)
				break;
			ssize_t n = recv(fd, buf.data(), buf.size(), 0);
			if (n < 0)
				break;
			out.emplace_back(buf.begin(), buf.begin() + n);
		}
		return out;
	}
};

static uint64_t counter_of(const Bytes & d)
{
	uint64_t c;
	memcpy(&c, d.data(), sizeof c);
	return c;
}

static Bytes decrypt_datagram(const Bytes & d)
{
	std::array<uint8_t, 16> iv;
	memcpy(iv.data(), d.data(), 8);
	memcpy(iv.data() + 8, send_header.data(), 8);
	EVP_CIPHER_CTX * c = EVP_CIPHER_CTX_new();
	REQUIRE(EVP_EncryptInit_ex(c, EVP_aes_128_ctr(), nullptr, aes_key.data(), iv.data()) == 1);
	Bytes plain(d.begin() + 8, d.end());
	ctr(c, plain);
	EVP_CIPHER_CTX_free(c);
	return plain;
}

static std::unique_ptr<stream_socket> udp_sender(const UdpPeer & to, bool encrypted)
{
	auto s = std::make_unique<stream_socket>();
	s->connect(to.addr);
	if (encrypted)
		s->set_aes_key_and_ivs(aes_key, recv_header, send_header);
	return s;
}

static const std::function<XrTime()> fixed_now = [] { return send_end_time; };

static void udp_wire(bool encrypted, const char * golden)
{
	UdpPeer peer;
	auto sender = udp_sender(peer, encrypted);
	Bytes data = eye_data(200'000, 7);
	auto expect = reference_packets(first_shard(1, 42), data, false);
	CHECK(expect.size() == 144); // 200000 B: 1400 - view info on the first, then 1400 - 1 per datagram

	auto shard = first_shard(1, 42);
	Bytes sent = data;
	size_t n = send_video_shards(nullptr, sender.get(), shard, sent, timing, fixed_now);
	CHECK(n == data.size());
	CHECK(shard.shard_idx == expect.size() and not shard.view_info);
	auto got = peer.receive(expect.size());
	REQUIRE(got.size() == expect.size());
	std::vector<Bytes> plain;
	for (size_t i = 0; i < got.size(); ++i)
	{
		if (encrypted)
		{
			// one fresh counter per datagram, consecutive within the eye (the socket's counter is process wide)
			CHECK(counter_of(got[i]) == counter_of(got[0]) + i);
			plain.push_back(decrypt_datagram(got[i]));
		}
		else
			plain.push_back(got[i]);
		CHECK(plain.back() == expect[i]);
	}
	if (encrypted)
		CHECK(sent != data); // the payload was encrypted in place (UDP::send_raw)
	else
		CHECK(sent == data);
	std::string h = sha256_hex(plain);
	if (h != golden)
		fprintf(stderr, "udp %s plaintext sha256 %s, pinned %s\n", encrypted ? "aes" : "plain", h.c_str(), golden);
	CHECK(h == golden);
}

static void tcp_wire(bool encrypted, const char * golden)
{
	int lfd = socket(AF_INET6, SOCK_STREAM, 0);
	REQUIRE(lfd >= 0);
	sockaddr_in6 a{.sin6_family = AF_INET6, .sin6_addr = in6addr_loopback};
	REQUIRE(bind(lfd, (sockaddr *)&a, sizeof a) == 0 and listen(lfd, 1) == 0);
	socklen_t len = sizeof a;
	getsockname(lfd, (sockaddr *)&a, &len);
	control_socket sender{a};
	int rfd = accept(lfd, nullptr, nullptr);
	REQUIRE(rfd >= 0);
	if (encrypted)
		sender.set_aes_key_and_ivs(aes_key, tcp_recv_iv, tcp_send_iv);

	Bytes data = eye_data(150'000, 11);
	auto expect = reference_packets(first_shard(0, 7), data, true);
	CHECK(expect.size() == 1);
	size_t total = 0;
	for (auto & p: expect)
		total += 4 + p.size();

	size_t n = 0;
	std::thread t([&] {
		auto shard = first_shard(0, 7);
		Bytes sent = data;
		n = send_video_shards(&sender, nullptr, shard, sent, timing, fixed_now);
	});
	Bytes wire(total);
	CHECK(recv(rfd, wire.data(), wire.size(), MSG_WAITALL) == ssize_t(total));
	t.join();
	CHECK(n == data.size());
	if (encrypted)
	{
		EVP_CIPHER_CTX * c = EVP_CIPHER_CTX_new();
		REQUIRE(EVP_EncryptInit_ex(c, EVP_aes_128_ctr(), nullptr, aes_key.data(), tcp_send_iv.data()) == 1);
		ctr(c, wire);
		EVP_CIPHER_CTX_free(c);
	}
	std::vector<Bytes> plain;
	for (size_t pos = 0; pos + 4 <= wire.size();)
	{
		uint32_t sz;
		memcpy(&sz, wire.data() + pos, 4);
		REQUIRE(pos + 4 + sz <= wire.size());
		plain.emplace_back(wire.begin() + pos + 4, wire.begin() + pos + 4 + sz);
		pos += 4 + sz;
	}
	CHECK(plain == expect);
	std::string h = sha256_hex(plain);
	if (h != golden)
		fprintf(stderr, "tcp %s plaintext sha256 %s, pinned %s\n", encrypted ? "aes" : "plain", h.c_str(), golden);
	CHECK(h == golden);
	close(rfd);
	close(lfd);
}

// Both eyes from two threads at once on one encrypted stream socket (WivrnSession no longer serialises the eyes'
// sends): every datagram decrypts to one of the expected packets, each exactly once, in order per eye, and no IV
// counter is used twice.
static void concurrent_eyes()
{
	UdpPeer peer;
	auto sender = udp_sender(peer, true);
	constexpr int frames = 6;
	std::array<Bytes, 2> data{eye_data(100'000, 21), eye_data(90'000, 22)};
	std::map<Bytes, std::pair<int, size_t>> where; // plaintext -> (eye, position in the eye's packet sequence)
	std::array<size_t, 2> count{};
	for (int eye = 0; eye < 2; ++eye)
		for (int f = 0; f < frames; ++f)
			for (auto & p: reference_packets(first_shard(uint8_t(eye), 100 + f), data[eye], false))
				where[p] = {eye, count[eye]++};
	std::thread right([&] {
		for (int f = 0; f < frames; ++f)
		{
			auto shard = first_shard(1, 100 + f);
			Bytes d = data[1];
			send_video_shards(nullptr, sender.get(), shard, d, timing, fixed_now);
		}
	});
	for (int f = 0; f < frames; ++f)
	{
		auto shard = first_shard(0, 100 + f);
		Bytes d = data[0];
		send_video_shards(nullptr, sender.get(), shard, d, timing, fixed_now);
	}
	right.join();
	auto got = peer.receive(count[0] + count[1]);
	REQUIRE(got.size() == count[0] + count[1]);
	std::set<uint64_t> counters;
	std::array<size_t, 2> next{};
	for (auto & d: got)
	{
		counters.insert(counter_of(d));
		auto it = where.find(decrypt_datagram(d));
		REQUIRE(it != where.end());
		auto [eye, pos] = it->second;
		CHECK(pos == next[eye]);
		next[eye] = pos + 1;
		where.erase(it);
	}
	CHECK(where.empty() and counters.size() == got.size());
	CHECK(next[0] == count[0] and next[1] == count[1]);
}

int main()
{
	// plaintext bytes are the same with and without AES
	static const char * udp_golden = "3ee6922e7ea73b63fca74e6737d7ee3945671d12906717077e823d73b7020f2c";
	static const char * tcp_golden = "fbc9f1e28d02125a9282615344c20ad5447cc3ffa4b6287281e285dc57d394ec";
	udp_wire(false, udp_golden);
	udp_wire(true, udp_golden);
	tcp_wire(false, tcp_golden);
	tcp_wire(true, tcp_golden);
	concurrent_eyes();
	// Multi-batch UDP (>32 shards via sendmsg_x) & capped deserialization_error::hexdump
	{
		UdpPeer peer;
		auto sender = udp_sender(peer, true);
		Bytes big = eye_data(120'000, 99);
		auto expected = reference_packets(first_shard(0, 77), big, false);
		auto shard = first_shard(0, 77);
		Bytes send_copy = big;
		size_t sent = send_video_shards(nullptr, sender.get(), shard, send_copy, timing, fixed_now);
		CHECK(sent == big.size() and expected.size() > 32);
		auto got = peer.receive(expected.size());
		REQUIRE(got.size() == expected.size());
		for (size_t i = 0; i < expected.size(); ++i)
			CHECK(decrypt_datagram(got[i]) == expected[i]);

		// Non-blocking EAGAIN returns empty packet rather than throwing
		CHECK(not sender->receive().has_value());

		// Large malformed buffer hexdump is bounded (< 4 KiB)
		std::vector<uint8_t> huge(1024 * 1024, 0xab);
		wivrn::deserialization_error err(huge);
		CHECK(strlen(err.what()) < 4096 and strstr(err.what(), "1048576 bytes total") != nullptr);
	}
	// [M2] UDP batch receive (recvmsg_x / recvmmsg > 20 datagrams) & TCP buffer reuse
	{
		wivrn::UDP rx;
		sockaddr_in6 rx_addr{.sin6_family = AF_INET6, .sin6_addr = in6addr_loopback};
		rx.bind(rx_addr);
		rx.set_receive_buffer_size(4 << 20);
		socklen_t alen = sizeof rx_addr;
		REQUIRE(getsockname(rx.get_fd(), (sockaddr *)&rx_addr, &alen) == 0);

		wivrn::UDP tx;
		tx.connect(rx_addr);
		rx.set_aes_key_and_ivs(aes_key, send_header, recv_header);
		tx.set_aes_key_and_ivs(aes_key, recv_header, send_header);

		constexpr size_t burst = 40;
		std::vector<Bytes> payloads, tx_bufs;
		std::vector<wivrn::serialization_packet> pkts(burst);
		payloads.reserve(burst);
		tx_bufs.reserve(burst);
		for (size_t i = 0; i < burst; ++i)
		{
			payloads.push_back(eye_data(256 + i * 7, uint32_t(500 + i)));
			tx_bufs.push_back(payloads.back());
			pkts[i].write(std::span<uint8_t>(tx_bufs.back()));
		}
		size_t total = tx.send_many_raw(pkts);
		REQUIRE(total > 0);
		size_t got_n = 0;
		for (int polls = 0; got_n < burst && polls < 20;)
		{
			auto pkt = rx.receive_raw();
			if (pkt.initial_buffer.empty())
			{
				pollfd pfd{rx.get_fd(), POLLIN, 0};
				poll(&pfd, 1, 500);
				++polls;
				continue;
			}
			Bytes got(pkt.initial_buffer.begin(), pkt.initial_buffer.end());
			CHECK(got == payloads[got_n]);
			++got_n;
		}
		CHECK(got_n == burst);
		CHECK(rx.receive_raw().initial_buffer.empty());

		int lfd = socket(AF_INET6, SOCK_STREAM, 0);
		REQUIRE(lfd >= 0);
		sockaddr_in6 ta{.sin6_family = AF_INET6, .sin6_addr = in6addr_loopback};
		REQUIRE(bind(lfd, (sockaddr *)&ta, sizeof ta) == 0 and listen(lfd, 1) == 0);
		socklen_t tlen = sizeof ta;
		getsockname(lfd, (sockaddr *)&ta, &tlen);
		wivrn::TCP tcp_tx{ta};
		int arfd = accept(lfd, nullptr, nullptr);
		REQUIRE(arfd >= 0);
		close(lfd);
		wivrn::TCP tcp_rx{arfd};
		tcp_tx.set_aes_key_and_ivs(aes_key, tcp_recv_iv, tcp_send_iv);
		tcp_rx.set_aes_key_and_ivs(aes_key, tcp_send_iv, tcp_recv_iv);

		for (size_t i = 0; i < 4; ++i)
		{
			Bytes msg = eye_data(12 * 1024 + i * 17, uint32_t(900 + i));
			Bytes wire = msg;
			wivrn::serialization_packet sp;
			sp.write(std::span<uint8_t>(wire));
			tcp_tx.send_raw(std::move(sp));
			Bytes got;
			while (got.empty())
			{
				auto pkt = tcp_rx.receive_raw();
				if (!pkt.initial_buffer.empty())
					got.assign(pkt.initial_buffer.begin(), pkt.initial_buffer.end());
			}
			CHECK(got == msg);
		}
	}
	return test_result("wivrn_shards");
}
