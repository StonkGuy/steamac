// SPDX-License-Identifier: GPL-3.0-or-later
// In-tree microbenchmark for vrhost::annexb::split and vrhost::pcm / AudioBridge: runs 5 interleaved before/after
// rounds on 100 KB HEVC Annex-B streams and audio PCM buffers, verifying output equivalence and reporting p50/p99.
#include "audio/audio_bridge.h"
#include "wivrn/annexb.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <random>
#include <span>
#include <string>
#include <string_view>
#include <vector>

using namespace vrhost;

namespace
{
using Clock = std::chrono::steady_clock;

template <typename T>
inline void do_not_optimize(T const & val)
{
	asm volatile("" : : "r,m"(val) : "memory");
}

// Reference baseline implementations copied verbatim from pre-optimization code.
[[gnu::noinline]] std::vector<std::span<const uint8_t>> split_reference(std::span<const uint8_t> s)
{
	std::vector<std::span<const uint8_t>> nals;
	size_t i = 0, begin = std::string_view::npos;
	auto start_code_at = [&](size_t p) -> size_t {
		if (p + 3 <= s.size() and s[p] == 0 and s[p + 1] == 0 and s[p + 2] == 1)
			return 3;
		if (p + 4 <= s.size() and s[p] == 0 and s[p + 1] == 0 and s[p + 2] == 0 and s[p + 3] == 1)
			return 4;
		return 0;
	};
	while (i < s.size())
	{
		if (size_t n = start_code_at(i))
		{
			if (begin != std::string_view::npos)
				nals.push_back(s.subspan(begin, i - begin));
			i += n;
			begin = i;
		}
		else
			++i;
	}
	if (begin != std::string_view::npos and begin < s.size())
		nals.push_back(s.subspan(begin));
	return nals;
}

[[gnu::noinline]] void remix_reference(const int16_t * in, uint32_t in_ch, int16_t * out, uint32_t out_ch, size_t frames)
{
	if (in_ch == out_ch)
	{
		memmove(out, in, frames * in_ch * sizeof(int16_t));
		return;
	}
	for (size_t f = 0; f < frames; ++f)
	{
		const int16_t * i = in + f * in_ch;
		int16_t * o = out + f * out_ch;
		if (in_ch == 1)
			std::fill(o, o + out_ch, i[0]);
		else if (out_ch == 1)
			o[0] = int16_t((int32_t(i[0]) + int32_t(i[1])) / 2);
		else
			for (uint32_t c = 0; c < out_ch; ++c)
				o[c] = c < in_ch ? i[c] : 0;
	}
}

class ResamplerReference
{
public:
	void configure(uint32_t in, uint32_t out, uint32_t ch)
	{
		if (in == in_rate and out == out_rate and ch == channels)
			return;
		in_rate = in ? in : 48000;
		out_rate = out ? out : 48000;
		channels = ch;
		reset();
	}
	void reset()
	{
		pos = 0;
		prev.assign(channels, 0);
	}
	[[gnu::noinline]] void process(std::span<const int16_t> in, std::vector<int16_t> & out)
	{
		const size_t n = in.size() / channels;
		if (n == 0)
			return;
		if (in_rate == out_rate)
		{
			out.insert(out.end(), in.begin(), in.begin() + n * channels);
			return;
		}
		auto x = [&](ptrdiff_t i, uint32_t c) -> double { return i < 0 ? prev[c] : in[i * channels + c]; };
		const double step = double(in_rate) / out_rate;
		while (pos <= double(n - 1))
		{
			ptrdiff_t i = ptrdiff_t(std::floor(pos));
			double f = pos - double(i);
			for (uint32_t c = 0; c < channels; ++c)
			{
				double a = x(i, c), b = f > 0 ? x(i + 1, c) : a;
				out.push_back(int16_t(std::lround(std::clamp(std::fma(b - a, f, a), -32768.0, 32767.0))));
			}
			pos += step;
		}
		pos -= double(n);
		std::copy(in.begin() + (n - 1) * channels, in.begin() + n * channels, prev.begin());
	}

private:
	uint32_t in_rate = 48000, out_rate = 48000, channels = 2;
	double pos = 0;
	std::vector<int16_t> prev = std::vector<int16_t>(2);
};

// Simulates the pre-optimization AudioBridge speaker pump path (fmt_mutex + resize/memmove/insert) on a vra_region.
struct BaselineSpeakerPump
{
	vra_region * r;
	std::mutex fmt_mutex;
	AudioFormat fmt;
	ResamplerReference resampler;
	std::vector<int16_t> in, mixed, out;

