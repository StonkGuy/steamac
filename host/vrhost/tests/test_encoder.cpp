// SPDX-License-Identifier: GPL-3.0-or-later
// VideoToolbox encoder: hardware + low-latency session, Annex-B with VPS/SPS/PPS before IDR only, IDR on request,
// and the bitstream decodes back to the rendered frame (frame index read from the decoded luma). The watchdog gives up
// an encode whose output does not come in time and continues on a new session.
#include "check.h"
#include "encoder/vt_encoder.h"
#include "pattern/test_pattern.h"
#include "session/clock.h"
#include "vt_decode.h"
#include "wivrn/annexb.h"

#include <CoreMedia/CoreMedia.h>
#include <chrono>
#include <cmath>
#include <cstring>
#include <span>
#include <thread>
#include <vector>

using namespace vrhost;

static CVPixelBufferRef make_nv12(uint32_t w, uint32_t h)
{
	CFDictionaryRef empty = CFDictionaryCreate(nullptr, nullptr, nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	const void * k[] = {kCVPixelBufferIOSurfacePropertiesKey, kCVPixelBufferMetalCompatibilityKey};
	const void * v[] = {empty, kCFBooleanTrue};
	CFDictionaryRef attrs = CFDictionaryCreate(nullptr, k, v, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	CVPixelBufferRef buf = nullptr;
	CVPixelBufferCreate(nullptr, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, attrs, &buf);
	CFRelease(attrs);
	CFRelease(empty);
	return buf;
}

static std::vector<uint8_t> ref_length_prefixed(std::span<const uint8_t> annexb_stream)
{
	std::vector<uint8_t> out;
	for (auto nal: annexb::split(annexb_stream))
	{
		uint32_t n = uint32_t(nal.size());
		uint8_t len[4] = {uint8_t(n >> 24), uint8_t(n >> 16), uint8_t(n >> 8), uint8_t(n)};
		out.insert(out.end(), len, len + 4);
		out.insert(out.end(), nal.begin(), nal.end());
	}
	return out;
}

static std::vector<std::span<const uint8_t>> split_length_prefixed_4b(std::span<const uint8_t> data, bool & valid)
{
	std::vector<std::span<const uint8_t>> nals;
	valid = true;
	size_t pos = 0;
	while (pos < data.size())
	{
		if (data.size() - pos < 4)
		{
			valid = false;
			return {};
		}
		uint32_t len = (uint32_t(data[pos]) << 24) | (uint32_t(data[pos + 1]) << 16) |
		               (uint32_t(data[pos + 2]) << 8) | uint32_t(data[pos + 3]);
		pos += 4;
		if (len == 0 or len > data.size() - pos)
		{
			valid = false;
			return {};
		}
		nals.push_back(data.subspan(pos, len));
		pos += len;
	}
	return nals;
}

static void run(EncoderConfig::Codec codec, VtEncoder::BitstreamFormat fmt = VtEncoder::BitstreamFormat::annexb)
{
	const bool hevc = codec == EncoderConfig::Codec::hevc;
	const bool lp4 = fmt == VtEncoder::BitstreamFormat::length_prefixed_4b;
	VtEncoder enc({.codec = codec, .width = 640, .height = 704, .fps = 72, .bitrate_bps = 10'000'000});
	CHECK(enc.hardware());
	CHECK(enc.low_latency());
	TestPattern pattern;
	VtDecoder dec(hevc);
	CVPixelBufferRef buf = make_nv12(640, 704);
	REQUIRE(buf);

	// rendered pattern carries the frame index
	pattern.render(buf, Pose{}, Fov{}, 0x1234);
	CHECK(TestPattern::read_frame_index(buf) == 0x1234);

	for (int i = 0; i < 20; ++i)
	{
		Pose eye{.orientation = {0, std::sin(i * 0.01f), 0, std::cos(i * 0.01f)}};
		pattern.render(buf, eye, Fov{}, i);
		bool force = i == 10;
		EncodedFrame f = lp4 ? enc.encode(buf, i * 13'888'888, force, fmt) : enc.encode(buf, i * 13'888'888, force);
		REQUIRE(not f.annexb.empty());
		CHECK(f.encode_end >= f.encode_begin);
		bool want_idr = i == 0 or i == 10; // infinite GOP: only the first frame and the requested one
		CHECK(f.idr == want_idr);

		std::vector<uint8_t> decode_annexb;
		std::vector<std::span<const uint8_t>> nals;
		if (lp4)
		{
			bool lp_valid = false;
			nals = split_length_prefixed_4b(f.annexb, lp_valid);
			REQUIRE(lp_valid);
			REQUIRE(annexb::append_length_prefixed(decode_annexb, f.annexb, 4));
			CHECK(ref_length_prefixed(decode_annexb) == f.annexb);
		}
		else
		{
			nals = annexb::split(f.annexb);
		}
		REQUIRE(not nals.empty());
		if (hevc)
		{
			int t0 = annexb::hevc_nal_type(nals[0]);
			if (want_idr)
			{
				REQUIRE(nals.size() >= 4);
				CHECK(t0 == annexb::hevc_vps);
				CHECK(annexb::hevc_nal_type(nals[1]) == annexb::hevc_sps);
				CHECK(annexb::hevc_nal_type(nals[2]) == annexb::hevc_pps);
				bool irap = false;
				for (auto n: nals)
					irap |= annexb::hevc_is_irap(annexb::hevc_nal_type(n));
				CHECK(irap);
			}
			else
			{
				for (auto n: nals)
				{
					int t = annexb::hevc_nal_type(n);
					CHECK(t != annexb::hevc_vps and t != annexb::hevc_sps and t != annexb::hevc_pps);
				}
			}
		}
		CVPixelBufferRef out = dec.decode(lp4 ? std::span<const uint8_t>(decode_annexb) : std::span<const uint8_t>(f.annexb));
		REQUIRE(out);
		CHECK(CVPixelBufferGetWidth(out) == 640 and CVPixelBufferGetHeight(out) == 704);
		int64_t idx = TestPattern::read_frame_index(out);
		if (idx != i)
			fprintf(stderr, "frame %d decoded as %lld\n", i, (long long)idx);
		CHECK(idx == i);
		CVPixelBufferRelease(out);
	}
	CVPixelBufferRelease(buf);
}

static std::vector<uint8_t> pack_nals(std::span<const std::vector<uint8_t>> nals, int length_size)
{
	std::vector<uint8_t> out;
	for (auto & n: nals)
	{
		for (int i = length_size - 1; i >= 0; --i)
			out.push_back(uint8_t((n.size() >> (8 * i)) & 0xff));
		out.insert(out.end(), n.begin(), n.end());
	}
	return out;
}

static std::vector<std::vector<uint8_t>> extract_param_sets(EncoderConfig::Codec codec)
{
	VtEncoder enc({.codec = codec, .width = 640, .height = 704, .fps = 72, .bitrate_bps = 10'000'000});
	TestPattern pattern;
	CVPixelBufferRef buf = make_nv12(640, 704);
	REQUIRE(buf);
	pattern.render(buf, Pose{}, Fov{}, 1);
	EncodedFrame f = enc.encode(buf, 0, true);
	CVPixelBufferRelease(buf);
	std::vector<std::vector<uint8_t>> ps;
	for (auto nal: annexb::split(f.annexb))
	{
		if (codec == EncoderConfig::Codec::hevc)
		{
			int t = annexb::hevc_nal_type(nal);
			if (t == annexb::hevc_vps or t == annexb::hevc_sps or t == annexb::hevc_pps)
				ps.emplace_back(nal.begin(), nal.end());
		}
		else
		{
			int t = nal.empty() ? -1 : (nal[0] & 0x1f);
			if (t == 7 or t == 8) // H.264 SPS / PPS
				ps.emplace_back(nal.begin(), nal.end());
		}
	}
	REQUIRE(ps.size() >= (codec == EncoderConfig::Codec::hevc ? 3u : 2u));
	return ps;
}

static CMSampleBufferRef make_sample_buffer(EncoderConfig::Codec codec, std::span<const std::vector<uint8_t>> param_sets,
                                            int length_size, bool idr, CMBlockBufferRef block, size_t sample_size)
{
	std::vector<const uint8_t *> ptrs;
	std::vector<size_t> sizes;
	for (auto & p: param_sets)
	{
		ptrs.push_back(p.data());
		sizes.push_back(p.size());
	}
	CMFormatDescriptionRef fmt = nullptr;
	OSStatus st = codec == EncoderConfig::Codec::hevc
	                      ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(
	                                nullptr, ptrs.size(), ptrs.data(), sizes.data(), length_size, nullptr, &fmt)
	                      : CMVideoFormatDescriptionCreateFromH264ParameterSets(
	                                nullptr, ptrs.size(), ptrs.data(), sizes.data(), length_size, &fmt);
	REQUIRE(st == noErr and fmt);
	CMSampleBufferRef sample = nullptr;
	st = CMSampleBufferCreateReady(nullptr, block, fmt, 1, 0, nullptr, 1, &sample_size, &sample);
	CFRelease(fmt);
	REQUIRE(st == noErr and sample);
	CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sample, true);
	REQUIRE(att and CFArrayGetCount(att) > 0);
	auto dict = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(att, 0);
	CFDictionarySetValue(dict, kCMSampleAttachmentKey_NotSync, idr ? kCFBooleanFalse : kCFBooleanTrue);
	return sample;
}

static void run_length_prefixed_parity()
{
	const auto hevc_ps = extract_param_sets(EncoderConfig::Codec::hevc);
	const auto h264_ps = extract_param_sets(EncoderConfig::Codec::h264);

	std::vector<uint8_t> large_nal(300, 0xab);
	large_nal[0] = 0x26;
	large_nal[1] = 0x01;
	std::vector<std::vector<uint8_t>> nals_small = {{0x26, 0x01, 0xaf, 0x11}, {0x4e, 0x01, 0x05, 0x22, 0x33}, {0x02, 0x01, 0x99}};
	std::vector<std::vector<uint8_t>> nals_large = {{0x02, 0x01, 0x55}, large_nal, {0x4e, 0x01, 0x05, 0x77}};

	for (auto codec: {EncoderConfig::Codec::hevc, EncoderConfig::Codec::h264})
	{
		const auto & ps = codec == EncoderConfig::Codec::hevc ? hevc_ps : h264_ps;
		for (int length_size: {1, 2, 4})
		{
			const auto & nals = length_size == 1 ? nals_small : nals_large;
			std::vector<uint8_t> payload = pack_nals(nals, length_size);
			for (bool idr: {true, false})
			{
				for (bool contiguous: {true, false})
				{
					CMBlockBufferRef block = nullptr;
					std::vector<uint8_t> seg0, seg1;
					if (contiguous)
					{
						OSStatus st = CMBlockBufferCreateWithMemoryBlock(
						        nullptr, payload.data(), payload.size(), kCFAllocatorNull, nullptr, 0, payload.size(), 0, &block);
						REQUIRE(st == noErr and block);
						CHECK(CMBlockBufferIsRangeContiguous(block, 0, payload.size()));
					}
					else
					{
						size_t split = std::min<size_t>(payload.size() / 2, payload.size() - 1);
						seg0.assign(payload.begin(), payload.begin() + split);
						seg1.assign(payload.begin() + split, payload.end());
						OSStatus st = CMBlockBufferCreateEmpty(nullptr, 2, 0, &block);
						REQUIRE(st == noErr and block);
						REQUIRE(CMBlockBufferAppendMemoryBlock(block, seg0.data(), seg0.size(), kCFAllocatorNull, nullptr, 0, seg0.size(), 0) == noErr);
						REQUIRE(CMBlockBufferAppendMemoryBlock(block, seg1.data(), seg1.size(), kCFAllocatorNull, nullptr, 0, seg1.size(), 0) == noErr);
						CHECK(not CMBlockBufferIsRangeContiguous(block, 0, payload.size()));
					}
					CMSampleBufferRef sample = make_sample_buffer(codec, ps, length_size, idr, block, payload.size());
					EncodedFrame ab = VtEncoder::test_convert_sample(codec, VtEncoder::BitstreamFormat::annexb, sample);
					EncodedFrame lp = VtEncoder::test_convert_sample(codec, VtEncoder::BitstreamFormat::length_prefixed_4b, sample);
					CHECK(ab.idr == idr);
					CHECK(lp.idr == idr);
					CHECK(lp.annexb == ref_length_prefixed(ab.annexb));
					std::vector<uint8_t> roundtrip;
					CHECK(annexb::append_length_prefixed(roundtrip, lp.annexb, 4));
					CHECK(roundtrip == ab.annexb);
					CFRelease(sample);
					CFRelease(block);
				}
			}
		}
	}

	// Malformed AVCC/HVCC payloads must fail cleanly in both modes
	for (std::vector<uint8_t> bad: {std::vector<uint8_t>{0, 0, 0}, std::vector<uint8_t>{0, 0, 0, 0}, std::vector<uint8_t>{0, 0, 0, 8, 1, 2}})
	{
		CMBlockBufferRef block = nullptr;
		REQUIRE(CMBlockBufferCreateWithMemoryBlock(nullptr, bad.data(), bad.size(), kCFAllocatorNull, nullptr, 0, bad.size(), 0, &block) == noErr);
		CMSampleBufferRef sample = make_sample_buffer(EncoderConfig::Codec::hevc, hevc_ps, 4, false, block, bad.size());
		for (auto fmt: {VtEncoder::BitstreamFormat::annexb, VtEncoder::BitstreamFormat::length_prefixed_4b})
		{
			bool threw = false;
			try
			{
				(void)VtEncoder::test_convert_sample(EncoderConfig::Codec::hevc, fmt, sample);
			}
			catch (const std::runtime_error &)
			{
				threw = true;
			}
			CHECK(threw);
		}
		CFRelease(sample);
		CFRelease(block);
	}
}

// Watchdog: an encode whose output comes too late (held back through the test seam, as by a hung VideoToolbox
// callback) is given up after stall_timeout_ms with EncodeStalled and counted; the encoder goes on with a new session
// whose first frame is an IDR, and the late output of the abandoned frame does not leak into the frames after it.
static void run_watchdog()
{
	VtEncoder enc({.codec = EncoderConfig::Codec::hevc, .width = 640, .height = 704, .fps = 72, .bitrate_bps = 10'000'000,
	               .stall_timeout_ms = 200});
	TestPattern pattern;
	CVPixelBufferRef buf = make_nv12(640, 704);
	REQUIRE(buf);
	auto frame = [&](int i) {
		pattern.render(buf, Pose{}, Fov{}, i);
		return enc.encode(buf, i * 13'888'888, false);
	};
	for (int i = 0; i < 3; ++i)
		CHECK(frame(i).idr == (i == 0));
	CHECK(enc.stalls() == 0);

	enc.test_delay_outputs(1, 600);
	int64_t t0 = now_ns();
	bool stalled = false;
	try
	{
		frame(3);
	}
	catch (const EncodeStalled & e)
	{
		stalled = true;
		printf("watchdog: %s after %.0f ms\n", e.what(), (now_ns() - t0) / 1e6);
	}
	int64_t waited = now_ns() - t0;
	CHECK(stalled);
	CHECK(waited >= 190'000'000 and waited < 550'000'000); // gave up at the timeout, not when the output came
	CHECK(enc.stalls() == 1);

	// a new stream: IDR first, every frame decodes to itself (the abandoned frame 3 arrives in the middle of these)
	VtDecoder dec(true);
	for (int i = 4; i < 40; ++i)
	{
		EncodedFrame f = frame(i);
		REQUIRE(not f.annexb.empty());
		CHECK(f.idr == (i == 4));
		CVPixelBufferRef out = dec.decode(f.annexb);
		REQUIRE(out);
		int64_t idx = TestPattern::read_frame_index(out);
		if (idx != i)
			fprintf(stderr, "after the stall: frame %d decoded as %lld\n", i, (long long)idx);
		CHECK(idx == i);
		CVPixelBufferRelease(out);
		std::this_thread::sleep_for(std::chrono::milliseconds(14)); // 72 Hz: the late output lands within these
	}
	CHECK(enc.stalls() == 1);
	CHECK(enc.pool() != nullptr);
	CVPixelBufferRelease(buf);
}

int main()
{
	run(EncoderConfig::Codec::hevc);
	run(EncoderConfig::Codec::h264);
	run(EncoderConfig::Codec::hevc, VtEncoder::BitstreamFormat::length_prefixed_4b);
	run(EncoderConfig::Codec::h264, VtEncoder::BitstreamFormat::length_prefixed_4b);
	run_length_prefixed_parity();
	run_watchdog();
	// M1: empty sample buffer produces empty annexb (no orphaned VPS/SPS/PPS)
	{
		VtEncoder h264({.codec = EncoderConfig::Codec::h264, .width = 640, .height = 704, .fps = 72, .bitrate_bps = 10000000});
		CVPixelBufferRef buf = make_nv12(640, 704);
		REQUIRE(buf);
		EncodedFrame idr_f = h264.encode(buf, 0, true);
		auto nals = annexb::split(idr_f.annexb);
		REQUIRE(nals.size() >= 2);
		const uint8_t * ps[] = {nals[0].data(), nals[1].data()};
		const size_t sz[] = {nals[0].size(), nals[1].size()};
		CMFormatDescriptionRef fmt = nullptr;
		REQUIRE(CMVideoFormatDescriptionCreateFromH264ParameterSets(nullptr, 2, ps, sz, 4, &fmt) == noErr);
		CMBlockBufferRef empty_bb = nullptr;
		REQUIRE(CMBlockBufferCreateEmpty(nullptr, 0, 0, &empty_bb) == noErr);
		CMSampleBufferRef sb = nullptr;
		CMSampleTimingInfo tm{kCMTimeInvalid, CMTimeMake(0, 1000), kCMTimeInvalid};
		REQUIRE(CMSampleBufferCreateReady(nullptr, empty_bb, fmt, 1, 1, &tm, 0, nullptr, &sb) == noErr);
		EncodedFrame ef = VtEncoder::test_convert_sample(EncoderConfig::Codec::h264, VtEncoder::BitstreamFormat::annexb, sb);
		CHECK(ef.annexb.empty());
		CHECK(not ef.idr);
		CFRelease(sb);
		CFRelease(empty_bb);
		CFRelease(fmt);
		CVPixelBufferRelease(buf);
	}
	// [VR-2] fast encode preset (low_latency_rc = false + prioritize_speed = true + max_frame_delay = 1)
	{
		VtEncoder fast({.codec = EncoderConfig::Codec::hevc, .width = 640, .height = 704, .fps = 90,
		               .bitrate_bps = 20'000'000, .low_latency_rc = false, .prioritize_speed = true, .max_frame_delay = 1});
		CHECK(fast.hardware());
		CHECK(not fast.low_latency());
		CVPixelBufferRef buf = make_nv12(640, 704);
		REQUIRE(buf);
		TestPattern pattern;
		pattern.render(buf, Pose{}, Fov{}, 7);
		EncodedFrame f = fast.encode(buf, 0, true);
		CHECK(not f.annexb.empty());
		CHECK(f.idr);
		CVPixelBufferRelease(buf);
	}
	// [H4] VtEncoder::encode(..., reuse_buf) overload preserves recycled buffer capacity
	{
		VtEncoder enc({.codec = EncoderConfig::Codec::hevc, .width = 640, .height = 704, .fps = 72, .bitrate_bps = 10'000'000});
		CVPixelBufferRef buf = make_nv12(640, 704);
		REQUIRE(buf);
		TestPattern pattern;
		std::vector<uint8_t> reuse;
		reuse.reserve(256 * 1024);
		const size_t cap0 = reuse.capacity();
		const uint8_t * ptr0 = reuse.data();
		pattern.render(buf, Pose{}, Fov{}, 101);
		EncodedFrame f1 = enc.encode(buf, 0, true, VtEncoder::BitstreamFormat::annexb, std::move(reuse));
		CHECK(not f1.annexb.empty());
		CHECK(f1.annexb.capacity() >= cap0);
		CHECK(f1.annexb.data() == ptr0);
		CHECK(not annexb::split(f1.annexb).empty());

		std::vector<uint8_t> recycled = std::move(f1.annexb);
		pattern.render(buf, Pose{}, Fov{}, 102);
		EncodedFrame f2 = enc.encode(buf, 13'888'888, false, VtEncoder::BitstreamFormat::annexb, std::move(recycled));
		CHECK(not f2.annexb.empty());
		CHECK(f2.annexb.data() == ptr0);
		CHECK(not annexb::split(f2.annexb).empty());
		CVPixelBufferRelease(buf);
	}
	return test_result("encoder");
}
