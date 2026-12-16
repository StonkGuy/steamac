// SPDX-License-Identifier: GPL-3.0-or-later
// VR audio bridge units: the vra_ring SPSC helpers (wrap, overrun, concurrent producer/consumer), channel remix,
// the streaming resampler (block-split invariance, tone frequency, passthrough), and AudioBridge against a recording
// VrSession: 5 ms packets in the headset's format, stale backlog skipped, nothing sent while disconnected, the
// microphone converted into the mic ring and switched by the ring's `active` flag.
#include "audio/audio_bridge.h"
#include "check.h"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <memory>
#include <new>
#include <random>
#include <thread>
#include <sys/mman.h>
#include <unistd.h>

namespace
{
thread_local bool g_count_allocs = false;
thread_local size_t g_alloc_count = 0;
} // namespace

void * operator new(std::size_t n)
{
	if (g_count_allocs)
		++g_alloc_count;
	void * p = std::malloc(n ? n : 1);
	if (not p)
		throw std::bad_alloc();
	return p;
}
void * operator new(std::size_t n, const std::nothrow_t &) noexcept
{
	if (g_count_allocs)
		++g_alloc_count;
	return std::malloc(n ? n : 1);
}
void * operator new(std::size_t n, std::align_val_t al)
{
	if (g_count_allocs)
		++g_alloc_count;
	void * p = nullptr;
	if (posix_memalign(&p, std::max(size_t(al), sizeof(void *)), n ? n : 1) != 0)
		throw std::bad_alloc();
	return p;
}
void * operator new(std::size_t n, std::align_val_t al, const std::nothrow_t &) noexcept
{
	if (g_count_allocs)
		++g_alloc_count;
	void * p = nullptr;
	return posix_memalign(&p, std::max(size_t(al), sizeof(void *)), n ? n : 1) == 0 ? p : nullptr;
}
void operator delete(void * p) noexcept { std::free(p); }
void operator delete(void * p, std::size_t) noexcept { std::free(p); }
void operator delete(void * p, const std::nothrow_t &) noexcept { std::free(p); }
void operator delete(void * p, std::align_val_t) noexcept { std::free(p); }
void operator delete(void * p, std::size_t, std::align_val_t) noexcept { std::free(p); }
void operator delete(void * p, std::align_val_t, const std::nothrow_t &) noexcept { std::free(p); }
void * operator new[](std::size_t n) { return ::operator new(n); }
void * operator new[](std::size_t n, const std::nothrow_t & nt) noexcept { return ::operator new(n, nt); }
void * operator new[](std::size_t n, std::align_val_t al) { return ::operator new(n, al); }
void * operator new[](std::size_t n, std::align_val_t al, const std::nothrow_t & nt) noexcept
{
	return ::operator new(n, al, nt);
}
void operator delete[](void * p) noexcept { std::free(p); }
void operator delete[](void * p, std::size_t) noexcept { std::free(p); }
void operator delete[](void * p, const std::nothrow_t &) noexcept { std::free(p); }
void operator delete[](void * p, std::align_val_t) noexcept { std::free(p); }
void operator delete[](void * p, std::size_t, std::align_val_t) noexcept { std::free(p); }
void operator delete[](void * p, std::align_val_t, const std::nothrow_t &) noexcept { std::free(p); }

using namespace vrhost;

static std::unique_ptr<vra_region> new_region()
{
	auto r = std::make_unique<vra_region>();
	vra_region_init(r.get());
	return r;
}

static std::vector<int16_t> tone(double hz, uint32_t rate, uint32_t ch, size_t frames, size_t start = 0)
{
	std::vector<int16_t> v(frames * ch);
	for (size_t f = 0; f < frames; ++f)
		for (uint32_t c = 0; c < ch; ++c)
			v[f * ch + c] = int16_t(std::lround(10000 * std::sin(2 * M_PI * hz * double(f + start) / rate)));
	return v;
}

