// SPDX-License-Identifier: GPL-3.0-or-later
// SessionEncoderSink hands the composed frame to its own encode thread: encode() returns while the session still
// encodes and sends the frame before (the link thread releases the game's images and composes the next frame meanwhile),
// one frame waits at most and a newer one replaces it, and every submitted frame keeps its id, poses and buffers. A frame
// the encoder's watchdog gave up is counted and dropped without failing the sink.
#include "pipeline/vr_pipeline.h"
#include "encoder/vt_encoder.h"
#include "session/clock.h"
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <mutex>
#include <vector>

using namespace vrhost;

static int failures = 0;
#define CHECK(c)                                                                     \
	do                                                                               \
	{                                                                                \
		if (not(c))                                                                  \
		{                                                                            \
			fprintf(stderr, "%s:%d: CHECK(%s) failed\n", __FILE__, __LINE__, #c);    \
			failures++;                                                              \
		}                                                                            \
	} while (0)

// submit() blocks until the test opens the gate; records what it got
struct GateSession final : VrSession
{
	std::mutex m;
	std::condition_variable cv;
	int open = 0, entered = 0;
	std::vector<uint64_t> ids;
	std::vector<bool> surfaces_ok;
	uint64_t stall_id = ~0ull; // submit() of this frame throws EncodeStalled, as WivrnSession/VdSession pass it on
	void start(SessionListener *) override {}
	void stop() override {}
	bool connected() const override { return true; }
	std::optional<HeadsetInfo> headset() const override { return std::nullopt; }
	FrameTiming next_frame_timing() override { return {}; }
	bool views_at(ns, std::array<Pose, 2> &, std::array<Fov, 2> &) override { return false; }
	std::optional<TrackedPose> pose_at(Device, ns) override { return std::nullopt; }
	void submit(const Frame & f) override
	{
		std::unique_lock l(m);
		entered++;
		cv.notify_all();
		cv.wait(l, [&] { return open > 0; });
		open--;
		ids.push_back(f.frame_id);
		surfaces_ok.push_back(f.eye[0].surface and f.eye[1].surface and f.eye[0].surface != f.eye[1].surface and
		                      f.pose[1].position[0] == float(f.frame_id));
		if (f.frame_id == stall_id)
			throw EncodeStalled("test stall");
	}
	void haptics(Device, float, float, float) override {}
	void request_idr() override {}
	void send_audio(std::span<const int16_t>) override {}
	void set_microphone(bool) override {}
	void release(int n)
	{
		std::lock_guard l(m);
		open += n;
		cv.notify_all();
	}
	bool wait_entered(int n)
	{
		std::unique_lock l(m);
		return cv.wait_for(l, std::chrono::seconds(5), [&] { return entered >= n; });
	}
};

static void push(SessionEncoderSink & sink, uint64_t id)
{
	LinkFrame lf{};
	lf.frame_id = id;
	lf.pose[1][4] = float(id);
	for (int e = 0; e < 2; e++)
	{
		CVPixelBufferRef b = sink.acquire(e);
		CHECK(b != nullptr);
		sink.encode(e, b, lf, FoveationParams{});
		CVPixelBufferRelease(b); // the bridge's reference; the sink keeps its own
	}
}

int main()
{
	GateSession s;
	std::vector<uint64_t> sent;
	std::mutex sm;
	{
		SessionEncoderSink sink(s, 64, 32, [&](const LinkFrame & lf, int64_t) {
			std::lock_guard l(sm);
			sent.push_back(lf.frame_id);
		});
		// frame 1 enters submit and blocks there; encode() must not wait for it
		auto t0 = std::chrono::steady_clock::now();
		push(sink, 1);
		CHECK(s.wait_entered(1));
		push(sink, 2); // waits
		push(sink, 3); // replaces 2
		push(sink, 4); // replaces 3
		auto dt = std::chrono::steady_clock::now() - t0;
		CHECK(dt < std::chrono::seconds(2));
		CHECK(sink.superseded() == 2);
		s.release(1); // frame 1 done, frame 4 enters
		CHECK(s.wait_entered(2));
		s.release(1);
		sink.drain();
		CHECK((s.ids == std::vector<uint64_t>{1, 4}));
		for (bool ok: s.surfaces_ok)
			CHECK(ok);
		std::lock_guard l(sm);
		CHECK((sent == std::vector<uint64_t>{1, 4}));
	}
	// destroying a sink with a frame blocked in submit and one waiting: joins after the submit, drops the waiting one
	{
		GateSession s2;
		auto sink = std::make_unique<SessionEncoderSink>(s2, 64, 32);
		push(*sink, 10);
		CHECK(s2.wait_entered(1));
		push(*sink, 11);
		std::thread opener([&] {
			std::this_thread::sleep_for(std::chrono::milliseconds(50));
			s2.release(1);
		});
		sink.reset();
		opener.join();
		CHECK((s2.ids == std::vector<uint64_t>{10}));
	}
	// a frame the encoder's watchdog gave up (EncodeStalled): counted, dropped, not a failure; the next frame goes on
	{
		GateSession s3;
		s3.stall_id = 21;
		std::atomic<uint64_t> live{0};
		std::vector<uint64_t> sent3;
		SessionEncoderSink sink(
		        s3, 64, 32, [&](const LinkFrame & lf, int64_t) { sent3.push_back(lf.frame_id); }, nullptr, &live);
		s3.release(3);
		for (uint64_t id: {20, 21, 22})
		{
			push(sink, id);
			sink.drain();
		}
		CHECK(sink.stalls() == 1);
		CHECK(live == 1);
		CHECK(not sink.failed());
		CHECK((s3.ids == std::vector<uint64_t>{20, 21, 22}));
		CHECK((sent3 == std::vector<uint64_t>{20, 22}));
	}
	printf("encoder_sink: %s\n", failures ? "FAILED" : "ok");
	return failures ? 1 : 0;
}
