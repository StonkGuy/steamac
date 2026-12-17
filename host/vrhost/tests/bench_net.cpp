// SPDX-License-Identifier: GPL-3.0-or-later
// Microbenchmark of the two network senders, per frame, on loopback with a reader draining the other end:
//   wivrn_udp_send_200KB_{aes128ctr,plain}   one 200 KiB eye through send_video_shards on the stream (UDP) socket
//   udp_send_floor_147x1416B                 as many bare send() calls of the same datagram size (syscall floor)
//   wivrn_two_eyes_2x100KB_aes_{serialized,concurrent}   two eyes sent from two threads, one after the other under one
//                                            mutex (as WivrnSession held cnx_mutex across a send) or at the same time
//   vd_tcp_frame_200KB_{aes256cbc,plain}     one frame (2 x 100 KiB eyes) through vd::send_video_frame on a Channel
// Usage: bench_net [--frames N] [--rounds R] [--filter substring]. Prints "name p50_us p99_us" per workload and round.
// Not run by ctest except as a short smoke run (bench_net_smoke).
#include "vd/vd_channel.h"
#include "vd/vd_wire.h"
#include "wivrn/video_shards.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

using namespace vrhost;
namespace th = wivrn::to_headset;
using Clock = std::chrono::steady_clock;
using Bytes = std::vector<uint8_t>;

static int frames = 300;
static int warmup = 20;
static auto frame_gap = std::chrono::microseconds(3000); // lets the loopback reader drain between frames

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

static void report(const char * name, std::vector<double> us)
{
	std::sort(us.begin(), us.end());
	auto pct = [&](double p) { return us[std::min(us.size() - 1, size_t(p * double(us.size() - 1) + 0.5))]; };
	printf("%-44s p50 %9.2f us  p99 %9.2f us  (n=%zu)\n", name, pct(0.5), pct(0.99), us.size());
	fflush(stdout);
}

// ---- WiVRn ----
struct UdpSink
{
	int fd = -1;
	sockaddr_in6 addr{};
	std::atomic<bool> stop{false};
	std::thread reader;
	UdpSink()
	{
		fd = socket(AF_INET6, SOCK_DGRAM, 0);
		int big = 8 << 20;
		setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &big, sizeof big);
		addr.sin6_family = AF_INET6;
		addr.sin6_addr = in6addr_loopback;
		bind(fd, (sockaddr *)&addr, sizeof addr);
		socklen_t len = sizeof addr;
		getsockname(fd, (sockaddr *)&addr, &len);
		reader = std::thread([this] {
			uint8_t buf[4096];
			while (not stop)
			{
				pollfd p{fd, POLLIN, 0};
				if (poll(&p, 1, 50) > 0)
					while (recv(fd, buf, sizeof buf, MSG_DONTWAIT) > 0)
						;
			}
		});
	}
	~UdpSink()
	{
		stop = true;
		reader.join();
		close(fd);
	}
};

static th::video_stream_data_shard first_shard(uint8_t eye, uint64_t frame)
{
	th::video_stream_data_shard s{};
	s.stream_item_idx = eye;
	s.frame_idx = frame;
	th::video_stream_data_shard::view_info_t vi{};
	vi.display_time = 1;
	for (int i = 0; i < 2; ++i)
	{
		vi.pose[i] = XrPosef{{0, 0, 0, 1}, {0, 1.6f, 0}};
		vi.fov[i] = XrFovf{-0.9f, 0.8f, 0.85f, -0.95f};
		vi.foveation[i].x = {1836};
		vi.foveation[i].y = {1924};
	}
	s.view_info = vi;
	return s;
}

static const std::function<XrTime()> headset_now = [] { return XrTime(Clock::now().time_since_epoch().count()); };
static constexpr th::video_stream_data_shard::timing_info_t timing{};

// The floor under wivrn_udp_send_200KB: the same number of datagrams of the same size, one send() each.
static void udp_floor(const char * name)
{
	UdpSink sink;
	int fd = socket(AF_INET6, SOCK_DGRAM, 0);
	connect(fd, (sockaddr *)&sink.addr, sizeof sink.addr);
	Bytes d(1416);
	size_t count = (200 * 1024 + 1398) / 1399;
	std::vector<double> us;
	for (int f = 0; f < warmup + frames; ++f)
	{
		auto t0 = Clock::now();
		for (size_t i = 0; i < count; ++i)
			send(fd, d.data(), d.size(), 0);
		auto t1 = Clock::now();
		if (f >= warmup)
			us.push_back(std::chrono::duration<double, std::micro>(t1 - t0).count());
		std::this_thread::sleep_for(frame_gap);
	}
	close(fd);
	report(name, us);
}