// zero crossings (rising) per second
static double frequency(const std::vector<int16_t> & v, uint32_t ch, uint32_t rate)
{
	int rising = 0;
	size_t frames = v.size() / ch, first = 0, last = 0;
	for (size_t f = 1; f < frames; ++f)
		if (v[(f - 1) * ch] < 0 and v[f * ch] >= 0)
		{
			if (not rising)
				first = f;
			last = f;
			rising++;
		}
	return rising > 1 ? double(rising - 1) * rate / double(last - first) : 0;
}

struct RecordingListener final : SessionListener
{
	int connected = 0, disconnected = 0, tracking = 0, inputs = 0, refreshes = 0, microphone_packets = 0;
	void on_connected(const HeadsetInfo &) override { connected++; }
	void on_disconnected() override { disconnected++; }
	void on_tracking(std::span<const TrackedPose>) override { tracking++; }
	void on_input(std::span<const InputValue>) override { inputs++; }
	void on_refresh_rate(float) override { refreshes++; }
	void on_microphone(std::span<const int16_t>, ns) override { microphone_packets++; }
};

struct RecordingSession : VrSession
{
	bool is_connected = true;
	std::vector<std::vector<int16_t>> packets;
	std::vector<bool> mic;
	void start(SessionListener *) override {}
	void stop() override {}
	bool connected() const override { return is_connected; }
	std::optional<HeadsetInfo> headset() const override { return {}; }
	FrameTiming next_frame_timing() override { return {}; }
	bool views_at(ns, std::array<Pose, 2> &, std::array<Fov, 2> &) override { return false; }
	std::optional<TrackedPose> pose_at(Device, ns) override { return {}; }
	void submit(const Frame &) override {}
	void haptics(Device, float, float, float) override {}
	void request_idr() override {}
	void send_audio(std::span<const int16_t> pcm) override { packets.emplace_back(pcm.begin(), pcm.end()); }
	void set_microphone(bool on) override { mic.push_back(on); }
};

static void test_map()
{
	char path[] = "/tmp/vrhost-audio-short-XXXXXX";
	int fd = mkstemp(path);
	CHECK(fd >= 0);
	if (fd >= 0)
	{
		unlink(path);
		CHECK(AudioBridge::map(fd) == nullptr);
		CHECK(ftruncate(fd, VRA_REGION_BYTES) == 0);
		auto initial = std::make_unique<vra_region>();
		vra_region_init(initial.get());
		CHECK(pwrite(fd, initial.get(), sizeof(*initial), 0) == ssize_t(sizeof(*initial)));
		auto * region = AudioBridge::map(fd);
		CHECK(region != nullptr);
		if (region)
		{
			vra_region_init(region);
			CHECK(vra_region_valid(region));
			munmap(region, VRA_REGION_BYTES);
		}
		close(fd);
	}
	CHECK(AudioBridge::map(-1) == nullptr);
}

