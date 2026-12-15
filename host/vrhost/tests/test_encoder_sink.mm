// SPDX-License-Identifier: GPL-3.0-or-later
// SessionEncoderSink hands the composed frame to its own encode thread: encode() returns while the session still
// encodes and sends the frame before (the link thread releases the game's images and composes the next frame meanwhile),
// one frame waits at most and a newer one replaces it, and every submitted frame keeps its id, poses and buffers. A frame
// the encoder's watchdog gave up is counted and dropped without failing the sink. The encode thread runs at
// user-interactive QoS.
#include "pipeline/vr_pipeline.h"
#include "encoder/vt_encoder.h"
#include "session/clock.h"
#include "session/frames_in_flight.h"
#include "session/thread_qos.h"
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
	int submit_sleep_ms = 0;
	std::vector<uint64_t> ids;
	std::vector<bool> surfaces_ok;
	std::vector<qos_class_t> qos; // of the thread that called submit()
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
		qos_class_t q = QOS_CLASS_UNSPECIFIED;
		int rel = 0;
		pthread_get_qos_class_np(pthread_self(), &q, &rel);
		qos.push_back(q);
		surfaces_ok.push_back(f.eye[0].surface and f.eye[1].surface and f.eye[0].surface != f.eye[1].surface and
		                      f.pose[1].position[0] == float(f.frame_id));
		bool do_stall = (f.frame_id == stall_id);
		int sleep_ms = submit_sleep_ms;
		l.unlock();
		if (sleep_ms > 0)
			std::this_thread::sleep_for(std::chrono::milliseconds(sleep_ms));
		if (do_stall)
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
	// set_encode_thread_qos() (also the per-eye threads of WivrnSession/VdSession::submit): a new std::thread does not
	// inherit its creator's class, so it has to be asked for on every encode thread
	{
		qos_class_t before = QOS_CLASS_UNSPECIFIED, after = QOS_CLASS_UNSPECIFIED, child = QOS_CLASS_UNSPECIFIED;
		auto get = [] {
			qos_class_t q = QOS_CLASS_UNSPECIFIED;
			int rel = 0;
			pthread_get_qos_class_np(pthread_self(), &q, &rel);
			return q;
		};
		std::thread t([&] {
			before = get();
			set_encode_thread_qos();
			after = get();
			std::thread([&] { child = get(); }).join();
		});
		t.join();
		printf("thread QoS: new thread %#x, after set_encode_thread_qos %#x, its new thread %#x\n", before, after, child);
		CHECK(after == QOS_CLASS_USER_INTERACTIVE); // (child: macOS behaviour, printed only)
	}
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
		// the encode thread runs at user-interactive QoS (session/thread_qos.h)
		CHECK(s.qos.size() == 2);
		for (qos_class_t q: s.qos)
			CHECK(q == QOS_CLASS_USER_INTERACTIVE);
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
	// encode_ns_to + last_encode_ns() track submit() duration and superseded + encoded feedback drives FramesInFlight
	{
		GateSession s4;
		s4.submit_sleep_ms = 25;
		std::atomic<uint64_t> sup_live{0}, stall_live{0};
		std::atomic<int64_t> enc_live{0};
		FramesInFlight fif(FramesInFlight::adaptive);
		SessionEncoderSink sink(
		        s4, 64, 32,
		        [&](const LinkFrame &, int64_t sent_t) { fif.encoded(sent_t, enc_live.load(std::memory_order_relaxed)); },
		        &sup_live, &stall_live, &enc_live);
		s4.release(1);
		push(sink, 100);
		CHECK(s4.wait_entered(1));
		// queue and supersede while frame 100 is sleeping inside submit()
		push(sink, 101);
		push(sink, 102);
		push(sink, 103);
		fif.report_superseded(sup_live.load(std::memory_order_relaxed), now_ns());
		s4.release(1);
		sink.drain();
		CHECK(sup_live == 2);
		CHECK(enc_live >= 20'000'000);
		CHECK(sink.last_encode_ns() == enc_live.load());
		CHECK(fif.estimate().throttled and fif.estimate().throttle_ns > 0);
		// clean fast encodes recover throttle back to false
		s4.submit_sleep_ms = 0;
		for (uint64_t id = 104; id < 150 and fif.estimate().throttled; id++)
		{
			s4.release(1);
			push(sink, id);
			sink.drain();
		}
		CHECK(not fif.estimate().throttled and fif.estimate().throttle_ns == 0);
	}
	printf("encoder_sink: %s\n", failures ? "FAILED" : "ok");
	return failures ? 1 : 0;
}