static void wivrn_one_eye(const char * name, bool aes)
{
	UdpSink sink;
	stream_socket s;
	s.connect(sink.addr);
	std::array<uint8_t, 16> key{1, 2, 3};
	std::array<uint8_t, 8> rh{4}, sh{5};
	if (aes)
		s.set_aes_key_and_ivs(key, rh, sh);
	Bytes data = eye_data(200 * 1024, 3);
	std::vector<double> us;
	for (int f = 0; f < warmup + frames; ++f)
	{
		auto shard = first_shard(0, f);
		auto t0 = Clock::now();
		send_video_shards(nullptr, &s, shard, data, timing, headset_now);
		auto t1 = Clock::now();
		if (f >= warmup)
			us.push_back(std::chrono::duration<double, std::micro>(t1 - t0).count());
		std::this_thread::sleep_for(frame_gap);
	}
	report(name, us);
}

static void wivrn_two_eyes(const char * name, bool serialized)
{
	UdpSink sink;
	stream_socket s;
	s.connect(sink.addr);
	std::array<uint8_t, 16> key{1, 2, 3};
	std::array<uint8_t, 8> rh{4}, sh{5};
	s.set_aes_key_and_ivs(key, rh, sh);
	std::array<Bytes, 2> data{eye_data(100 * 1024, 3), eye_data(100 * 1024, 4)};
	std::mutex cnx_mutex;
	auto send_eye = [&](int eye, int f) {
		auto shard = first_shard(uint8_t(eye), f);
		std::unique_lock lock(cnx_mutex, std::defer_lock);
		if (serialized)
			lock.lock();
		send_video_shards(nullptr, &s, shard, data[eye], timing, headset_now);
	};
	std::vector<double> us;
	for (int f = 0; f < warmup + frames; ++f)
	{
		auto t0 = Clock::now();
		std::thread right([&] { send_eye(1, f); });
		send_eye(0, f);
		right.join();
		auto t1 = Clock::now();
		if (f >= warmup)
			us.push_back(std::chrono::duration<double, std::micro>(t1 - t0).count());
		std::this_thread::sleep_for(frame_gap);
	}
	report(name, us);
}

// ---- Virtual Desktop ----
static void vd_frame(const char * name, bool aes)
{
	int lfd = socket(AF_INET6, SOCK_STREAM, 0);
	sockaddr_in6 a{.sin6_family = AF_INET6, .sin6_addr = in6addr_loopback};
	bind(lfd, (sockaddr *)&a, sizeof a);
	listen(lfd, 1);
	socklen_t len = sizeof a;
	getsockname(lfd, (sockaddr *)&a, &len);
	int cfd = socket(AF_INET6, SOCK_STREAM, 0);
	int big = 4 << 20;
	setsockopt(cfd, SOL_SOCKET, SO_SNDBUF, &big, sizeof big);
	connect(cfd, (sockaddr *)&a, sizeof a);
	int rfd = accept(lfd, nullptr, nullptr);
	setsockopt(rfd, SOL_SOCKET, SO_RCVBUF, &big, sizeof big);
	close(lfd);
	vd::tune_socket(cfd, false);
	std::atomic<bool> stop{false};
	std::thread reader([&] {
		std::vector<uint8_t> buf(1 << 20);
		while (not stop)
		{
			pollfd p{rfd, POLLIN, 0};
			if (poll(&p, 1, 50) > 0 and recv(rfd, buf.data(), buf.size(), 0) <= 0)
				break;
		}
	});
	{
		vd::Channel chan(cfd);
		if (aes)
			chan.encrypt(vd::AesKey::random());
		std::array<Bytes, 2> eye{eye_data(100 * 1024, 5), eye_data(100 * 1024, 6)};
		vd::FrameMetadata md{};
		md.data_size = int32_t(eye[0].size());
		std::vector<double> us;
		for (int f = 0; f < warmup + frames; ++f)
		{
			md.timestamp_us = f;
			auto t0 = Clock::now();
			vd::send_video_frame(chan, md, eye[0], eye[1]);
			auto t1 = Clock::now();
			if (f >= warmup)
				us.push_back(std::chrono::duration<double, std::micro>(t1 - t0).count());
			std::this_thread::sleep_for(frame_gap);
		}
		report(name, us);
		stop = true;
		chan.shutdown();
	}
	reader.join();
	close(rfd);
}