static void test_ring()
{
	auto r = new_region();
	CHECK(vra_region_valid(r.get()));
	std::vector<int16_t> src(3000 * 2), dst(8192 * 2);
	for (size_t i = 0; i < src.size(); ++i)
		src[i] = int16_t(i);
	// wrap around the 8192-frame ring several times
	size_t total = 0;
	for (int round = 0; round < 10; ++round)
	{
		CHECK(pcm::ring_write(r->play, r->play_data, src.data(), 3000) == 3000);
		CHECK(pcm::ring_available(r->play) == 3000);
		CHECK(pcm::ring_read(r->play, r->play_data, dst.data(), 8192) == 3000);
		CHECK(std::equal(src.begin(), src.end(), dst.begin()));
		total += 3000;
	}
	CHECK(r->play.write == total and r->play.read == total);
	// overrun: only the free part is taken, the rest is counted
	CHECK(pcm::ring_write(r->play, r->play_data, dst.data(), 8192) == 8192);
	CHECK(pcm::ring_write(r->play, r->play_data, src.data(), 100) == 0);
	CHECK(r->play.overruns == 100);
	CHECK(pcm::ring_skip(r->play, 10000) == 8192);

	// concurrent producer/consumer: the sequence arrives intact
	std::atomic<bool> done{false};
	std::thread prod([&] {
		std::vector<int16_t> blk(2 * 333);
		int16_t v = 0;
		for (int i = 0; i < 3000; ++i)
		{
			for (size_t f = 0; f < 333; ++f)
				blk[2 * f] = blk[2 * f + 1] = v++;
			size_t off = 0;
			while (off < 333)
				off += pcm::ring_write(r->play, r->play_data, blk.data() + 2 * off, 333 - off);
		}
		done = true;
	});
	int16_t expect = 0;
	bool ok = true;
	size_t got = 0;
	while (not done or pcm::ring_available(r->play))
	{
		size_t n = pcm::ring_read(r->play, r->play_data, dst.data(), 512);
		for (size_t f = 0; f < n; ++f, ++expect)
			ok &= dst[2 * f] == expect and dst[2 * f + 1] == expect;
		got += n;
	}
	prod.join();
	CHECK(ok);
	CHECK(got == 3000 * 333);
}

static void test_remix()
{
	int16_t st[] = {100, 300, -200, -400};
	int16_t mono[2];
	pcm::remix(st, 2, mono, 1, 2);
	CHECK(mono[0] == 200 and mono[1] == -300);
	int16_t back[4];
	pcm::remix(mono, 1, back, 2, 2);
	CHECK(back[0] == 200 and back[1] == 200 and back[2] == -300 and back[3] == -300);
}

static void test_resampler()
{
	// passthrough
	pcm::Resampler pass;
	pass.configure(48000, 48000, 2);
	std::vector<int16_t> out;
	auto in = tone(440, 48000, 2, 480);
	pass.process(in, out);
	CHECK(out == in);

	// 48 kHz -> 44.1 kHz: frame count follows the ratio, the tone keeps its pitch, and splitting the input into
	// odd blocks gives the same output as one block.
	auto src = tone(1000, 48000, 2, 48000);
	pcm::Resampler one, split;
	one.configure(48000, 44100, 2);
	split.configure(48000, 44100, 2);
	std::vector<int16_t> a, b;
	one.process(src, a);
	for (size_t off = 0; off < 48000;)
	{
		size_t n = std::min<size_t>(48000 - off, 37 + off % 211);
		split.process(std::span<const int16_t>(src.data() + 2 * off, 2 * n), b);
		off += n;
	}
	CHECK(a == b);
	CHECK(std::abs(int(a.size() / 2) - 44100) <= 1);
	double f = frequency(a, 2, 44100);
	printf("resampler 48k->44.1k: %zu frames, tone %.1f Hz\n", a.size() / 2, f);
	CHECK(std::abs(f - 1000) < 2);
	// upsampling 44.1 -> 48
	pcm::Resampler up;
	up.configure(44100, 48000, 1);
	std::vector<int16_t> c;
	up.process(tone(500, 44100, 1, 44100), c);
	CHECK(std::abs(int(c.size()) - 48000) <= 1);
	CHECK(std::abs(frequency(c, 1, 48000) - 500) < 2);
}

