// SPDX-License-Identifier: GPL-3.0-or-later
// Concurrent VrLinkServer::release + VrLinkServer::send under AF_UNIX SOCK_DGRAM backpressure:
// asserts 0 dropped VRL_RELEASE packets and reliable VRL_STATE delivery.
#include "check.h"
#include "compositor/vrlink_server.h"
#include "vrlink.h"

#include <atomic>
#include <chrono>
#include <cstring>
#include <poll.h>
#include <set>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>
#include <vector>

using namespace vrhost;

int main()
{
	int sv[2];
	REQUIRE(socketpair(AF_UNIX, SOCK_DGRAM, 0, sv) == 0);
	int small_buf = 4096;
	setsockopt(sv[0], SOL_SOCKET, SO_RCVBUF, &small_buf, sizeof small_buf);

	char mach_name[96];
	snprintf(mach_name, sizeof mach_name, "com.steamac.vrhost.linksendtest.%d", int(getpid()));
	VrLinkServer server(sv[1], mach_name, [](const LinkFrame &) {});

	constexpr int kReleaseThreads = 4;
	constexpr int kReleasesPerThread = 500;
	constexpr int kTotalReleases = kReleaseThreads * kReleasesPerThread;

	std::atomic<bool> stop_reader{false};
	std::set<uint64_t> got_releases;
	std::vector<uint32_t> got_states;
	uint64_t bad_packets = 0;

	std::thread reader([&] {
		// Brief initial pause so the concurrent senders saturate the small peer buffer and exercise queueing.
		std::this_thread::sleep_for(std::chrono::milliseconds(40));
		uint8_t buf[2048];
		while (not stop_reader.load(std::memory_order_acquire))
		{
			pollfd pf{sv[0], POLLIN, 0};
			int pr = poll(&pf, 1, 10);
			if (pr <= 0)
				continue;
			for (;;)
			{
				ssize_t n = recv(sv[0], buf, sizeof buf, MSG_DONTWAIT);
				if (n <= 0)
					break;
				if (n < ssize_t(sizeof(vrl_header)))
				{
					bad_packets++;
					continue;
				}
				vrl_header h{};
				memcpy(&h, buf, sizeof h);
				if (h.size != uint32_t(n))
				{
					bad_packets++;
					continue;
				}
				if (h.type == VRL_RELEASE && n == sizeof(vrl_release))
				{
					vrl_release r{};
					memcpy(&r, buf, sizeof r);
					uint64_t key = (uint64_t(r.swapchain) << 40) | (uint64_t(r.image) << 32) | (r.frame_id & 0xffffffffu);
					got_releases.insert(key);
				}
				else if (h.type == VRL_STATE && n == sizeof(vrl_state))
				{
					vrl_state s{};
					memcpy(&s, buf, sizeof s);
					got_states.push_back(s.connected);
				}
			}
		}
		// Final drain after senders finished.
		for (;;)
		{
			ssize_t n = recv(sv[0], buf, sizeof buf, MSG_DONTWAIT);
			if (n <= 0)
				break;
			vrl_header h{};
			memcpy(&h, buf, sizeof h);
			if (h.size != uint32_t(n))
			{
				bad_packets++;
				continue;
			}
			if (h.type == VRL_RELEASE && n == sizeof(vrl_release))
			{
				vrl_release r{};
				memcpy(&r, buf, sizeof r);
				uint64_t key = (uint64_t(r.swapchain) << 40) | (uint64_t(r.image) << 32) | (r.frame_id & 0xffffffffu);
				got_releases.insert(key);
			}
			else if (h.type == VRL_STATE && n == sizeof(vrl_state))
			{
				vrl_state s{};
				memcpy(&s, buf, sizeof s);
				got_states.push_back(s.connected);
			}
		}
	});

	std::atomic<bool> go{false};
	std::vector<std::thread> workers;
	for (int t = 0; t < kReleaseThreads; t++)
	{
		workers.emplace_back([&, t] {
			while (not go.load(std::memory_order_acquire))
				std::this_thread::yield();
			for (int i = 0; i < kReleasesPerThread; i++)
			{
				uint32_t chain = uint32_t(t + 1);
				uint32_t img = uint32_t(i % VRL_MAX_IMAGES);
				uint64_t frame = uint64_t(t) * 10000u + uint64_t(i);
				server.release(chain, img, frame);
			}
		});
	}
	workers.emplace_back([&] {
		while (not go.load(std::memory_order_acquire))
			std::this_thread::yield();
		for (int i = 0; i < 400; i++)
		{
			vrl_timing tm{};
			tm.h = {VRL_TIMING, sizeof tm};
			tm.frame_id = uint64_t(i + 1);
			server.send(&tm, sizeof tm);
			vrl_poses ps{};
			ps.h = {VRL_POSES, sizeof ps};
			ps.time = i + 1;
			server.send(&ps, sizeof ps);
			if (i == 100)
			{
				vrl_state st{};
				st.h = {VRL_STATE, sizeof st};
				st.connected = 1;
				server.send(&st, sizeof st);
			}
		}
		vrl_state off{};
		off.h = {VRL_STATE, sizeof off};
		off.connected = 0;
		server.send(&off, sizeof off);
	});

	go.store(true, std::memory_order_release);
	for (auto & w: workers)
		w.join();

	// Wait for VrLinkServer's run loop to flush all queued releases and pending_state.
	for (int i = 0; i < 400 && server.pending_sends() > 0; i++)
		std::this_thread::sleep_for(std::chrono::milliseconds(5));
	std::this_thread::sleep_for(std::chrono::milliseconds(50));
	stop_reader.store(true, std::memory_order_release);
	reader.join();

	printf("vrlink_send: releases=%zu/%d queued=%llu dropped=%llu pending=%zu states=%zu bad=%llu\n",
	       got_releases.size(), kTotalReleases,
	       (unsigned long long)server.release_queued(),
	       (unsigned long long)server.release_dropped(),
	       server.pending_sends(), got_states.size(),
	       (unsigned long long)bad_packets);

	CHECK(bad_packets == 0);
	CHECK(server.release_dropped() == 0);
	CHECK(server.pending_sends() == 0);
	CHECK(got_releases.size() == kTotalReleases);
	CHECK(not got_states.empty() and got_states.back() == 0);

	server.stop();
	close(sv[0]);

	// Verify VRL_RELEASE flushes before VRL_STATE under backpressure, and peer close clears both queues.
	{
		int sv2[2];
		REQUIRE(socketpair(AF_UNIX, SOCK_DGRAM, 0, sv2) == 0);
		int tiny = 2048;
		setsockopt(sv2[0], SOL_SOCKET, SO_RCVBUF, &tiny, sizeof tiny);
		char mach2[96];
		snprintf(mach2, sizeof mach2, "com.steamac.vrhost.linkorder.%d", int(getpid()));
		VrLinkServer srv2(sv2[1], mach2, [](const LinkFrame &) {});

		// Fill peer receive buffer completely with VRL_TIMING datagrams.
		vrl_timing fill{};
		fill.h = {VRL_TIMING, sizeof fill};
		int filled = 0;
		while (filled < 2000 && srv2.send(&fill, sizeof fill))
			filled++;
		// Now queue a VRL_RELEASE, then a VRL_STATE (must NOT jump ahead of the release).
		srv2.release(9, 1, 42);
		vrl_state st{};
		st.h = {VRL_STATE, sizeof st};
		st.connected = 1;
		srv2.send(&st, sizeof st);
		CHECK(srv2.pending_sends() >= 2);

		// Drain peer: first non-timing packet must be VRL_RELEASE before VRL_STATE.
		bool saw_release = false, saw_state_before_release = false, saw_state = false;
		uint8_t buf[2048];
		for (int iter = 0; iter < 400 && (!saw_release || !saw_state); iter++)
		{
			pollfd pf{sv2[0], POLLIN, 0};
			if (poll(&pf, 1, 10) <= 0)
				continue;
			for (;;)
			{
				ssize_t n = recv(sv2[0], buf, sizeof buf, MSG_DONTWAIT);
				if (n <= 0)
					break;
				vrl_header h{};
				memcpy(&h, buf, sizeof h);
				if (h.type == VRL_RELEASE)
					saw_release = true;
				else if (h.type == VRL_STATE)
				{
					if (!saw_release)
						saw_state_before_release = true;
					saw_state = true;
				}
			}
		}
		CHECK(saw_release);
		CHECK(saw_state);
		CHECK(not saw_state_before_release);
		srv2.stop();
		close(sv2[0]);
	}

	// Verify peer close clears pending queues.
	{
		int sv3[2];
		REQUIRE(socketpair(AF_UNIX, SOCK_DGRAM, 0, sv3) == 0);
		int tiny = 2048;
		setsockopt(sv3[0], SOL_SOCKET, SO_RCVBUF, &tiny, sizeof tiny);
		char mach3[96];
		snprintf(mach3, sizeof mach3, "com.steamac.vrhost.linkclose.%d", int(getpid()));
		VrLinkServer srv3(sv3[1], mach3, [](const LinkFrame &) {});

		vrl_timing fill{};
		fill.h = {VRL_TIMING, sizeof fill};
		for (int i = 0; i < 2000 && srv3.send(&fill, sizeof fill); i++) {}
		srv3.release(7, 0, 1);
		vrl_state st{};
		st.h = {VRL_STATE, sizeof st};
		st.connected = 1;
		srv3.send(&st, sizeof st);
		CHECK(srv3.pending_sends() >= 2);
		close(sv3[0]);
		// Trigger send against closed peer -> queues must clear immediately.
		srv3.release(7, 0, 2);
		for (int i = 0; i < 50 && !srv3.peer_closed(); i++)
			std::this_thread::sleep_for(std::chrono::milliseconds(5));
		CHECK(srv3.peer_closed());
		CHECK(srv3.pending_sends() == 0);
		srv3.stop();
	}
	return test_result("vrlink_send");
}
