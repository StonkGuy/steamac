// SPDX-License-Identifier: GPL-3.0-or-later
#include "vd/vd_channel.h"

#include "session/clock.h"
#include "vd/vd_wire.h"

#include <arpa/inet.h>
#include <algorithm>
#include <cerrno>
#include <climits>
#include <cstring>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdexcept>
#include <sys/socket.h>
#include <unistd.h>

namespace vrhost::vd
{
Channel::Channel(int fd) : sock(fd) {}

Channel::~Channel()
{
	shutdown();
	close(sock);
}

void Channel::encrypt(const AesKey & k)
{
	std::lock_guard lock(send_mutex);
	enc = std::make_unique<CbcStream>(k, true);
	dec = std::make_unique<CbcStream>(k, false);
}

void Channel::shutdown()
{
	if (not dead.exchange(true))
		::shutdown(sock, SHUT_RDWR);
}

bool Channel::send(std::span<const uint8_t> msg)
{
	std::span<const uint8_t> part[] = {msg};
	Parts m[] = {part};
	return send_messages(m);
}

// Chunk padding comes from a pool refilled with RAND_bytes 512 bytes at a time instead of one RAND_bytes call per
// send; every byte is handed out once (the position only moves forward until the whole pool is redrawn).
void Channel::take_padding(uint8_t * out, size_t n)
{
	if (n == 0)
		return;
	if (n > pad_pool.size())
	{
		random_bytes({out, n});
		return;
	}
	if (pad_pos + n > pad_pool.size())
	{
		random_bytes(pad_pool);
		pad_pos = 0;
	}
	memcpy(out, pad_pool.data() + pad_pos, n);
	pad_pos += n;
}

bool Channel::write_all(iovec * v, size_t count, size_t total)
{
	while (count > 0)
	{
		ssize_t n = ::writev(sock, v, int(std::min<size_t>(count, IOV_MAX)));
		if (n < 0 and errno == EINTR)
			continue;
		if (n <= 0)
		{
			dead = true;
			return false;
		}
		size_t k = size_t(n);
		while (count > 0 and k >= v->iov_len)
		{
			k -= v->iov_len;
			++v;
			--count;
		}
		if (count > 0)
		{
			v->iov_base = static_cast<uint8_t *>(v->iov_base) + k;
			v->iov_len -= k;
		}
	}
	sent += total;
	return true;
}

bool Channel::send_messages(std::span<const Parts> messages)
{
	std::lock_guard lock(send_mutex);
	if (dead)
		return false;
	if (messages.empty())
		return true; // nothing to write (a 0-byte writev would read as a closed peer)
	iov.clear();
	if (not enc)
	{
		size_t total = 0;
		for (auto & m: messages)
			for (auto & p: m)
				if (not p.empty())
				{
					iov.push_back({const_cast<uint8_t *>(p.data()), p.size()});
					total += p.size();
				}
		return write_all(iov.data(), iov.size(), total);
	}
	// Encrypted: per message one chunk = varint length + message + random padding to the block, encrypted piece by
	// piece straight into the reused output buffer (the CBC chain is the same as over the assembled chunk).
	auto chunk_size = [](size_t len, size_t varint) { return (varint + len + 15) / 16 * 16; };
	size_t need = 0;
	for (auto & m: messages)
	{
		size_t len = 0;
		for (auto & p: m)
			len += p.size();
		need += chunk_size(len, varint_size(uint32_t(len)));
	}
	if (wire.size() < need + 16)
		wire.resize(need + 16);
	size_t done = 0;
	uint8_t stage[2048];
	for (auto & m: messages)
	{
		size_t len = 0;
		for (auto & p: m)
			len += p.size();
		uint8_t head[5], pad[16];
		size_t varint = put_varint(head, uint32_t(len));
		size_t total = chunk_size(len, varint);
		size_t pad_len = total - varint - len;
		take_padding(pad, pad_len);
		if (total <= sizeof stage)
		{
			// Coalesce small chunks (audio packets, control messages, small P-frames) into one AES update.
			size_t s = 0;
			memcpy(stage + s, head, varint);
			s += varint;
			for (auto & p: m)
				if (not p.empty())
				{
					memcpy(stage + s, p.data(), p.size());
					s += p.size();
				}
			if (pad_len)
				memcpy(stage + s, pad, pad_len);
			done += enc->update(std::span<const uint8_t>(stage, total), std::span(wire).subspan(done));
			continue;
		}
		// Large chunk: align prefix/tail pieces to 16-byte blocks in stage so bulk payloads run in one call.
		size_t stage_len = 0;
		auto flush_stage = [&] {
			if (stage_len == 0)
				return;
			done += enc->update(std::span<const uint8_t>(stage, stage_len), std::span(wire).subspan(done));
			stage_len = 0;
		};
		auto feed = [&](std::span<const uint8_t> sub) {
			while (not sub.empty())
			{
				if (stage_len > 0)
				{
					size_t align = (16 - stage_len % 16) % 16;
					if (sub.size() >= align + 16)
					{
						if (align > 0)
						{
							memcpy(stage + stage_len, sub.data(), align);
							stage_len += align;
							sub = sub.subspan(align);
						}
						flush_stage();
					}
				}
				if (stage_len == 0 and sub.size() >= 16)
				{
					size_t blocks = (sub.size() / 16) * 16;
					done += enc->update(sub.first(blocks), std::span(wire).subspan(done));
					sub = sub.subspan(blocks);
					continue;
				}
				size_t space = sizeof stage - stage_len;
				size_t take = std::min(space, sub.size());
				memcpy(stage + stage_len, sub.data(), take);
				stage_len += take;
				sub = sub.subspan(take);
				if (stage_len == sizeof stage)
					flush_stage();
			}
		};
		feed({head, varint});
		for (auto & p: m)
			if (not p.empty())
				feed(p);
		if (pad_len)
			feed({pad, pad_len});
		flush_stage();
	}
	if (done != need)
		throw std::logic_error("vd: chunk not block aligned");
	iov.push_back({wire.data(), need});
	return write_all(iov.data(), iov.size(), need);
}

bool Channel::recv_raw(uint8_t * out, size_t n, int timeout_ms, int64_t deadline_ns)
{
	size_t got = 0;
	while (got < n)
	{
		if (dead)
			return false;
		if (raw_pos < raw_end)
		{
			size_t avail = raw_end - raw_pos;
			size_t take = std::min(avail, n - got);
			memcpy(out + got, raw_rx.data() + raw_pos, take);
			raw_pos += take;
			got += take;
			continue;
		}
		size_t rem = n - got;
		ssize_t k = 0;
		if (rem >= raw_rx.size() / 2)
			k = ::recv(sock, out + got, rem, MSG_DONTWAIT);
		else
		{
			k = ::recv(sock, raw_rx.data(), raw_rx.size(), MSG_DONTWAIT);
			if (k > 0)
			{
				raw_pos = 0;
				raw_end = size_t(k);
				continue;
			}
		}
		if (k > 0)
		{
			got += size_t(k);
			continue;
		}
		if (k == 0)
		{
			dead = true;
			return false;
		}
		if (errno == EINTR)
			continue;
		if (errno != EAGAIN and errno != EWOULDBLOCK)
		{
			if (got > 0)
				dead = true;
			return false;
		}
		int poll_ms = 200;
		if (timeout_ms > 0)
		{
			int64_t rem_ns = deadline_ns ? (deadline_ns - now_ns()) : int64_t(timeout_ms) * 1'000'000;
			if (rem_ns <= 0)
			{
				if (got > 0)
					dead = true;
				return false;
			}
			poll_ms = int(std::min<int64_t>(std::max<int64_t>(1, (rem_ns + 999'999) / 1'000'000), timeout_ms));
		}
		pollfd p{sock, POLLIN, 0};
		int r = poll(&p, 1, poll_ms);
		if (r < 0 and errno != EINTR)
		{
			if (got > 0)
				dead = true;
			return false;
		}
		if (r <= 0)
		{
			if (timeout_ms > 0 and (not deadline_ns or now_ns() >= deadline_ns))
			{
				if (got > 0)
					dead = true;
				return false;
			}
		}
	}
	return true;
}

bool Channel::next_chunk(int timeout_ms, int64_t deadline_ns)
{
	uint8_t first[16];
	if (not recv_raw(first, 16, timeout_ms, deadline_ns))
		return false;
	dec->update(first, first);
	size_t used = 0;
	auto len = get_varint(first, used);
	constexpr uint32_t max_chunk_bytes = 64u << 20;
	if (not len or *len == 0 or *len > max_chunk_bytes)
	{
		dead = true;
		return false;
	}
	size_t total = used + *len;
	total += (16 - total % 16) % 16;
	size_t more = total - 16;

	if (plain_pos == plain.size())
	{
		plain.clear();
		plain_pos = 0;
	}
	else if (plain_pos > 0)
	{
		size_t rem = plain.size() - plain_pos;
		memmove(plain.data(), plain.data() + plain_pos, rem);
		plain.resize(rem);
		plain_pos = 0;
	}

	size_t off = plain.size();
	plain.resize(off + total);
	size_t first_copy = std::min<size_t>(16 - used, *len);
	memcpy(plain.data() + off, first + used, first_copy);
	if (more > 0)
	{
		rx_buf.resize(more);
		if (not recv_raw(rx_buf.data(), more, timeout_ms, deadline_ns))
		{
			dead = true;
			plain.resize(off);
			return false;
		}
		dec->update(rx_buf, std::span(plain).subspan(off + (16 - used)));
	}
	plain.resize(off + *len);
	return true;
}

bool Channel::read_exact(void * out, size_t n, int timeout_ms)
{
	auto o = static_cast<uint8_t *>(out);
	int64_t deadline = timeout_ms > 0 ? now_ns() + int64_t(timeout_ms) * 1'000'000 : 0;
	if (not dec)
		return recv_raw(o, n, timeout_ms, deadline);
	while (plain.size() - plain_pos < n)
		if (not next_chunk(timeout_ms, deadline))
			return false;
	memcpy(o, plain.data() + plain_pos, n);
	plain_pos += n;
	return true;
}

size_t send_video_frame(Channel & c, const FrameMetadata & md, std::span<const uint8_t> eye0, std::span<const uint8_t> eye1)
{
	// the same bytes as frame_message + slice_message, sent from the encoder's buffers in one write
	static constexpr uint8_t frame_tag = tag_frame, slice_tag = tag_slice;
	std::span<const uint8_t> frame[] = {{&frame_tag, 1}, bytes_of(md), eye0};
	if (eye1.empty())
	{
		Channel::Parts messages[] = {frame};
		if (not c.send_messages(messages))
			return 0;
		return 1 + sizeof md + eye0.size();
	}
	SliceHeader sh{.timestamp_us = md.timestamp_us, .stream_index = 1, .data_size = int32_t(eye1.size())};
	std::span<const uint8_t> slice[] = {{&slice_tag, 1}, bytes_of(sh), eye1};
	Channel::Parts messages[] = {frame, slice};
	if (not c.send_messages(messages))
		return 0;
	return 1 + sizeof md + eye0.size() + 1 + sizeof sh + eye1.size();
}

void tune_socket(int fd, bool keepalive)
{
	int one = 1;
	setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
	setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
	linger l{1, 0};
	setsockopt(fd, SOL_SOCKET, SO_LINGER, &l, sizeof l);
	timeval tv{20, 0};
	setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
	if (keepalive)
		setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof one);
}

static int bind_any(int type, uint16_t port, uint16_t & bound)
{
	int fd = socket(AF_INET6, type, 0);
	if (fd < 0)
		throw std::runtime_error(std::string("vd: socket: ") + strerror(errno));
	int zero = 0, one = 1;
	setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof zero);
	setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	sockaddr_in6 a{};
	a.sin6_family = AF_INET6;
	a.sin6_port = htons(port);
	a.sin6_addr = in6addr_any;
	if (bind(fd, (sockaddr *)&a, sizeof a) != 0)
	{
		int e = errno;
		close(fd);
		if (e == EADDRINUSE)
			throw std::runtime_error("vd: port " + std::to_string(port) +
			                         " is already in use (quit Virtual Desktop Streamer before starting)");
		throw std::runtime_error("vd: bind port " + std::to_string(port) + ": " + strerror(e));
	}
	socklen_t len = sizeof a;
	getsockname(fd, (sockaddr *)&a, &len);
	bound = ntohs(a.sin6_port);
	return fd;
}

int listen_tcp(uint16_t port, uint16_t & bound)
{
	int fd = bind_any(SOCK_STREAM, port, bound);
	if (listen(fd, 4) != 0)
	{
		close(fd);
		throw std::runtime_error("vd: listen failed");
	}
	return fd;
}

int bind_udp(uint16_t port, uint16_t & bound)
{
	int fd = bind_any(SOCK_DGRAM, port, bound);
	int one = 1;
	setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, sizeof one);
	return fd;
}

int connect_tcp(const std::string & host, uint16_t port)
{
	sockaddr_storage ss{};
	socklen_t len = 0;
	if (auto a4 = (sockaddr_in *)&ss; inet_pton(AF_INET, host.c_str(), &a4->sin_addr) == 1)
	{
		a4->sin_family = AF_INET;
		a4->sin_port = htons(port);
		len = sizeof *a4;
	}
	else if (auto a6 = (sockaddr_in6 *)&ss; inet_pton(AF_INET6, host.c_str(), &a6->sin6_addr) == 1)
	{
		a6->sin6_family = AF_INET6;
		a6->sin6_port = htons(port);
		len = sizeof *a6;
	}
	else
		return -1;
	int fd = socket(ss.ss_family, SOCK_STREAM, 0);
	if (fd < 0)
		return -1;
	if (connect(fd, (sockaddr *)&ss, len) != 0)
	{
		close(fd);
		return -1;
	}
	tune_socket(fd, false);
	return fd;
}
} // namespace vrhost::vd