static void test_bridge_speaker()
{
	auto r = new_region();
	RecordingSession s;
	AudioBridge bridge(r.get(), s, nullptr, false);
	HeadsetInfo h;
	h.speaker = AudioFormat{1, 48000};
	h.microphone = AudioFormat{1, 48000};
	bridge.on_connected(h);
	r->play.rate = 48000;

	// 12 ms of stereo -> 3 packets (5, 5, 2 ms) in mono
	auto src = tone(440, 48000, 2, 576);
	pcm::ring_write(r->play, r->play_data, src.data(), 576);
	bridge.pump_speaker();
	CHECK(s.packets.size() == 3);
	CHECK(s.packets.size() == 3 and s.packets[0].size() == 240 and s.packets[1].size() == 240 and s.packets[2].size() == 96);
	CHECK(s.packets.size() >= 1 and s.packets[0][10] == src[20]);
	CHECK(pcm::ring_available(r->play) == 0);

	// a stale backlog (300 ms) is cut to the last 20 ms
	s.packets.clear();
	auto big = tone(440, 48000, 2, 14400);
	pcm::ring_write(r->play, r->play_data, big.data(), 8000);
	bridge.pump_speaker();
	size_t frames = 0;
	for (auto & p: s.packets)
		frames += p.size();
	CHECK(frames == 960);
	CHECK(bridge.stats().speaker_discarded == 8000 - 960);

	// disconnected: drained and dropped, nothing sent
	s.packets.clear();
	s.is_connected = false;
	pcm::ring_write(r->play, r->play_data, big.data(), 480);
	bridge.pump_speaker();
	CHECK(s.packets.empty());
	CHECK(pcm::ring_available(r->play) == 0);

	// a 44.1 kHz guest stream to a 48 kHz stereo headset
	s.is_connected = true;
	h.speaker = AudioFormat{2, 48000};
	bridge.on_connected(h);
	r->play.rate = 44100;
	auto g = tone(1000, 44100, 2, 4410);
	std::vector<int16_t> all;
	for (size_t off = 0; off < 4410; off += 441)
	{
		pcm::ring_write(r->play, r->play_data, g.data() + 2 * off, 441);
		s.packets.clear();
		bridge.pump_speaker();
		for (auto & p: s.packets)
		{
			CHECK(p.size() <= 480);
			all.insert(all.end(), p.begin(), p.end());
		}
	}
	CHECK(std::abs(int(all.size() / 2) - 4800) <= 2);
	CHECK(std::abs(frequency(all, 2, 48000) - 1000) < 5);
}

static void test_bridge_microphone()
{
	auto r = new_region();
	RecordingSession s;
	AudioBridge bridge(r.get(), s, nullptr, false);
	HeadsetInfo h;
	h.microphone = AudioFormat{2, 44100}; // a headset reporting stereo: averaged to the mono ring
	bridge.on_connected(h);

	bridge.poll_microphone_state();
	CHECK(s.mic == std::vector<bool>{false});
	r->mic.active = 1; // libkrun: the guest started recording
	bridge.poll_microphone_state();
	bridge.poll_microphone_state();
	CHECK((s.mic == std::vector<bool>{false, true}));

	int16_t pcm[] = {1000, 3000, -1000, -3000};
	bridge.on_microphone(pcm, 0);
	CHECK(r->mic.rate == 44100);
	CHECK(pcm::ring_available(r->mic) == 2);
	int16_t got[2];
	pcm::ring_read(r->mic, r->mic_data, got, 2);
	CHECK(got[0] == 2000 and got[1] == -2000);

	// a full mic ring drops (libkrun not reading) and counts
	std::vector<int16_t> lots(2 * 9000, 7);
	bridge.on_microphone(lots, 0);
	CHECK(bridge.stats().mic_dropped == 9000 - VRA_MIC_FRAMES);
	CHECK(r->mic.overruns == 9000 - VRA_MIC_FRAMES);

	// reconnect: state announced again
	pcm::ring_skip(r->mic, VRA_MIC_FRAMES);
	h.microphone = AudioFormat{1, 48000};
	bridge.on_connected(h);
	bridge.poll_microphone_state();
	CHECK((s.mic == std::vector<bool>{false, true, true}));

	// 1 -> 1 mono mic direct-write path
	int16_t mono_pcm[] = {1234, -5678, 32767, -32768};
	bridge.on_microphone(mono_pcm, 0);
	CHECK(r->mic.rate == 48000);
	CHECK(pcm::ring_available(r->mic) == 4);
	int16_t got_mono[4];
	pcm::ring_read(r->mic, r->mic_data, got_mono, 4);
	CHECK(std::equal(std::begin(mono_pcm), std::end(mono_pcm), std::begin(got_mono)));
}

