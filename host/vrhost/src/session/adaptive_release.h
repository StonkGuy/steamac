// SPDX-License-Identifier: GPL-3.0-or-later
// Adaptive release of the frame clock (--frames-in-flight auto): the next frame goes to the guest when its CPU work
// will end just as the GPU finishes the frame before it, like SteamVR's running start and Meta's adaptive queue-ahead.
//
// Why: a GPU-bound game (VRChat on an M2 at 20-35 fps) that wakes on the pacer's grid samples its poses, does its CPU
// work, then waits for the GPU behind the previous frame (DXMT bounds the queue at one frame): the pose ages by that
// wait. A fixed limit of one frame in flight removes the wait but serialises CPU and GPU (live: 124 -> 96 ms pose to
// headset, but 23 -> 16 fps). Released at "previous frame's predicted GPU end - CPU time", the CPU work overlaps the
// GPU tail exactly: the latency of the limit at the frame rate of no limit.
//
// Only a GPU-bound game is held. One that is not (CPU >= GPU + margin) gets a timing on every pacer tick, as without
// a limit: it takes the newest when it asks, so its pose is never older than a display period, whereas one timing per
// frame, released before the game is ready for it, would age until the game takes it.
//
// Encode-headroom backoff: when SessionEncoderSink supersedes composed frames faster than the encoder can drain them,
// extra EyeCompositor passes compete with the game on the M2 GPU. Sustained superseded frames pace releases up to the
// encoder's cadence (suppressing wasted GPU composes while keeping delivered FPS unchanged), and clean frames probe
// gradually back down to 0 when encode headroom returns.
//
// From the frames that come back, per frame (host clock): CPU = submit - release (the game woke on the release and
// submitted), GPU = copied - max(submit, previous copied) (DXMT commits the frame's work at the export flush, so the
// GPU runs it from the later of the submit and the end of the previous frame). Both are medians over the last frames,
// so a hitch moves them little. Neither is biased by the hold itself: a late release adds an idle GPU gap that the
// GPU measure leaves out, an early one makes the frame wait in the GPU queue, which neither measure includes. A frame
// the game picked up after its release (not held, not waiting) counts that delay as CPU time, which only makes a
// hold less likely. The caller (FramesInFlight) bounds every hold and does not hold while the game renders nothing.
#pragma once
#include "session/vr_session.h" // ns

#include <algorithm>
#include <array>
#include <cstdint>

namespace vrhost
{
class AdaptiveRelease
{
public:
	static constexpr size_t window = 9;                // frames per estimate (median and quartiles)
	static constexpr size_t min_samples = 3;           // fewer: no estimate, no hold
	static constexpr ns base_margin_ns = 2'000'000;    // released this much early, plus half the CPU and GPU jitter
	static constexpr ns min_throttle_ns = 4'000'000;   // floor when encode backoff engages
	static constexpr ns max_throttle_ns = 90'000'000;  // strictly below FramesInFlight::max_hold_ns (100 ms)
	static constexpr ns idle_reset_ns = 500'000'000;   // clear stale encode backoff after >= 500 ms gap
	static constexpr uint32_t base_probe_after = 8;    // clean frames before probing backoff downward
	static constexpr uint32_t max_probe_after = 64;    // max probe cooldown when probing hits encode ceiling
	static constexpr uint32_t probe_confirm_frames = 3; // clean frames after a probe before continuing recovery
	static constexpr double sup_decay = 0.85;          // leaky-bucket decay per non-superseded frame
	static constexpr double sup_trigger = 1.45;        // sustained superseded threshold (ignores isolated 1)

	// The clock sent frame `id` to the guest at `t`.
	void released(uint64_t id, ns t)
	{
		rel[id % rel.size()] = {id, t};
		if (not has_rel or id >= last_rel_id)
		{
			last_rel_id = id;
			last_rel_t = t;
			has_rel = true;
		}
	}

	// Frame `id` came back: the game submitted it at `submit` and its image was copied (GPU done) at `copied`.
	void frame(uint64_t id, ns submit, ns copied, bool superseded_now = false)
	{
		if (id <= last_id or copied < submit)
			return;
		const Rel & r = rel[id % rel.size()];
		if (r.id == id and submit >= r.t)
			push(cpu, submit - r.t);
		ns g = last_copied ? std::max<ns>(0, copied - std::max(submit, last_copied)) : (copied - submit);
		push(gpu, g);
		last_id = id;
		last_copied = copied;
		arrived(copied, superseded_now);
	}

	// A frame arrived at the host at `t` (used when submit/copied timestamps are absent, or from frame()).
	void arrived(ns t, bool superseded_now = false)
	{
		if (has_frame_t and t > last_frame_t)
		{
			ns dt = t - last_frame_t;
			if (dt >= idle_reset_ns)
				reset_throttle();
			else
				push(in_period, dt);
		}
		last_frame_t = t;
		has_frame_t = true;
		if (not superseded_now)
			on_clean_frame();
	}

