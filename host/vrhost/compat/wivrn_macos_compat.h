// SPDX-License-Identifier: GPL-3.0-or-later
// macOS shims for WiVRn's common/wivrn_sockets.cpp, force-included (-include) so the vendored upstream files stay
// unmodified (msghdr::msg_iovlen is an int on macOS: the target also builds with -Wno-c++11-narrowing). macOS has no recvmmsg/sendmmsg/MSG_NOSIGNAL; steamac-vrhost ignores SIGPIPE process-wide instead.
#pragma once
#ifdef __APPLE__
#include <atomic>
#include <cerrno>
#include <cstring>
#include <dlfcn.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/uio.h>

#include <netinet/in.h>

#ifndef IPV6_ADD_MEMBERSHIP
#define IPV6_ADD_MEMBERSHIP IPV6_JOIN_GROUP
#define IPV6_DROP_MEMBERSHIP IPV6_LEAVE_GROUP
#endif

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

struct mmsghdr
{
	struct msghdr msg_hdr;
	unsigned int msg_len;
};

struct wivrn_msghdr_x
{
	void * msg_name;
	socklen_t msg_namelen;
	struct iovec * msg_iov;
	int msg_iovlen;
	void * msg_control;
	socklen_t msg_controllen;
	int msg_flags;
	size_t msg_datalen;
};

// Same contract as Linux for the flags WiVRn uses: returns the number of messages received, stops at the first
// would-block once at least one message was read.
static inline int recvmmsg(int fd, struct mmsghdr * msgvec, unsigned int vlen, int flags, struct timespec *)
{
	using recvmsg_x_fn = ssize_t (*)(int, wivrn_msghdr_x *, u_int, int);
	static recvmsg_x_fn fn = reinterpret_cast<recvmsg_x_fn>(::dlsym(RTLD_DEFAULT, "recvmsg_x"));
	static std::atomic<bool> use_x{fn != nullptr};

	unsigned int recv_total = 0;
	if (use_x.load(std::memory_order_relaxed) && vlen > 1)
	{
		while (recv_total < vlen)
		{
			wivrn_msghdr_x batch[64];
			unsigned int n = vlen - recv_total;
			if (n > 64)
				n = 64;
			for (unsigned int k = 0; k < n; ++k)
			{
				const msghdr & h = msgvec[recv_total + k].msg_hdr;
				batch[k] = {
				        h.msg_name,
				        h.msg_namelen,
				        h.msg_iov,
				        int(h.msg_iovlen),
				        h.msg_control,
				        h.msg_controllen,
				        h.msg_flags,
				        0,
				};
			}
			ssize_t r;
			do
				r = fn(fd, batch, n, flags | (recv_total ? MSG_DONTWAIT : 0));
			while (r < 0 && errno == EINTR);
			if (r < 0)
			{
				if (errno == ENOSYS || errno == EINVAL || errno == ENOTSUP || errno == EOPNOTSUPP)
				{
					use_x.store(false, std::memory_order_relaxed);
					break;
				}
				if (recv_total > 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
					return int(recv_total);
				return recv_total > 0 ? int(recv_total) : -1;
			}
			if (r == 0)
				return int(recv_total);
			for (ssize_t k = 0; k < r; ++k)
			{
				mmsghdr & dst = msgvec[recv_total + unsigned(k)];
				dst.msg_hdr.msg_namelen = batch[k].msg_namelen;
				dst.msg_hdr.msg_controllen = batch[k].msg_controllen;
				dst.msg_hdr.msg_flags = batch[k].msg_flags;
				dst.msg_len = unsigned(batch[k].msg_datalen);
			}
			recv_total += unsigned(r);
			if (unsigned(r) < n)
				return int(recv_total);
		}
		if (recv_total == vlen)
			return int(recv_total);
	}

	unsigned int i = recv_total;
	for (; i < vlen; ++i)
	{
		ssize_t r;
		do
			r = ::recvmsg(fd, &msgvec[i].msg_hdr, flags | (i ? MSG_DONTWAIT : 0));
		while (r < 0 && errno == EINTR);
		if (r < 0)
		{
			if (i > 0 and (errno == EAGAIN or errno == EWOULDBLOCK))
				break;
			return i > 0 ? int(i) : -1;
		}
		msgvec[i].msg_len = unsigned(r);
	}
	return int(i);
}

static inline int sendmmsg(int fd, struct mmsghdr * msgvec, unsigned int vlen, int flags)
{
	using sendmsg_x_fn = ssize_t (*)(int, const wivrn_msghdr_x *, u_int, int);
	static sendmsg_x_fn fn = reinterpret_cast<sendmsg_x_fn>(::dlsym(RTLD_DEFAULT, "sendmsg_x"));
	static std::atomic<bool> use_x{fn != nullptr};

	unsigned int sent_total = 0;
	if (use_x.load(std::memory_order_relaxed) && vlen > 1)
	{
		while (sent_total < vlen)
		{
			wivrn_msghdr_x batch[64];
			unsigned int n = vlen - sent_total;
			if (n > 64)
				n = 64;
			for (unsigned int k = 0; k < n; ++k)
			{
				const msghdr & h = msgvec[sent_total + k].msg_hdr;
				size_t bytes = 0;
				for (int v = 0; v < int(h.msg_iovlen); ++v)
					bytes += h.msg_iov[v].iov_len;
				batch[k] = {
				        h.msg_name,
				        h.msg_namelen,
				        h.msg_iov,
				        int(h.msg_iovlen),
				        h.msg_control,
				        h.msg_controllen,
				        h.msg_flags,
				        bytes,
				};
			}
			ssize_t r;
			do
				r = fn(fd, batch, n, flags);
			while (r < 0 && errno == EINTR);
			if (r < 0)
			{
				if (errno == ENOSYS || errno == EINVAL || errno == ENOTSUP || errno == EOPNOTSUPP)
				{
					use_x.store(false, std::memory_order_relaxed);
					break;
				}
				return sent_total > 0 ? int(sent_total) : -1;
			}
			for (ssize_t k = 0; k < r; ++k)
				msgvec[sent_total + unsigned(k)].msg_len = unsigned(batch[k].msg_datalen);
			sent_total += unsigned(r);
			if (unsigned(r) < n)
				return int(sent_total);
		}
		if (sent_total == vlen)
			return int(sent_total);
	}

	unsigned int i = sent_total;
	for (; i < vlen; ++i)
	{
		ssize_t r;
		do
			r = ::sendmsg(fd, &msgvec[i].msg_hdr, flags);
		while (r < 0 && errno == EINTR);
		if (r < 0)
			return i > 0 ? int(i) : -1;
		msgvec[i].msg_len = unsigned(r);
	}
	return int(i);
}
#endif
