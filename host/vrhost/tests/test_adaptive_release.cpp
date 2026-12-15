// SPDX-License-Identifier: GPL-3.0-or-later
// AdaptiveRelease (--frames-in-flight auto), against a simulated game in virtual time, next to the two fixed policies:
// no limit (0) and one frame in flight (1). The game is a D3D11 game under DXMT's export latency bound: woken by
// WaitGetPoses (the clock's timing), CPU work, submit, desktop present, then blocked until the frame before the one
// just presented has finished on the GPU; the GPU runs frames in order, each from the later of its submit and the end
// of the previous one. The clock holds the timing as the policy says, then the pacer (VdSession's grid: restarted after
// a longer hold) hands it out. Measured after a warm-up: frame rate, and latency from the timing's pose sample to the
// frame's GPU end (encode, network and decode come on top, the same in every policy).
//
// What auto must do: the frame rate of no limit with about the latency of one frame in flight when GPU-bound (each
// fixed policy fails one of the two there, which the test also shows), and no worse than no limit when the GPU is not
// the bottleneck (CPU-bound, light, changing load, jitter, hitches).
#include "check.h"

#include "session/adaptive_release.h"
#include "session/frames_in_flight.h"

#include <algorithm>
#include <cstdio>
#include <functional>
#include <limits>
#include <random>
#include <vector>

using namespace vrhost;