// vra_region.headset follows the connected headset and beat moves on every tick; gone at once on disconnect and
// when the bridge goes away (libkrun then routes the guest's audio to the Mac again).
static void test_bridge_headset_state()
{
	auto r = new_region();
	RecordingSession s;
	RecordingListener next;
	s.is_connected = false;
	{
		AudioBridge bridge(r.get(), s, &next, false);
		bridge.publish_headset();
		CHECK(r->headset == 0 and r->beat == 1);
		HeadsetInfo h;
		h.speaker = AudioFormat{2, 48000};
		s.is_connected = true;
		bridge.on_connected(h);
		bridge.publish_headset();
		TrackedPose pose{};
		InputValue input{};
		bridge.on_tracking(std::span<const TrackedPose>(&pose, 1));
		bridge.on_input(std::span<const InputValue>(&input, 1));
		bridge.on_refresh_rate(90.0f);
		int16_t mic_pcm[] = {1, 2};
		bridge.on_microphone(mic_pcm, 123);
		CHECK(next.connected == 1 and next.tracking == 1 and next.inputs == 1 and next.refreshes == 1);
		CHECK(next.microphone_packets == 1);
		CHECK(r->headset == VRA_HEADSET_SPEAKER and r->beat == 2);
		h.microphone = AudioFormat{1, 48000};
		bridge.on_connected(h);
		bridge.publish_headset();
		CHECK(r->headset == (VRA_HEADSET_SPEAKER | VRA_HEADSET_MIC));
		bridge.on_disconnected();
		CHECK(r->headset == 0);
		bridge.on_connected(h);
		bridge.publish_headset();
		CHECK(r->headset != 0);
	}
	CHECK(r->headset == 0);
}

namespace
{
void remix_reference(const int16_t * in, uint32_t in_ch, int16_t * out, uint32_t out_ch, size_t frames)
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
	void process(std::span<const int16_t> in, std::vector<int16_t> & out)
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
} // namespace

static void test_remix_bitexact()
{
	// Boundary values for int16_t truncation-toward-zero averaging (including -32768 + -32768, -1 + -2, etc.).
	const int16_t edges[] = {-32768, -32767, -3, -2, -1, 0, 1, 2, 3, 32766, 32767};
	std::vector<int16_t> edge_stereo;
	for (int16_t a: edges)
		for (int16_t b: edges)
		{
			edge_stereo.push_back(a);
			edge_stereo.push_back(b);
		}
	const size_t edge_frames = edge_stereo.size() / 2;
	std::vector<int16_t> ref_edge(edge_frames), got_edge(edge_frames);
	remix_reference(edge_stereo.data(), 2, ref_edge.data(), 1, edge_frames);
	pcm::remix(edge_stereo.data(), 2, got_edge.data(), 1, edge_frames);
	CHECK(got_edge == ref_edge);

	// In-place 2 -> 1 downmix must also match reference.
	std::vector<int16_t> inplace = edge_stereo;
	pcm::remix(inplace.data(), 2, inplace.data(), 1, edge_frames);
	inplace.resize(edge_frames);
	CHECK(inplace == ref_edge);

	std::mt19937 rng(0x13572468u);
	const std::pair<uint32_t, uint32_t> cfgs[] = {{1, 1}, {1, 2}, {1, 3}, {1, 4}, {2, 1},
	                                              {2, 2}, {2, 4}, {4, 1}, {4, 2}, {6, 2}};
	const size_t frame_counts[] = {0, 1, 2, 7, 8, 9, 15, 16, 17, 63, 64, 65, 240, 1025};
	for (auto [in_ch, out_ch]: cfgs)
	{
		for (size_t frames: frame_counts)
		{
			std::vector<int16_t> src(frames * in_ch);
			for (auto & s: src)
				s = int16_t(rng());
			std::vector<int16_t> ref(frames * out_ch, int16_t(0x5a5a));
			std::vector<int16_t> got(frames * out_ch, int16_t(0x5a5a));
			remix_reference(src.data(), in_ch, ref.data(), out_ch, frames);
			pcm::remix(src.data(), in_ch, got.data(), out_ch, frames);
			CHECK(got == ref);
		}
	}
}