static void vd_audio_batch(const char * name)
{
	int lfd = socket(AF_INET6, SOCK_STREAM, 0);
	sockaddr_in6 a{.sin6_family = AF_INET6, .sin6_addr = in6addr_loopback};
	bind(lfd, (sockaddr *)&a, sizeof a);
	listen(lfd, 1);
	socklen_t len = sizeof a;
	getsockname(lfd, (sockaddr *)&a, &len);
	int cfd = socket(AF_INET6, SOCK_STREAM, 0);
	int big = 4 << 20;
	setsockopt(cfd, SOL_SOCKET, SO_SNDBUF, &big, sizeof big);
	connect(cfd, (sockaddr *)&a, sizeof a);
	int rfd = accept(lfd, nullptr, nullptr);
	setsockopt(rfd, SOL_SOCKET, SO_RCVBUF, &big, sizeof big);
	close(lfd);
	vd::tune_socket(cfd, false);
	std::atomic<bool> stop{false};
	std::thread reader([&] {
		std::vector<uint8_t> buf(1 << 20);
		while (not stop)
		{
			pollfd p{rfd, POLLIN, 0};
			if (poll(&p, 1, 50) > 0 and recv(rfd, buf.data(), buf.size(), 0) <= 0)
				break;
		}
	});
	{
		vd::Channel chan(cfd);
		chan.encrypt(vd::AesKey::random());
		std::array<uint8_t, 1152> pkt{};
		std::array<uint8_t, 4> hdr{};
		int32_t plen = int32_t(pkt.size());
		memcpy(hdr.data(), &plen, 4);
		struct Batch
		{
			std::array<std::span<const uint8_t>, 2> spans;
		};
		std::array<Batch, 8> batches;
		std::array<vd::Channel::Parts, 8> msgs;
		for (int i = 0; i < 8; ++i)
		{
			batches[i].spans = {std::span<const uint8_t>(hdr), std::span<const uint8_t>(pkt)};
			msgs[i] = batches[i].spans;
		}
		std::vector<double> us;
		for (int f = 0; f < warmup + frames; ++f)
		{
			auto t0 = Clock::now();
			chan.send_messages(msgs);
			auto t1 = Clock::now();
			if (f >= warmup)
				us.push_back(std::chrono::duration<double, std::micro>(t1 - t0).count());
			std::this_thread::sleep_for(frame_gap);
		}
		report(name, us);
		stop = true;
		chan.shutdown();
	}
	reader.join();
	close(rfd);
}

static void vd_rx_tx_tracking(const char * name)
{
	int sv[2];
	if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0)
		return;
	auto k = vd::AesKey::random();
	vd::Channel sender(sv[0]), receiver(sv[1]);
	sender.encrypt(k);
	receiver.encrypt(k);
	Bytes payload = eye_data(312, 9);
	Bytes rx(payload.size());
	std::vector<double> us;
	for (int f = 0; f < warmup + frames; ++f)
	{
		auto t0 = Clock::now();
		sender.send(payload);
		receiver.read_exact(rx.data(), rx.size(), 1000);
		auto t1 = Clock::now();
		if (f >= warmup)
			us.push_back(std::chrono::duration<double, std::micro>(t1 - t0).count());
	}
	report(name, us);
}

static void wivrn_udp_recv_batch(const char * name)
{
	wivrn::UDP rx, tx;
	sockaddr_in6 a{.sin6_family = AF_INET6, .sin6_addr = in6addr_loopback};
	rx.bind(a);
	rx.set_receive_buffer_size(8 << 20);
	socklen_t len = sizeof a;
	getsockname(rx.get_fd(), (sockaddr *)&a, &len);
	tx.connect(a);
	std::array<uint8_t, 16> key{1, 2, 3};
	std::array<uint8_t, 8> rh{4}, sh{5};
	rx.set_aes_key_and_ivs(key, sh, rh);
	tx.set_aes_key_and_ivs(key, rh, sh);
	constexpr size_t kBatch = 20;
	Bytes src = eye_data(1400, 17);
	std::vector<Bytes> bufs(kBatch, src);
	std::vector<wivrn::serialization_packet> pkts(kBatch);
	std::vector<double> us;
	for (int f = 0; f < warmup + frames; ++f)
	{
		for (size_t i = 0; i < kBatch; ++i)
		{
			memcpy(bufs[i].data(), src.data(), src.size());
			pkts[i].clear();
			pkts[i].write(std::span<uint8_t>(bufs[i]));
		}
		tx.send_many_raw(pkts);
		// Wait briefly for loopback delivery of all kBatch datagrams so receive_raw() pulls the full batch.
		for (int spin = 0; spin < 50; ++spin)
		{
			int avail = 0;
			if (ioctl(rx.get_fd(), FIONREAD, &avail) == 0 && avail >= int(kBatch * src.size()))
				break;
			std::this_thread::sleep_for(std::chrono::microseconds(20));
		}
		size_t got = 0;
		auto t0 = Clock::now();
		while (got < kBatch)
		{
			if (auto p = rx.receive_raw(); not p.empty())
			{
				++got;
				while (not rx.receive_pending().empty())
					++got;
			}
			else
			{
				pollfd pfd{rx.get_fd(), POLLIN, 0};
				if (poll(&pfd, 1, 20) <= 0)
					break;
			}
		}
		auto t1 = Clock::now();
		if (f >= warmup and got == kBatch)
			us.push_back(std::chrono::duration<double, std::micro>(t1 - t0).count());
	}
	report(name, us);
}