	// SessionEncoderSink replaced `count` composed frame(s) before encode started at host time `t`.
	void superseded(ns t, uint64_t count = 1)
	{
		if (count == 0)
			return;
		// Never reset an active throttle > 0 based on time since last supersede: suppressing supersedes
		// for >= idle_reset_ns means pacing is working. Idle detection belongs on frame arrival gaps.
		if (throttle == 0 and has_sup_t and t > last_sup_t and t - last_sup_t >= idle_reset_ns)
			sup_pressure = 0.0;
		last_sup_t = t;
		has_sup_t = true;

		sup_pressure += double(std::min<uint64_t>(count, 8));
		clean_streak = 0;

		if (throttle == 0)
		{
			if (sup_pressure < sup_trigger)
				return;
			ns in_p = in_period.n >= min_samples ? in_period.median() : 0;
			ns base = 16'000'000;
			if (enc_dur.n > 0)
				base = std::max(enc_dur.n >= min_samples ? enc_dur.median() : 0, last_enc_dur);
			else if (enc_period.n >= min_samples)
				base = std::max(enc_period.median(), last_enc_period);
			else if (in_p > 0)
				base = in_p;
			else if (cpu.n >= min_samples and gpu.n >= min_samples)
				base = cpu.median() + gpu.median();
			ns step = std::max<ns>(base_margin_ns, base / 6);
			throttle = std::clamp(base + step, min_throttle_ns, max_throttle_ns);
			last_backoff_t = t;
			has_backoff_t = true;
			probing = false;
			probe_clean = 0;
			sup_pressure = 0.5;
			return;
		}

		if (probing)
		{
			// Probing downward hit the encode limit: step back above it and widen probe cooldown.
			ns enc_target = enc_dur.n >= min_samples ? (enc_dur.median() + 1'000'000) : 0;
			ns bump = std::max<ns>(1'500'000, throttle / 5);
			throttle = std::min(max_throttle_ns, std::max(throttle + bump, enc_target));
			probe_after = std::min<uint32_t>(probe_after * 2, max_probe_after);
			probing = false;
			probe_clean = 0;
			last_backoff_t = t;
			has_backoff_t = true;
			sup_pressure = 0.5;
			return;
		}

		bool cooled = not has_backoff_t or (t > last_backoff_t and t - last_backoff_t >= std::max<ns>(throttle, 10'000'000));
		if (cooled and sup_pressure >= 1.0)
		{
			ns inc = std::max<ns>(1'500'000, throttle / 6);
			ns target = throttle + inc;
			if (enc_dur.n > 0)
			{
				ns e = std::max(enc_dur.n >= min_samples ? enc_dur.median() : 0, last_enc_dur);
				target = std::max(target, e + base_margin_ns);
			}
			else if (enc_period.n >= min_samples)
			{
				ns e = std::max(enc_period.median(), last_enc_period);
				target = std::max(target, e + base_margin_ns);
			}
			throttle = std::min(max_throttle_ns, target);
			last_backoff_t = t;
			has_backoff_t = true;
			sup_pressure = 0.5;
		}
	}

	// Optional: SessionEncoderSink finished submitting an encoded frame at host time `t`.
	void encoded(ns t, ns duration_ns = 0)
	{
		if (has_encoded_t and t > last_encoded_t)
		{
			ns dt = t - last_encoded_t;
			if (dt < idle_reset_ns)
			{
				last_enc_period = dt;
				push(enc_period, dt);
			}
		}
		last_encoded_t = t;
		has_encoded_t = true;
		if (duration_ns > 0 and duration_ns < idle_reset_ns)
		{
			last_enc_dur = duration_ns;
			push(enc_dur, duration_ns);
		}
		if (not has_frame_t)
			on_clean_frame();
	}

	void reset()
	{
		rel.fill({});
		cpu = {};
		gpu = {};
		in_period = {};
		enc_period = {};
		enc_dur = {};
		last_id = last_rel_id = 0;
		last_copied = last_rel_t = last_frame_t = last_sup_t = last_encoded_t = 0;
		last_enc_period = last_enc_dur = 0;
		has_rel = has_frame_t = has_sup_t = has_encoded_t = false;
		reset_throttle();
	}

	void reset_throttle()
	{
		throttle = 0;
		sup_pressure = 0.0;
		clean_streak = 0;
		probe_clean = 0;
		probe_after = base_probe_after;
		probing = false;
		has_backoff_t = false;
	}