static void test_resampler_bitexact()
{
	struct Case
	{
		uint32_t in_rate, out_rate, ch;
	};
	const Case cases[] = {
	        {48000, 44100, 2},
	        {44100, 48000, 2},
	        {48000, 44100, 1},
	        {44100, 48000, 1},
	        {8000, 48000, 2},
	        {8000, 48000, 1},
	        {16000, 48000, 2},
	        {96000, 48000, 2},
	        {48000, 44100, 4},
	        {48000, 48000, 2},
	};
	// Targeted FMA half-tie midpoint regression (8000 -> 48000, f = 1/6, a = -5000, b = 25003).
	for (uint32_t ch: {1u, 2u})
	{
		std::vector<int16_t> edge;
		for (int k = 0; k < 12; ++k)
		{
			const int16_t v = (k & 1) ? 25003 : -5000;
			for (uint32_t c = 0; c < ch; ++c)
				edge.push_back(v);
		}
		ResamplerReference ref_rs;
		pcm::Resampler got_rs;
		ref_rs.configure(8000, 48000, ch);
		got_rs.configure(8000, 48000, ch);
		std::vector<int16_t> ref_out, got_out;
		ref_rs.process(edge, ref_out);
		got_rs.process(edge, got_out);
		CHECK(got_out == ref_out);
	}
	std::mt19937 rng(0x2468ace0u);
	for (auto c: cases)
	{
		const size_t total_frames = 4096;
		std::vector<int16_t> src(total_frames * c.ch);
		for (size_t f = 0; f < total_frames; ++f)
		{
			for (uint32_t ch = 0; ch < c.ch; ++ch)
			{
				if (f < 128)
					src[f * c.ch + ch] = (f & 1) ? 32767 : -32768; // full-scale clamping stress
				else
					src[f * c.ch + ch] = int16_t(rng());
			}
		}

		// Pre-populate output with sentinel to verify append semantics.
		std::vector<int16_t> ref_out = {123, -456, 789};
		std::vector<int16_t> got_out = {123, -456, 789};
		ResamplerReference ref_rs;
		pcm::Resampler got_rs;
		ref_rs.configure(c.in_rate, c.out_rate, c.ch);
		got_rs.configure(c.in_rate, c.out_rate, c.ch);

		// Stream in varied chunk sizes (1, 2, 3, 7, 17, 37, 240, 960) to cover prev-frame boundaries and tails.
		const size_t chunks[] = {1, 2, 3, 7, 17, 37, 240, 960};
		size_t off = 0, ci = 0;
		while (off < total_frames)
		{
			size_t n = std::min(total_frames - off, chunks[ci++ % std::size(chunks)]);
			auto blk = std::span<const int16_t>(src.data() + off * c.ch, n * c.ch);
			ref_rs.process(blk, ref_out);
			got_rs.process(blk, got_out);
			off += n;
		}
		CHECK(got_out == ref_out);
	}
}