namespace
{
constexpr ns ms = 1'000'000;
constexpr ns present_ns = 1 * ms; // desktop mirror present after the submit

enum class Policy
{
	off,
	one,
	adaptive
};

struct Load
{
	ns cpu, gpu;
	double jitter = 0; // each frame's CPU and GPU time drawn uniformly in [1 - j, 1 + j] of the nominal
};

struct Result
{
	double fps, latency_ms;
};

// Time-stepped (0.05 ms): the clock and the game run side by side. The clock releases timings (ids 1, 2, ...): with
// no limit on every pacer tick; with a policy once it allows the timing after the last one (one in flight: when that
// one is back; auto: at its release time), then on the pacer's grid. The game takes the newest timing it has not used
// when it asks (and waits for the next if there is none), so timings it never asked for are skipped, as in the guest.
Result run(Policy policy, const std::function<Load(int)> & load, ns period, int frames = 600, int warmup = 60)
{
	constexpr ns dt = 50'000;
	std::mt19937 rng(7);
	AdaptiveRelease ar;
	std::vector<ns> rel_t{0};       // release time per timing id (index = id)
	uint64_t ready_id = 0;          // newest timing id whose frame came back (FramesInFlight's last_ready_id)
	ns next_tick = 0, hold_start = -1;
	struct Frame
	{
		uint64_t id = 0;
		ns pose = 0, submit = 0, done = 0;
	};
	std::vector<Frame> f;           // the game's frames, in order
	size_t delivered = 0;
	enum { asking, cpu, presenting } phase = asking;
	ns phase_end = 0, gpu_free = 0;
	uint64_t used = 0;
	for (ns t = 0; f.size() < size_t(frames) or delivered < f.size(); t += dt)
	{
		// frames whose GPU work ended come back to the clock, in order
		while (delivered < f.size() and f[delivered].done and f[delivered].done <= t)
		{
			const Frame & x = f[delivered++];
			ar.frame(x.id, x.submit, x.done);
			ready_id = std::max(ready_id, x.id);
		}
		// the clock
		uint64_t issued = rel_t.size() - 1;
		bool may = true;
		if (policy == Policy::one)
			may = not issued or ready_id >= issued;
		else if (policy == Policy::adaptive)
			may = not issued or ar.release_time(issued) <= t;
		if (hold_start < 0)
			hold_start = t;
		if (not may and t - hold_start >= FramesInFlight::max_hold_ns)
			may = true;
		if (may)
		{
			// VdSession::next_frame_timing: on the grid, restarted when the clock comes more than a period late
			if (next_tick == 0 or t - next_tick > period)
				next_tick = t;
			if (t >= next_tick)
			{
				rel_t.push_back(t);
				ar.released(rel_t.size() - 1, t);
				next_tick += period;
				hold_start = -1;
			}
		}
		// the game
		if (phase == asking and f.size() < size_t(frames) and rel_t.size() - 1 > used)
		{
			used = rel_t.size() - 1;
			Load l = load(int(f.size()) + 1);
			std::uniform_real_distribution<double> u(1 - l.jitter, 1 + l.jitter);
			ns c = ns(l.cpu * u(rng));
			f.push_back({used, rel_t[used], t + c, 0});
			f.back().done = std::max(t + c, gpu_free) + ns(l.gpu * u(rng));
			gpu_free = f.back().done;
			phase = cpu;
			phase_end = t + c;
		}
		else if (phase == cpu and t >= phase_end)
		{
			// submitted: present, then DXMT's bound: blocked until the frame before this one is done
			phase = presenting;
			phase_end = std::max(t + present_ns, f.size() >= 2 ? f[f.size() - 2].done : 0);
		}
		else if (phase == presenting and t >= phase_end)
			phase = asking;
	}
	std::vector<double> lat;
	for (size_t k = warmup; k < f.size(); k++)
		lat.push_back((f[k].done - f[k].pose) / 1e6);
	std::sort(lat.begin(), lat.end());
	return {(f.size() - 1 - warmup) / ((f.back().done - f[warmup].done) / 1e9), lat[lat.size() / 2]};
}

struct Trio
{
	Result off, one, adaptive;
};

Trio all(const char * name, const std::function<Load(int)> & load, ns period)
{
	Trio r{run(Policy::off, load, period), run(Policy::one, load, period), run(Policy::adaptive, load, period)};
	printf("%-28s off %5.1f fps %5.1f ms | one in flight %5.1f fps %5.1f ms | auto %5.1f fps %5.1f ms\n", name, r.off.fps,
	       r.off.latency_ms, r.one.fps, r.one.latency_ms, r.adaptive.fps, r.adaptive.latency_ms);
	return r;
}

Load constant(ns cpu, ns gpu, double jitter = 0)
{
	return {cpu, gpu, jitter};
}
struct SinkSimResult
{
	double encoded_fps;
	int composed, encoded, superseded;
	bool ever_throttled;
	bool recovered_at_end;
};

// Virtual-time simulation including a 1-deep latest-wins encoder sink (like SessionEncoderSink):
// every delivered frame from the game is composed before entering the 1-deep sink slot; if a slot
// already waits while the encoder is busy, the older composed frame is superseded (wasted compose).
SinkSimResult run_with_sink(bool enable_backoff, bool feed_encoded, const std::function<Load(int)> & load,
                            const std::function<ns(int)> & encode_time, ns period, int total_frames)
{
	constexpr ns dt = 50'000;
	AdaptiveRelease ar;
	std::vector<ns> rel_t{0};
	ns next_tick = 0, hold_start = -1;
	struct Frame
	{
		uint64_t id = 0;
		ns pose = 0, submit = 0, done = 0;
	};
	std::vector<Frame> f;
	size_t delivered = 0;
	enum { asking, cpu, presenting } phase = asking;
	ns phase_end = 0, gpu_free = 0;
	uint64_t used = 0;

	// 1-deep latest-wins encoder sink
	bool enc_busy = false, has_queued = false;
	ns enc_end = 0;
	int composed = 0, encoded = 0, superseded = 0;
	ns first_enc = 0, last_enc = 0;
	bool ever_throttled = false;

	for (ns t = 0; encoded < total_frames and t < 60'000 * ms; t += dt)
	{
		if (enc_busy and t >= enc_end)
		{
			enc_busy = false;
			encoded++;
			if (not first_enc)
				first_enc = t;
			last_enc = t;
			if (enable_backoff and feed_encoded)
				ar.encoded(t, encode_time(encoded));
			if (has_queued)
			{
				has_queued = false;
				enc_busy = true;
				enc_end = t + encode_time(encoded + 1);
			}
		}

		while (delivered < f.size() and f[delivered].done and f[delivered].done <= t)
		{
			const Frame & x = f[delivered++];
			ar.frame(x.id, x.submit, x.done);
			composed++;
			if (not enc_busy)
			{
				enc_busy = true;
				enc_end = t + encode_time(encoded + 1);
			}
			else
			{
				if (has_queued)
				{
					superseded++;
					if (enable_backoff)
						ar.superseded(t, 1);
				}
				has_queued = true;
			}
			if (ar.throttled())
				ever_throttled = true;
		}

		uint64_t issued = rel_t.size() - 1;
		bool may = not enable_backoff or not issued or ar.release_time(issued) <= t;
		if (hold_start < 0)
			hold_start = t;
		if (not may and t - hold_start >= FramesInFlight::max_hold_ns)
			may = true;
		if (may)
		{
			if (next_tick == 0 or t - next_tick > period)
				next_tick = t;
			if (t >= next_tick)
			{
				rel_t.push_back(t);
				ar.released(rel_t.size() - 1, t);
				next_tick += period;
				hold_start = -1;
			}
		}

		if (phase == asking and rel_t.size() - 1 > used)
		{
			used = rel_t.size() - 1;
			Load l = load(int(f.size()) + 1);
			f.push_back({used, rel_t[used], t + l.cpu, 0});
			f.back().done = std::max(t + l.cpu, gpu_free) + l.gpu;
			gpu_free = f.back().done;
			phase = cpu;
			phase_end = t + l.cpu;
		}
		else if (phase == cpu and t >= phase_end)
		{
			phase = presenting;
			phase_end = std::max(t + present_ns, f.size() >= 2 ? f[f.size() - 2].done : 0);
		}
		else if (phase == presenting and t >= phase_end)
			phase = asking;
	}
	double fps = (encoded > 1 and last_enc > first_enc) ? (encoded - 1) / ((last_enc - first_enc) / 1e9) : 0;
	return {fps, composed, encoded, superseded, ever_throttled, not ar.throttled()};
}
} // namespace

int main()
{
	const ns p72 = 1'000'000'000 / 72;
	{
		// GPU-bound (VRChat on an M2: ~10 ms CPU, ~40 ms GPU): no limit queues behind the GPU, one in flight idles it
		Trio r = all("GPU-bound 10/40 ms", [](int) { return constant(10 * ms, 40 * ms); }, p72);
		CHECK(r.off.latency_ms > r.one.latency_ms + 20); // the problem: the pose waits a GPU frame
		CHECK(r.one.fps < 0.9 * r.off.fps);              // the fixed limit's cost
		CHECK(r.adaptive.fps >= 0.97 * r.off.fps);
		CHECK(r.adaptive.latency_ms <= r.one.latency_ms + 5);
	}
	{
		// the same with frame-to-frame jitter of +-25 %
		Trio r = all("GPU-bound, jitter 25 %", [](int) { return constant(10 * ms, 40 * ms, 0.25); }, p72);
		CHECK(r.adaptive.fps >= 0.93 * r.off.fps);
		CHECK(r.adaptive.latency_ms <= r.off.latency_ms - 15);
	}
	{
		// heavier CPU share, still GPU-bound
		Trio r = all("GPU-bound 25/40 ms", [](int) { return constant(25 * ms, 40 * ms); }, p72);
		CHECK(r.adaptive.fps >= 0.97 * r.off.fps);
		CHECK(r.adaptive.latency_ms <= r.one.latency_ms + 5);
	}
	{
		// CPU-bound: nothing to gain, nothing may be lost
		Trio r = all("CPU-bound 35/15 ms", [](int) { return constant(35 * ms, 15 * ms); }, p72);
		CHECK(r.adaptive.fps >= 0.97 * r.off.fps);
		CHECK(r.adaptive.latency_ms <= r.off.latency_ms + 2);
	}
	{
		// light game at the display rate
		Trio r = all("light 5/8 ms", [](int) { return constant(5 * ms, 8 * ms); }, p72);
		CHECK(r.adaptive.fps >= 0.97 * r.off.fps);
		CHECK(r.adaptive.latency_ms <= r.off.latency_ms + 2);
	}
	{
		// the load changes: GPU-bound, then CPU-bound, then GPU-bound again (a world change)
		Trio r = all("GPU -> CPU -> GPU", [](int k) { return k > 200 and k <= 400 ? constant(35 * ms, 15 * ms) : constant(10 * ms, 40 * ms); }, p72);
		CHECK(r.adaptive.fps >= 0.95 * r.off.fps);
		CHECK(r.adaptive.latency_ms <= r.off.latency_ms - 10);
	}
	{
		// a hitch every 50 frames (a 150 ms CPU frame, e.g. a garbage collection)
		Trio r = all("GPU-bound + CPU hitches", [](int k) { return k % 50 ? constant(10 * ms, 40 * ms) : constant(150 * ms, 40 * ms); }, p72);
		CHECK(r.adaptive.fps >= 0.95 * r.off.fps);
		CHECK(r.adaptive.latency_ms <= r.one.latency_ms + 5);
	}
	{
		// 120 Hz headset, GPU-bound
		Trio r = all("GPU-bound 10/40 ms, 120 Hz", [](int) { return constant(10 * ms, 40 * ms); }, 1'000'000'000 / 120);
		CHECK(r.adaptive.fps >= 0.97 * r.off.fps);
		CHECK(r.adaptive.latency_ms <= r.one.latency_ms + 5);
	}
	{
		// no estimate before frames come back: the first frames are not held
		AdaptiveRelease ar;
		ar.released(1, 0);
		CHECK(ar.release_time(1) <= 0);
		CHECK(not ar.gpu_bound());
		CHECK(not ar.throttled());
	}
	{
		// isolated single superseded frame does not trigger backoff
		AdaptiveRelease ar;
		ar.released(1, 10 * ms);
		ar.frame(1, 12 * ms, 20 * ms);
		ar.superseded(20 * ms, 1);
		CHECK(not ar.throttled());
		CHECK(ar.release_time(1) <= 0);

		// sustained superseded frames engage backoff even at t=0 release timestamp
		ar.released(2, 24 * ms);
		ar.frame(2, 26 * ms, 34 * ms);
		ar.superseded(34 * ms, 1);
		CHECK(ar.throttled());
		CHECK(ar.throttle_ns() >= AdaptiveRelease::min_throttle_ns);
		CHECK(ar.release_time(2) == 24 * ms + ar.throttle_ns());

		// idle gap resets stale throttle
		ar.arrived(34 * ms + AdaptiveRelease::idle_reset_ns + ms);
		CHECK(not ar.throttled());
		CHECK(ar.throttle_ns() == 0);
	}
	{
		// Must-Fix #1 regression: active throttle > 0 that suppresses supersedes for > 600 ms (> idle_reset_ns)
		// with continuous frame arrivals must NOT reset to 0 on the next supersede; probing widens probe_interval.
		AdaptiveRelease ar;
		ns t = 0;
		for (int i = 1; i <= 5; ++i)
		{
			t += 20 * ms;
			ar.released(uint64_t(i), t);
			ar.frame(uint64_t(i), t + 2 * ms, t + 10 * ms);
			ar.encoded(t + 10 * ms, 40 * ms);
		}
		ar.superseded(t + 10 * ms, 2);
		REQUIRE(ar.throttled());
		CHECK(ar.probe_interval() == AdaptiveRelease::base_probe_after);

		// Drive clean frames every 40 ms for > 600 ms (> idle_reset_ns = 500 ms).
		// Note: after base_probe_after (8) clean frames, ar probes downward once, so throttle dips slightly and
		// enters `probing` before the supersede arrives at t_sup > 600 ms after the previous supersede.
		// Drive clean frames paced by throttle (~42 ms) without supersedes for > 600 ms (> idle_reset_ns = 500 ms)
		// until throttle trims to encode duration (39 ms) and enters downward probing, then hit a supersede > 600 ms.
		ns first_sup_t = t + 10 * ms;
		ns last_t = t + 10 * ms;
		uint64_t fid = 6;
		for (int k = 0; k < 18; ++k)
		{
			last_t += 42 * ms;
			ar.released(fid, last_t - 10 * ms);
			ar.frame(fid, last_t - 5 * ms, last_t);
			ar.encoded(last_t, 38 * ms);
			++fid;
		}
		CHECK(last_t - first_sup_t > 600 * ms); // 756 ms > idle_reset_ns (500 ms)
		CHECK(ar.throttled());
		ns before_probe_sup = ar.throttle_ns();
		last_t += 42 * ms;
		ar.superseded(last_t, 1);
		CHECK(ar.throttled());
		CHECK(ar.throttle_ns() > before_probe_sup);
		CHECK(ar.probe_interval() == AdaptiveRelease::base_probe_after * 2);
	}
	{
		// Must-Fix #2 regression: backoff triggered on cold start (frames 1-3, in_period.n < min_samples -> no baseline)
		// must still recover cleanly to throttle == 0 once encode duration drops to 5 ms.
		AdaptiveRelease ar;
		ar.released(1, 10 * ms);
		ar.frame(1, 12 * ms, 20 * ms);
		ar.encoded(20 * ms, 30 * ms);
		ar.superseded(20 * ms, 1);
		ar.released(2, 20 * ms);
		ar.frame(2, 22 * ms, 30 * ms);
		ar.encoded(30 * ms, 30 * ms);
		ar.superseded(30 * ms, 1);
		REQUIRE(ar.throttled());

		ns cur = 30 * ms;
		for (uint64_t k = 3; k <= 80 and ar.throttled(); ++k)
		{
			cur += 14 * ms;
			ar.released(k, cur - 4 * ms);
			ar.frame(k, cur - 2 * ms, cur);
			ar.encoded(cur, 5 * ms);
		}
		CHECK(not ar.throttled());
		CHECK(ar.throttle_ns() == 0);
	}
	{
		// fast light game (5/8 ms at 72 Hz) against slow encoder (22 ms): sustained superseded throttles wasted composes
		// without costing encoded FPS (tested both with and without encoded() feedback)
		auto light = [](int) { return constant(5 * ms, 8 * ms); };
		auto slow_enc = [](int) { return 22 * ms; };
		auto base = run_with_sink(false, false, light, slow_enc, p72, 180);
		auto opt_sup_only = run_with_sink(true, false, light, slow_enc, p72, 180);
		auto opt_with_enc = run_with_sink(true, true, light, slow_enc, p72, 180);
		printf("sink fast+slow_enc: base sup=%d/%d (%.1f fps) | sup_only sup=%d/%d (%.1f fps) | with_enc sup=%d/%d (%.1f fps)\n",
		       base.superseded, base.composed, base.encoded_fps, opt_sup_only.superseded, opt_sup_only.composed,
		       opt_sup_only.encoded_fps, opt_with_enc.superseded, opt_with_enc.composed, opt_with_enc.encoded_fps);
		CHECK(base.superseded >= 40);
		CHECK(opt_sup_only.ever_throttled);
		CHECK(opt_sup_only.superseded <= base.superseded / 4);
		CHECK(opt_sup_only.encoded_fps >= 0.94 * base.encoded_fps);
		CHECK(opt_with_enc.ever_throttled);
		CHECK(opt_with_enc.superseded <= 8);
		CHECK(opt_with_enc.encoded_fps >= 0.94 * base.encoded_fps);
	}
	{
		// GPU-bound game (2/14 ms at 72 Hz) outpacing 22 ms encoder, then encode headroom returns (22 ms -> 6 ms):
		// throttles during contention, then cleanly unthrottles when headroom returns (with and without encoded())
		auto game = [](int) { return constant(2 * ms, 14 * ms); };
		auto dynamic_enc = [](int k) { return k <= 120 ? 22 * ms : 6 * ms; };
		auto base = run_with_sink(false, false, game, dynamic_enc, p72, 300);
		auto opt_sup = run_with_sink(true, false, game, dynamic_enc, p72, 300);
		auto opt = run_with_sink(true, true, game, dynamic_enc, p72, 300);
		printf("sink dynamic enc: base sup=%d/%d (%.1f fps) | sup_only sup=%d/%d (%.1f fps, rec=%d) | auto sup=%d/%d (%.1f fps, rec=%d)\n",
		       base.superseded, base.composed, base.encoded_fps, opt_sup.superseded, opt_sup.composed,
		       opt_sup.encoded_fps, int(opt_sup.recovered_at_end), opt.superseded, opt.composed, opt.encoded_fps,
		       int(opt.recovered_at_end));
		CHECK(base.superseded >= 25);
		CHECK(opt_sup.ever_throttled);
		CHECK(opt_sup.superseded <= base.superseded / 3);
		CHECK(opt_sup.recovered_at_end);
		CHECK(opt_sup.encoded_fps >= 0.94 * base.encoded_fps);
		CHECK(opt.ever_throttled);
		CHECK(opt.superseded <= 8);
		CHECK(opt.recovered_at_end);
		CHECK(opt.encoded_fps >= 0.94 * base.encoded_fps);
	}
	{
		// GPU-bound game already slower than encoder (10/40 ms vs 20 ms encode): never throttled by encode backoff
		auto heavy = [](int) { return constant(10 * ms, 40 * ms); };
		auto fast_enc = [](int) { return 20 * ms; };
		auto r = run_with_sink(true, true, heavy, fast_enc, p72, 120);
		CHECK(not r.ever_throttled);
		CHECK(r.superseded == 0);
	}
	return test_result("adaptive_release");
}