	void pump(uint64_t & sink_samples)
	{
		AudioFormat f;
		{
			std::lock_guard lock(fmt_mutex);
			f = fmt;
		}
		size_t avail = pcm::ring_available(r->play);
		uint32_t rate = std::atomic_ref<uint32_t>(r->play.rate).load(std::memory_order_acquire);
		if (avail == 0 or rate == 0)
			return;
		in.resize(avail * VRA_PLAY_CHANNELS);
		size_t n = pcm::ring_read(r->play, r->play_data, in.data(), avail);
		mixed.resize(n * f.channels);
		remix_reference(in.data(), VRA_PLAY_CHANNELS, mixed.data(), f.channels, n);
		out.clear();
		resampler.configure(rate, f.rate, f.channels);
		resampler.process(mixed, out);
		const size_t quantum = size_t(f.rate) * AudioBridge::quantum_ms / 1000 * f.channels;
		for (size_t off = 0; off < out.size(); off += quantum)
		{
			size_t len = std::min(quantum, out.size() - off);
			sink_samples += len;
			do_not_optimize(out.data() + off);
		}
	}
};

struct Stats
{
	double p50_us;
	double p99_us;
};

Stats summarize_ns(std::vector<double> samples_ns, double divisor = 1.0)
{
	std::sort(samples_ns.begin(), samples_ns.end());
	auto pct = [&](double q) {
		size_t idx = size_t(std::ceil(q * double(samples_ns.size()))) - 1;
		idx = std::min(idx, samples_ns.size() - 1);
		return samples_ns[idx] / (1000.0 * divisor);
	};
	return {pct(0.50), pct(0.99)};
}

template <typename BeforeFn, typename AfterFn>
void run_interleaved(const char * name, int rounds, int iters, int batch, BeforeFn && before_fn, AfterFn && after_fn)
{
	// Warm up both paths.
	for (int i = 0; i < 3; ++i)
	{
		before_fn();
		after_fn();
	}

	std::vector<double> before_ns, after_ns;
	before_ns.reserve(size_t(rounds) * size_t(iters));
	after_ns.reserve(size_t(rounds) * size_t(iters));

	for (int r = 0; r < rounds; ++r)
	{
		for (int i = 0; i < iters; ++i)
		{
			const bool before_first = ((r + i) & 1) == 0;
			if (before_first)
			{
				auto t0 = Clock::now();
				for (int b = 0; b < batch; ++b)
					before_fn();
				auto t1 = Clock::now();
				before_ns.push_back(std::chrono::duration<double, std::nano>(t1 - t0).count());

				auto t2 = Clock::now();
				for (int b = 0; b < batch; ++b)
					after_fn();
				auto t3 = Clock::now();
				after_ns.push_back(std::chrono::duration<double, std::nano>(t3 - t2).count());
			}
			else
			{
				auto t0 = Clock::now();
				for (int b = 0; b < batch; ++b)
					after_fn();
				auto t1 = Clock::now();
				after_ns.push_back(std::chrono::duration<double, std::nano>(t1 - t0).count());

				auto t2 = Clock::now();
				for (int b = 0; b < batch; ++b)
					before_fn();
				auto t3 = Clock::now();
				before_ns.push_back(std::chrono::duration<double, std::nano>(t3 - t2).count());
			}
		}
	}

	Stats sb = summarize_ns(std::move(before_ns), double(batch));
	Stats sa = summarize_ns(std::move(after_ns), double(batch));
	double speedup_p50 = sa.p50_us > 0 ? sb.p50_us / sa.p50_us : 0.0;
	double speedup_p99 = sa.p99_us > 0 ? sb.p99_us / sa.p99_us : 0.0;
	std::printf("%-30s before: p50=%7.3f us  p99=%7.3f us | after: p50=%7.3f us  p99=%7.3f us | speedup: p50=%.2fx  p99=%.2fx\n",
	            name, sb.p50_us, sb.p99_us, sa.p50_us, sa.p99_us, speedup_p50, speedup_p99);
}

std::vector<uint8_t> make_hevc_100kb_stream()
{
	constexpr size_t total = 100 * 1024;
	std::vector<uint8_t> buf(total);
	std::mt19937 rng(0x48455643u);
	for (auto & b: buf)
		b = uint8_t(rng() & 0xff);

	auto write_sc4 = [&](size_t pos, uint8_t hdr) {
		buf[pos] = 0;
		buf[pos + 1] = 0;
		buf[pos + 2] = 0;
		buf[pos + 3] = 1;
		buf[pos + 4] = hdr;
		buf[pos + 5] = 0x01;
	};
	auto write_sc3 = [&](size_t pos, uint8_t hdr) {
		buf[pos] = 0;
		buf[pos + 1] = 0;
		buf[pos + 2] = 1;
		buf[pos + 3] = hdr;
		buf[pos + 4] = 0x01;
	};

	// Realistic IDR access unit: VPS, SPS, PPS, SEI, and 8 slice NALs across 100 KB.
	write_sc4(0, 0x40);  // VPS
	write_sc4(28, 0x42); // SPS
	write_sc4(76, 0x44); // PPS
	write_sc3(94, 0x4e); // PREFIX_SEI
	for (int s = 0; s < 8; ++s)
	{
		size_t off = 132 + size_t(s) * 12600;
		if (s & 1)
			write_sc3(off, 0x26);
		else
			write_sc4(off, 0x26);
	}
	return buf;
}

struct SinkSession final : VrSession
{
	uint64_t samples = 0;
	void start(SessionListener *) override {}
	void stop() override {}
	bool connected() const override { return true; }
	std::optional<HeadsetInfo> headset() const override { return {}; }
	FrameTiming next_frame_timing() override { return {}; }
	bool views_at(ns, std::array<Pose, 2> &, std::array<Fov, 2> &) override { return false; }
	std::optional<TrackedPose> pose_at(Device, ns) override { return {}; }
	void submit(const Frame &) override {}
	void haptics(Device, float, float, float) override {}
	void request_idr() override {}
	void send_audio(std::span<const int16_t> pcm) override
	{
		samples += pcm.size();
		do_not_optimize(pcm.data());
	}
	void set_microphone(bool) override {}
};
} // namespace