	// When to release the frame after `issued` (the last frame sent); at or before now = at once.
	ns release_time(uint64_t issued) const
	{
		ns target = 0;
		if (gpu_bound() and last_id < issued)
		{
			ns c = cpu.median(), g = gpu.median();
			// predicted GPU end of each frame sent after the last one that came back, in order (bounded to ring size)
			ns done = last_copied;
			uint64_t tail = issued >= rel.size() ? issued - rel.size() + 1 : 1;
			uint64_t start = std::max(last_id + 1, tail);
			for (uint64_t id = start; ; id++)
			{
				const Rel & r = rel[id % rel.size()];
				if (r.id == id)
					done = std::max(r.t + c, done) + g;
				if (id == issued)
					break;
			}
			target = done - c - margin();
		}
		if (throttle > 0 and issued > 0)
		{
			const Rel & r = rel[issued % rel.size()];
			if (r.id == issued)
				target = std::max(target, r.t + throttle);
			else if (has_rel)
				target = std::max(target, last_rel_t + throttle);
		}
		return target;
	}

	bool gpu_bound() const
	{
		return cpu.n >= min_samples and gpu.n >= min_samples and last_copied and gpu.median() > cpu.median() + margin();
	}
	ns cpu_ns() const { return cpu.n >= min_samples ? cpu.median() : 0; }
	ns gpu_ns() const { return gpu.n >= min_samples ? gpu.median() : 0; }
	ns margin() const { return base_margin_ns + (cpu.spread() + gpu.spread()) / 2; }
	ns throttle_ns() const { return throttle; }
	bool throttled() const { return throttle > 0; }
	uint32_t probe_interval() const { return probe_after; }
	ns encode_ns() const
	{
		if (enc_dur.n >= min_samples)
			return enc_dur.median();
		if (enc_period.n >= min_samples)
			return enc_period.median();
		return 0;
	}

private:
	struct Rel
	{
		uint64_t id = 0;
		ns t = 0;
	};
	struct Window
	{
		std::array<ns, window> v{};
		size_t n = 0, pos = 0;
		std::array<ns, window> sorted() const
		{
			std::array<ns, window> s = v;
			std::sort(s.begin(), s.begin() + n);
			return s;
		}
		ns median() const { return sorted()[n / 2]; }
		ns spread() const // interquartile range
		{
			if (n < min_samples)
				return 0;
			auto s = sorted();
			return s[(3 * n) / 4] - s[n / 4];
		}
	};
	static void push(Window & w, ns x)
	{
		w.v[w.pos] = x;
		w.pos = (w.pos + 1) % window;
		w.n = std::min(w.n + 1, window);
	}
	void on_clean_frame()
	{
		sup_pressure *= sup_decay;
		if (sup_pressure < 1e-4)
			sup_pressure = 0.0;
		if (throttle == 0)
			return;
		if (probing)
		{
			++probe_clean;
			if (probe_clean >= probe_confirm_frames)
			{
				probing = false;
				probe_clean = 0;
				probe_after = std::max<uint32_t>(probe_confirm_frames, probe_after / 2);
				clean_streak = probe_after;
			}
			else
			{
				return;
			}
		}
		else if (clean_streak < max_probe_after * 4)
		{
			++clean_streak;
		}
		if (clean_streak < probe_after)
			return;

		ns enc_target = enc_dur.n >= min_samples ? (enc_dur.median() + 1'000'000) : 0;
		ns next = throttle;
		if (enc_target > 0 and throttle > enc_target + 1'000'000)
		{
			ns step = std::max<ns>(1'500'000, (throttle - enc_target) / 2);
			next = std::max(enc_target, throttle - step);
			clean_streak = probe_after;
			probing = false;
			probe_clean = 0;
		}
		else if (enc_target > 0 and throttle >= enc_target - 500'000 and clean_streak < base_probe_after * 2)
		{
			// Live encode duration still matches current throttle: wait longer before probing below enc_dur.
			return;
		}
		else
		{
			ns step = enc_target > 0 ? ns(1'000'000) : std::max<ns>(1'500'000, throttle / 6);
			next = throttle > step ? throttle - step : 0;
			if (next < min_throttle_ns)
				next = 0;
			clean_streak = 0;
			probing = next > 0;
			probe_clean = 0;
		}
		throttle = next;
		if (throttle == 0)
		{
			probe_after = base_probe_after;
			probing = false;
			probe_clean = 0;
			clean_streak = 0;
			sup_pressure = 0.0;
		}
	}

	std::array<Rel, 16> rel{};
	Window cpu, gpu, in_period, enc_period, enc_dur;
	uint64_t last_id = 0, last_rel_id = 0;
	ns last_copied = 0, last_rel_t = 0, last_frame_t = 0, last_sup_t = 0, last_backoff_t = 0, last_encoded_t = 0;
	ns last_enc_period = 0, last_enc_dur = 0;
	ns throttle = 0;
	double sup_pressure = 0.0;
	uint32_t clean_streak = 0, probe_clean = 0;
	uint32_t probe_after = base_probe_after;
	bool probing = false;
	bool has_rel = false, has_frame_t = false, has_sup_t = false, has_backoff_t = false, has_encoded_t = false;
};
} // namespace vrhost