static void test_bridge_zero_allocs()
{
	struct NullSession final : VrSession
	{
		size_t samples = 0;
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
		void send_audio(std::span<const int16_t> pcm) override { samples += pcm.size(); }
		void set_microphone(bool) override {}
	};

	auto r = new_region();
	NullSession s;
	AudioBridge bridge(r.get(), s, nullptr, false);
	HeadsetInfo h;
	h.speaker = AudioFormat{2, 48000};
	h.microphone = AudioFormat{1, 48000};
	bridge.on_connected(h);
	r->play.rate = 48000;

	std::vector<int16_t> blk(480 * 2, 1234);
	std::vector<int16_t> mic_mono(240, -321);
	std::vector<int16_t> mic_stereo(240 * 2, 654);

	// Warm one packet so any first-time state is settled, then prove steady state makes zero heap allocations.
	pcm::ring_write(r->play, r->play_data, blk.data(), 240);
	bridge.pump_speaker();
	bridge.on_microphone(mic_mono, 0);
	pcm::ring_skip(r->mic, 240);

	// Sanity-check that our global operator new hook observes std::vector heap allocations.
	g_alloc_count = 0;
	g_count_allocs = true;
	{
		std::vector<int16_t> probe;
		probe.reserve(64);
		int16_t * volatile sink = probe.data();
		(void)sink;
	}
	g_count_allocs = false;
	CHECK(g_alloc_count >= 1);

	g_alloc_count = 0;
	g_count_allocs = true;
	for (int i = 0; i < 100; ++i)
	{
		pcm::ring_write(r->play, r->play_data, blk.data(), 240);
		bridge.pump_speaker();
		bridge.on_microphone(mic_mono, i);
		pcm::ring_skip(r->mic, 240);
	}
	// Also test resampled + remixed speaker (44.1 kHz -> 48 kHz mono) and stereo mic downmix without allocations.
	h.speaker = AudioFormat{1, 48000};
	h.microphone = AudioFormat{2, 48000};
	bridge.on_connected(h);
	r->play.rate = 44100;
	for (int i = 0; i < 100; ++i)
	{
		pcm::ring_write(r->play, r->play_data, blk.data(), 441);
		bridge.pump_speaker();
		bridge.on_microphone(mic_stereo, i);
		pcm::ring_skip(r->mic, 240);
	}
	g_count_allocs = false;
	CHECK(g_alloc_count == 0);
	CHECK(s.samples > 0);
}

int main()
{
	test_map();
	test_ring();
	test_remix();
	test_resampler();
	test_bridge_speaker();
	test_bridge_microphone();
	test_bridge_headset_state();
	test_remix_bitexact();
	test_resampler_bitexact();
	test_bridge_zero_allocs();
	// Bug #15 guards: ring underflow with wr-rd > cap, remix in_ch==0, out-of-range rate, timestamped quanta
	{
		vra_region r{};
		vra_region_init(&r);
		r.play.write = r.play.capacity + 500;
		r.play.read = 0;
		CHECK(pcm::ring_available(r.play) == r.play.capacity);
		CHECK(pcm::ring_write(r.play, r.play_data, r.play_data, 10) == 0);
		int16_t dummy[8]{};
		pcm::remix(dummy, 0, dummy, 2, 4);

		struct StampSession : RecordingSession
		{
			std::vector<ns> stamps;
			void send_audio(std::span<const int16_t> pcm, ns ts) override
			{
				stamps.push_back(ts);
				RecordingSession::send_audio(pcm);
			}
		} ss;
		ss.is_connected = true;
		AudioBridge bridge(&r, ss, nullptr, false);
		HeadsetInfo hi{};
		hi.speaker = AudioFormat{2, 48000};
		bridge.on_connected(hi);
		r.play.write = 0;
		r.play.read = 0;
		r.play.rate = 10; // out of range [8000, 192000]: discarded
		auto blk = tone(440, 48000, 2, 240);
		pcm::ring_write(r.play, r.play_data, blk.data(), 240);
		bridge.pump_speaker();
		CHECK(ss.stamps.empty());
		r.play.rate = 48000;
		pcm::ring_write(r.play, r.play_data, blk.data(), 240);
		pcm::ring_write(r.play, r.play_data, blk.data(), 240);
		bridge.pump_speaker();
		CHECK(ss.stamps.size() == 2 and ss.stamps[1] > ss.stamps[0]);
	}
	return test_result("audio");
}
