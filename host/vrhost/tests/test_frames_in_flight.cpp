// SPDX-License-Identifier: GPL-3.0-or-later
// FramesInFlight (the frame clock's --frames-in-flight limit): the next frame is held until enough released frames are
// copied, released as soon as the copy arrives, never held while the game renders nothing, never longer than two frame
// periods, and released at shutdown.
#include "check.h"

#include "session/clock.h"
#include "session/frames_in_flight.h"

#include <chrono>
#include <cstdio>
#include <future>
#include <thread>

using namespace vrhost;

static double ms_since(ns t0)
{
	return (now_ns() - t0) / 1e6;
}

int main()
{
	const ns period = 50'000'000; // wide enough that 'at once', 'held' and 'timed out' stay apart on a loaded machine

	{
		// off, and before the first frame: never holds
		FramesInFlight off(0);
		CHECK(not off.enabled());
		CHECK(off.wait(5, period, now_ns()));
		FramesInFlight on(2);
		CHECK(on.enabled());
		ns t0 = now_ns();
		CHECK(on.wait(0, period, now_ns()));
		CHECK(ms_since(t0) < 40);
	}
	{
		// N = 2: frame 5 issued, 4 copied -> frame 6 may start at once (CPU of 6 overlaps the GPU of 5)
		FramesInFlight g(2);
		g.ready(4, now_ns());
		ns t0 = now_ns();
		CHECK(g.wait(5, period, now_ns()));
		CHECK(ms_since(t0) < 40);
	}
	{
		// N = 2: only frame 3 copied -> held until the copy of 4 arrives, then released before the bound
		FramesInFlight g(2);
		g.ready(3, now_ns());
		ns t0 = now_ns();
		auto copy = std::async(std::launch::async, [&] {
			std::this_thread::sleep_for(std::chrono::milliseconds(20));
			g.ready(4, now_ns());
		});
		CHECK(g.wait(5, period, now_ns()));
		double waited = ms_since(t0);
		CHECK(waited >= 19 and waited < 99);
		copy.get();
	}
	{
		// N = 1: the previous frame itself must be copied
		FramesInFlight g(1);
		g.ready(4, now_ns());
		auto copy = std::async(std::launch::async, [&] {
			std::this_thread::sleep_for(std::chrono::milliseconds(20));
			g.ready(5, now_ns());
		});
		ns t0 = now_ns();
		CHECK(g.wait(5, period, now_ns()));
		CHECK(ms_since(t0) >= 19);
		copy.get();
	}
	{
		// a GPU-bound game: 100 Hz display, 60 ms GPU frames -> held until the copy, not released after two periods
		// (the bound is time, not display periods; with a two-period bound the limit never held a frame)
		FramesInFlight g(1);
		const ns fast = 10'000'000;
		g.ready(4, now_ns());
		auto copy = std::async(std::launch::async, [&] {
			std::this_thread::sleep_for(std::chrono::milliseconds(60));
			g.ready(5, now_ns());
		});
		ns t0 = now_ns();
		CHECK(g.wait(5, fast, now_ns()));
		double waited = ms_since(t0);
		CHECK(waited >= 59 and waited < FramesInFlight::max_hold_ns / 1e6);
		copy.get();
	}
	{
		// copies arriving out of order keep the newest id
		FramesInFlight g(1);
		g.ready(6, now_ns());
		g.ready(5, now_ns());
		ns t0 = now_ns();
		CHECK(g.wait(6, period, now_ns()));
		CHECK(ms_since(t0) < 40);
	}
	{
		// a copy that never comes (frame dropped): released after max(two periods, max_hold_ns), reported as a timeout
		FramesInFlight g(2);
		g.ready(3, now_ns());
		ns t0 = now_ns();
		CHECK(not g.wait(10, period, now_ns()));
		double waited = ms_since(t0);
		CHECK(waited >= 99 and waited < 1000);
	}
	{
		// the game rendered nothing for idle_periods (loading, paused): not held at all
		FramesInFlight g(2);
		ns now = now_ns();
		g.ready(3, now - FramesInFlight::idle_periods * period);
		ns t0 = now_ns();
		CHECK(g.wait(10, period, now));
		CHECK(ms_since(t0) < 40);
	}
	{
		// shutdown releases a held clock
		FramesInFlight g(2);
		g.ready(3, now_ns());
		auto stop = std::async(std::launch::async, [&] {
			std::this_thread::sleep_for(std::chrono::milliseconds(3));
			g.shutdown();
		});
		ns t0 = now_ns();
		g.wait(10, 1'000'000'000, now_ns());
		CHECK(ms_since(t0) < 500);
		stop.get();
	}
	{
		// auto, no estimate yet (no frame came back): not held
		FramesInFlight g(FramesInFlight::adaptive);
		CHECK(g.enabled() and g.is_adaptive());
		g.released(1, now_ns());
		g.ready(1, now_ns());
		ns t0 = now_ns();
		CHECK(g.wait(2, period, now_ns()));
		CHECK(ms_since(t0) < 40);
	}
	{
		// auto, GPU-bound history (CPU 10 ms, GPU 40 ms, frames back to back): frame 6 went out 5 ms ago, so the GPU
		// should finish it in 45 ms and frame 7 goes out 10 ms + margin before that, about 33 ms from now
		FramesInFlight g(FramesInFlight::adaptive);
		const ns ms = 1'000'000, base = now_ns();
		for (uint64_t i = 1; i <= 5; i++)
		{
			ns copied = base - ns(5 - i) * 40 * ms, submit = copied - 40 * ms;
			g.released(i, submit - 10 * ms);
			g.ready(i, copied, submit, copied);
		}
		g.released(6, base - 5 * ms);
		auto e = g.estimate();
		CHECK(e.holding and e.cpu == 10 * ms and e.gpu == 40 * ms);
		CHECK(g.wait(6, period, base));
		double waited = ms_since(base);
		CHECK(waited >= 30 and waited < 60);
	}
	{
		// auto, frame 6 comes back early (its GPU work ended at once): released then, not at the predicted time
		FramesInFlight g(FramesInFlight::adaptive);
		const ns ms = 1'000'000, base = now_ns();
		for (uint64_t i = 1; i <= 5; i++)
		{
			ns copied = base - ns(5 - i) * 40 * ms, submit = copied - 40 * ms;
			g.released(i, submit - 10 * ms);
			g.ready(i, copied, submit, copied);
		}
		g.released(6, base - 5 * ms);
		auto back = std::async(std::launch::async, [&] {
			std::this_thread::sleep_for(std::chrono::milliseconds(5));
			ns t = now_ns();
			g.ready(6, t, t - 1 * ms, t);
		});
		CHECK(g.wait(6, period, base));
		double waited = ms_since(base);
		CHECK(waited >= 4 and waited < 25);
		back.get();
	}
	{
		// auto, a GPU frame longer than the bound (150 ms): held for max_hold_ns, reported as a timeout
		FramesInFlight g(FramesInFlight::adaptive);
		const ns ms = 1'000'000, base = now_ns();
		for (uint64_t i = 1; i <= 5; i++)
		{
			ns copied = base - ns(5 - i) * 150 * ms, submit = copied - 150 * ms;
			g.released(i, submit - 10 * ms);
			g.ready(i, copied, submit, copied);
		}
		g.released(6, base);
		CHECK(not g.wait(6, period, base));
		double waited = ms_since(base);
		CHECK(waited >= 99 and waited < 300);
	}
	{
		// auto, isolated single superseded frame does not throttle; sustained superseded frames hold wait()
		// and clean recovery unthrottles when encode headroom returns
		FramesInFlight g(FramesInFlight::adaptive);
		const ns ms = 1'000'000, fast_period = 10 * ms;
		ns base = now_ns();
		for (uint64_t i = 1; i <= 4; i++)
		{
			ns t = base - ns(4 - i) * 10 * ms;
			g.released(i, t - 4 * ms);
			g.ready(i, t, t - 2 * ms, t);
			g.encoded(t, 8 * ms);
		}
		g.report_superseded(1, base);
		auto e0 = g.estimate();
		CHECK(not e0.throttled and not e0.holding);
		ns t0 = now_ns();
		CHECK(g.wait(4, fast_period, t0));
		CHECK(ms_since(t0) < 15);

		// encode slows to 30 ms and supersedes frames 5 and 6
		for (uint64_t i = 5; i <= 6; i++)
		{
			ns t = base + ns(i - 4) * 10 * ms;
			g.released(i, t - 4 * ms);
			g.ready(i, t, t - 2 * ms, t);
			g.encoded(t, 30 * ms);
			g.report_superseded(i - 3, t); // cumulative 2, 3
		}
		auto e1 = g.estimate();
		CHECK(e1.throttled and e1.throttle_ns >= 30 * ms);

		ns rel_t = now_ns();
		g.released(7, rel_t);
		g.ready(7, rel_t);
		CHECK(g.wait(7, fast_period, rel_t));
		double waited = ms_since(rel_t);
		CHECK(waited >= (e1.throttle_ns / 1e6) - 3.0 and waited < 99);

		// sink rebuild drops cumulative superseded counter back to 0 without spurious underflow delta
		g.report_superseded(0, now_ns());
		CHECK(g.estimate().throttled);

		// headroom returns (encode duration drops to 5 ms) and clean frames arrive -> throttle recovers to 0
		ns rec_t = now_ns();
		for (uint64_t k = 8; k <= 40 and g.estimate().throttled; k++)
		{
			rec_t += 10 * ms;
			g.released(k, rec_t - 4 * ms);
			g.ready(k, rec_t, rec_t - 2 * ms, rec_t);
			g.encoded(rec_t, 5 * ms);
		}
		auto e2 = g.estimate();
		CHECK(not e2.throttled and e2.throttle_ns == 0);
	}
	{
		// auto, cold-start backoff before min_samples still recovers cleanly to 0 when encode headroom returns
		FramesInFlight g(FramesInFlight::adaptive);
		const ns ms = 1'000'000;
		ns t = now_ns();
		g.released(1, t);
		g.ready(1, t + 8 * ms, t + 2 * ms, t + 8 * ms);
		g.encoded(t + 8 * ms, 28 * ms);
		g.superseded(t + 8 * ms, 2);
		CHECK(g.estimate().throttled);
		ns rec_t = t + 8 * ms;
		for (uint64_t k = 2; k <= 50 and g.estimate().throttled; k++)
		{
			rec_t += 12 * ms;
			g.released(k, rec_t - 4 * ms);
			g.ready(k, rec_t, rec_t - 2 * ms, rec_t);
			g.encoded(rec_t, 5 * ms);
		}
		CHECK(not g.estimate().throttled and g.estimate().throttle_ns == 0);
	}
	{
		// auto, stale idle game clears throttle and never holds
		FramesInFlight g(FramesInFlight::adaptive);
		const ns ms = 1'000'000;
		ns base = now_ns();
		g.ready(1, base - 500 * ms);
		g.superseded(base - 500 * ms, 3);
		CHECK(g.estimate().throttled);
		g.released(2, base);
		ns t0 = now_ns();
		CHECK(g.wait(2, period, base));
		CHECK(ms_since(t0) < 20);
		CHECK(not g.estimate().throttled);
	}
	{
		// reset() clears last_id / last_ready_id across headset reconnect so frame_id restarting at 1 works
		FramesInFlight g(1);
		g.ready(500, now_ns());
		g.reset();
		g.ready(1, now_ns());
		auto copy = std::async(std::launch::async, [&] {
			std::this_thread::sleep_for(std::chrono::milliseconds(10));
			g.ready(2, now_ns());
		});
		ns t0 = now_ns();
		CHECK(g.wait(2, period, now_ns()));
		CHECK(ms_since(t0) >= 8);
		copy.get();
	}
	{
		// huge id gap + UINT64_MAX in release_time() does not spin or hang
		AdaptiveRelease ar;
		const ns ms = 1'000'000, base = now_ns();
		for (uint64_t i = 1; i <= 4; i++)
		{
			ar.released(i, base + i * 50 * ms);
			ar.frame(i, base + i * 50 * ms + 10 * ms, base + i * 50 * ms + 50 * ms);
		}
		ns t0 = now_ns();
		(void)ar.release_time(UINT64_MAX);
		CHECK(ms_since(t0) < 20);
	}
	{
		// superseded_now = true in ready() does not advance clean_streak on the same frame
		AdaptiveRelease ar;
		ns t = now_ns();
		for (uint64_t i = 1; i <= 5; i++)
		{
			ar.released(i, t + i * 10 * 1'000'000LL);
			ar.frame(i, t + i * 10 * 1'000'000LL + 2'000'000LL, t + i * 10 * 1'000'000LL + 8'000'000LL);
		}
		ar.superseded(t + 60'000'000LL, 2);
		CHECK(ar.throttled());
		uint32_t before = ar.probe_interval();
		ar.frame(6, t + 70'000'000LL, t + 76'000'000LL, true);
		CHECK(ar.probe_interval() == before);
	}
	return test_result("frames_in_flight");
}