static void wivrn_tcp_recv_small(const char * name)
{
	wivrn::TCPListener listener(0);
	sockaddr_in6 a{};
	socklen_t len = sizeof a;
	getsockname(listener.get_fd(), (sockaddr *)&a, &len);
	a.sin6_addr = in6addr_loopback;
	wivrn::TCP tx(a);
	auto [rx, peer] = listener.accept();
	std::array<uint8_t, 16> key{1, 2, 3};
	std::array<uint8_t, 16> iv_a{4, 5}, iv_b{6, 7};
	tx.set_aes_key_and_ivs(key, iv_a, iv_b);
	rx.set_aes_key_and_ivs(key, iv_b, iv_a);
	constexpr size_t kPkts = 64;
	Bytes src = eye_data(128, 31);
	std::vector<Bytes> bufs(kPkts, src);
	std::vector<wivrn::serialization_packet> pkts(kPkts);
	std::vector<double> us;
	for (int f = 0; f < warmup + frames; ++f)
	{
		for (size_t i = 0; i < kPkts; ++i)
		{
			memcpy(bufs[i].data(), src.data(), src.size());
			pkts[i].clear();
			pkts[i].write(std::span<uint8_t>(bufs[i]));
		}
		tx.send_many_raw(pkts);
		size_t got = 0;
		auto t0 = Clock::now();
		while (got < kPkts)
		{
			if (auto p = rx.receive_raw(); not p.empty())
			{
				++got;
				while (got < kPkts and not rx.receive_pending().empty())
					++got;
			}
			else
			{
				pollfd pfd{rx.get_fd(), POLLIN, 0};
				if (poll(&pfd, 1, 20) <= 0)
					break;
			}
		}
		auto t1 = Clock::now();
		if (f >= warmup and got == kPkts)
			us.push_back(std::chrono::duration<double, std::micro>(t1 - t0).count());
	}
	report(name, us);
}

int main(int argc, char ** argv)
{
	int rounds = 1;
	std::string filter;
	for (int i = 1; i < argc; ++i)
	{
		std::string a = argv[i];
		if (a == "--frames" and i + 1 < argc)
			frames = std::max(1, atoi(argv[++i]));
		else if (a == "--rounds" and i + 1 < argc)
			rounds = std::max(1, atoi(argv[++i]));
		else if (a == "--filter" and i + 1 < argc)
			filter = argv[++i];
		else
		{
			fprintf(stderr, "usage: bench_net [--frames N] [--rounds R] [--filter substring]\n");
			return 2;
		}
	}
	warmup = std::min(warmup, frames);
	struct W
	{
		const char * name;
		std::function<void(const char *)> run;
	};
	W all[] = {
	        {"wivrn_udp_send_200KB_aes128ctr", [](const char * n) { wivrn_one_eye(n, true); }},
	        {"wivrn_udp_send_200KB_plain", [](const char * n) { wivrn_one_eye(n, false); }},
	        {"udp_send_floor_147x1416B", [](const char * n) { udp_floor(n); }},
	        {"wivrn_two_eyes_2x100KB_aes_serialized", [](const char * n) { wivrn_two_eyes(n, true); }},
	        {"wivrn_two_eyes_2x100KB_aes_concurrent", [](const char * n) { wivrn_two_eyes(n, false); }},
	        {"wivrn_udp_recv_20x1400B_aes128ctr", [](const char * n) { wivrn_udp_recv_batch(n); }},
	        {"wivrn_tcp_recv_64x128B_aes128ctr", [](const char * n) { wivrn_tcp_recv_small(n); }},
	        {"vd_tcp_frame_200KB_aes256cbc", [](const char * n) { vd_frame(n, true); }},
	        {"vd_tcp_frame_200KB_plain", [](const char * n) { vd_frame(n, false); }},
	        {"vd_audio_batch_8x1152B_aes256cbc", [](const char * n) { vd_audio_batch(n); }},
	        {"vd_tcp_rx_tx_tracking_312B_aes256cbc", [](const char * n) { vd_rx_tx_tracking(n); }},
	};
	for (int r = 0; r < rounds; ++r)
		for (auto & w: all)
			if (filter.empty() or std::string(w.name).find(filter) != std::string::npos)
				w.run(w.name);
	return 0;
}
