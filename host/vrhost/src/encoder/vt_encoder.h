// SPDX-License-Identifier: GPL-3.0-or-later
// VideoToolbox low-latency encoder (hardware only). One instance per eye stream. Output is Annex-B with the
// parameter sets in-band before each IDR by default (or 4-byte BE length-prefixed NALs when requested).
#pragma once
#include <CoreMedia/CMSampleBuffer.h>
#include <CoreVideo/CoreVideo.h>
#include <cstdint>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

namespace vrhost
{
struct EncoderConfig
{
	enum class Codec
	{
		hevc,
		h264,
	} codec = Codec::hevc;
	uint32_t width = 0, height = 0;
	float fps = 72;
	uint32_t bitrate_bps = 50'000'000;
	// Tuning knobs measured by `--selftest-encoder` (docs/vr.md, encode budget). Defaults = the M0 configuration.
	bool low_latency_rc = true;      // kVTVideoEncoderSpecification_EnableLowLatencyRateControl
	bool prioritize_speed = false;   // kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality
	int max_frame_delay = -1;        // kVTCompressionPropertyKey_MaxFrameDelayCount (-1 = unset)
	int qp = 0;                      // > 0: constant QP via Min/MaxAllowedFrameQP instead of the bitrate target
	// Watchdog: an encode whose output callback has not come after this long is given up (EncodeStalled) and the
	// session replaced, so a hung VideoToolbox callback cannot stop the stream for good. 0 = wait forever. A frame
	// takes ~5-10 ms at 90 Hz; 500 ms is far above any real encode, a stall then costs one frame and an IDR.
	uint32_t stall_timeout_ms = 500;
};

// encode() gave up on a frame whose output callback did not come within EncoderConfig::stall_timeout_ms. The
// VideoToolbox session has been replaced: the next frame starts a new stream (IDR).
struct EncodeStalled : std::runtime_error
{
	using std::runtime_error::runtime_error;
};

struct EncodedFrame
{
	std::vector<uint8_t> annexb; // Annex-B by default, or 4-byte BE length-prefixed NALs for BitstreamFormat::length_prefixed_4b
	bool idr = false;
	int64_t encode_begin = 0, encode_end = 0; // host clock ns
};

class VtEncoder
{
public:
	enum class BitstreamFormat
	{
		annexb,
		length_prefixed_4b,
	};

	// Throws std::runtime_error when no hardware encoder with low-latency rate control is available.
	explicit VtEncoder(const EncoderConfig &);
	~VtEncoder();
	VtEncoder(const VtEncoder &) = delete;
	VtEncoder & operator=(const VtEncoder &) = delete;

	// Synchronous: returns when the frame's bitstream is available. Input: '420f' CVPixelBuffer of the configured size.
	// Throws EncodeStalled when the output does not come within the watchdog timeout (the session is replaced).
	EncodedFrame encode(CVPixelBufferRef, int64_t pts_ns, bool force_idr, BitstreamFormat = BitstreamFormat::annexb);
	EncodedFrame encode(CVPixelBufferRef, int64_t pts_ns, bool force_idr, std::vector<uint8_t> reuse_buf);
	EncodedFrame encode(CVPixelBufferRef, int64_t pts_ns, bool force_idr, BitstreamFormat, std::vector<uint8_t> reuse_buf);
	void set_bitrate(uint32_t bps);

	bool hardware() const;
	bool low_latency() const;
	// Properties VideoToolbox did not accept (for the self-test report).
	const std::vector<std::string> & rejected() const;
	const EncoderConfig & config() const;
	// Pixel buffer pool of the session ('420f', IOSurface-backed, Metal-compatible).
	CVPixelBufferPoolRef pool() const;
	// encodes given up by the watchdog (each replaced the session)
	uint64_t stalls() const;
	// Test seam: the outputs of the next `frames` encodes are handed over `ms` late, as by a hung VideoToolbox callback.
	void test_delay_outputs(int frames, uint32_t ms);
	// Test seam: converts a CMSampleBuffer through the same path as encode().
	static EncodedFrame test_convert_sample(EncoderConfig::Codec, BitstreamFormat, CMSampleBufferRef);

private:
	struct impl;
	std::unique_ptr<impl> p;
};
} // namespace vrhost