int main(int argc, char ** argv)
{
	int rounds = 5;
	int iters = 200;
	for (int i = 1; i < argc; ++i)
	{
		if (std::string_view(argv[i]) == "--rounds" and i + 1 < argc)
			rounds = std::max(1, std::atoi(argv[++i]));
		else if (std::string_view(argv[i]) == "--iters" and i + 1 < argc)
			iters = std::max(1, std::atoi(argv[++i]));
	}

	std::printf("bench_annexb_audio: %d interleaved rounds x %d iters\n", rounds, iters);

	// 1. 100 KB HEVC Annex-B split
	const auto stream = make_hevc_100kb_stream();
	{
		auto ref = split_reference(stream);
		auto got = annexb::split(stream);
		if (ref.size() != got.size())
		{
			std::fprintf(stderr, "annexb mismatch: ref=%zu got=%zu\n", ref.size(), got.size());
			return 1;
		}
		for (size_t i = 0; i < ref.size(); ++i)
		{
			if (ref[i].data() != got[i].data() or ref[i].size() != got[i].size())
			{
				std::fprintf(stderr, "annexb span %zu mismatch\n", i);
				return 1;
			}
		}
	}
	run_interleaved(
	        "annexb_split_100kb", rounds, iters, 1,
	        [&] {
		        auto nals = split_reference(stream);
		        do_not_optimize(nals.data());
		        do_not_optimize(nals.size());
	        },
	        [&] {
		        auto nals = annexb::split(stream);
		        do_not_optimize(nals.data());
		        do_not_optimize(nals.size());
	        });

	// 2. PCM remix (4800 frames = 100 ms stereo -> mono)
	std::mt19937 rng(0x50434d31u);
	constexpr size_t pcm_frames = 4800;
	std::vector<int16_t> stereo_in(pcm_frames * 2), mono_ref(pcm_frames), mono_got(pcm_frames);
	for (auto & s: stereo_in)
		s = int16_t(rng());
	remix_reference(stereo_in.data(), 2, mono_ref.data(), 1, pcm_frames);
	pcm::remix(stereo_in.data(), 2, mono_got.data(), 1, pcm_frames);
	if (mono_ref != mono_got)
	{
		std::fprintf(stderr, "remix mismatch\n");
		return 1;
	}
	run_interleaved(
	        "pcm_remix_2to1_4800f", rounds, iters, 16,
	        [&] {
		        remix_reference(stereo_in.data(), 2, mono_ref.data(), 1, pcm_frames);
		        do_not_optimize(mono_ref[0]);
	        },
	        [&] {
		        pcm::remix(stereo_in.data(), 2, mono_got.data(), 1, pcm_frames);
		        do_not_optimize(mono_got[0]);
	        });

	// 3. PCM resampler (4800 frames = 100 ms stereo 48 kHz -> 44.1 kHz)
	ResamplerReference rs_ref;
	pcm::Resampler rs_got;
	rs_ref.configure(48000, 44100, 2);
	rs_got.configure(48000, 44100, 2);
	std::vector<int16_t> rs_out_ref, rs_out_got;
	rs_ref.process(stereo_in, rs_out_ref);
	rs_got.process(stereo_in, rs_out_got);
	if (rs_out_ref != rs_out_got)
	{
		std::fprintf(stderr, "resampler mismatch\n");
		return 1;
	}
	run_interleaved(
	        "pcm_resample_48k_44k1_4800f", rounds, iters, 4,
	        [&] {
		        rs_out_ref.clear();
		        rs_ref.process(stereo_in, rs_out_ref);
		        do_not_optimize(rs_out_ref.data());
	        },
	        [&] {
		        rs_out_got.clear();
		        rs_got.process(stereo_in, rs_out_got);
		        do_not_optimize(rs_out_got.data());
	        });

	// 4. AudioBridge pump_speaker 5 ms quantum (48 kHz stereo passthrough: ring -> session)
	auto r_base = std::make_unique<vra_region>();
	auto r_opt = std::make_unique<vra_region>();
	vra_region_init(r_base.get());
	vra_region_init(r_opt.get());
	r_base->play.rate = 48000;
	r_opt->play.rate = 48000;

	BaselineSpeakerPump base_pump{r_base.get(), {}, AudioFormat{2, 48000}, {}, {}, {}, {}};
	uint64_t base_sink = 0;

	SinkSession opt_session;
	AudioBridge opt_bridge(r_opt.get(), opt_session, nullptr, false);
	HeadsetInfo h;
	h.speaker = AudioFormat{2, 48000};
	h.microphone = AudioFormat{2, 48000};
	opt_bridge.on_connected(h);

	run_interleaved(
	        "bridge_speaker_48k_st_240f", rounds, iters, 32,
	        [&] {
		        pcm::ring_write(r_base->play, r_base->play_data, stereo_in.data(), 240);
		        base_pump.pump(base_sink);
		        do_not_optimize(base_sink);
	        },
	        [&] {
		        pcm::ring_write(r_opt->play, r_opt->play_data, stereo_in.data(), 240);
		        opt_bridge.pump_speaker();
		        do_not_optimize(opt_session.samples);
	        });

	// 5. AudioBridge pump_speaker 5 ms resampled + remixed (44.1 kHz stereo -> 48 kHz mono)
	r_base->play.rate = 44100;
	r_opt->play.rate = 44100;
	base_pump.fmt = AudioFormat{1, 48000};
	h.speaker = AudioFormat{1, 48000};
	opt_bridge.on_connected(h);

	run_interleaved(
	        "bridge_speaker_44k1_mono_240f", rounds, iters, 16,
	        [&] {
		        pcm::ring_write(r_base->play, r_base->play_data, stereo_in.data(), 240);
		        base_pump.pump(base_sink);
		        do_not_optimize(base_sink);
	        },
	        [&] {
		        pcm::ring_write(r_opt->play, r_opt->play_data, stereo_in.data(), 240);
		        opt_bridge.pump_speaker();
		        do_not_optimize(opt_session.samples);
	        });

	// 6. AudioBridge on_microphone (5 ms mono & stereo packets -> mic ring)
	std::mutex base_mic_fmt_mutex;
	AudioFormat base_mic_fmt{1, 48000};
	auto baseline_on_mic = [&](vra_region * reg, std::span<const int16_t> pcm) {
		AudioFormat fmt;
		{
			std::lock_guard lock(base_mic_fmt_mutex);
			fmt = base_mic_fmt;
		}
		size_t frames = pcm.size() / fmt.channels;
		std::atomic_ref<uint32_t>(reg->mic.rate).store(fmt.rate, std::memory_order_release);
		thread_local std::vector<int16_t> mono;
		mono.resize(frames);
		remix_reference(pcm.data(), fmt.channels, mono.data(), VRA_MIC_CHANNELS, frames);
		size_t n = pcm::ring_write(reg->mic, reg->mic_data, mono.data(), frames);
		do_not_optimize(n);
	};

	std::span<const int16_t> mic_mono_span(mono_ref.data(), 240);
	std::span<const int16_t> mic_stereo_span(stereo_in.data(), 480);

	h.microphone = AudioFormat{1, 48000};
	opt_bridge.on_connected(h);
	run_interleaved(
	        "bridge_mic_mono_240f", rounds, iters, 32,
	        [&] {
		        baseline_on_mic(r_base.get(), mic_mono_span);
		        pcm::ring_skip(r_base->mic, 240);
	        },
	        [&] {
		        opt_bridge.on_microphone(mic_mono_span, 0);
		        pcm::ring_skip(r_opt->mic, 240);
	        });

	base_mic_fmt = AudioFormat{2, 48000};
	h.microphone = AudioFormat{2, 48000};
	opt_bridge.on_connected(h);
	run_interleaved(
	        "bridge_mic_stereo_240f", rounds, iters, 32,
	        [&] {
		        baseline_on_mic(r_base.get(), mic_stereo_span);
		        pcm::ring_skip(r_base->mic, 240);
	        },
	        [&] {
		        opt_bridge.on_microphone(mic_stereo_span, 0);
		        pcm::ring_skip(r_opt->mic, 240);
	        });

	return 0;
}
