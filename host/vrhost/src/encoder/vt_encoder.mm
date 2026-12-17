// SPDX-License-Identifier: GPL-3.0-or-later
#include "encoder/vt_encoder.h"
#include "session/clock.h"
#include "wivrn/annexb.h"

#include <VideoToolbox/VideoToolbox.h>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <dispatch/dispatch.h>
#include <mutex>
#include <stdexcept>
#include <utility>

namespace vrhost
{
struct VtEncoder::impl
{
	EncoderConfig cfg;
	VTCompressionSessionRef session = nullptr;
	CVPixelBufferPoolRef lazy_pool = nullptr;
	bool hw = false;
	bool lowlat = false;
	std::vector<std::string> rejected;
	std::atomic<uint64_t> n_stalls{0};
	std::atomic<int> delay_frames{0}; // test seam: outputs handed over late
	std::atomic<uint32_t> delay_ms{0};
	struct Pending;
	std::shared_ptr<Pending> reusable_pending;
	size_t last_annexb_cap = 0;

	~impl();
	void open(); // creates and configures `session` (throws)
	void stalled();

	// one frame's output (shared with its output handler)
	struct Pending
	{
		std::mutex mutex;
		std::condition_variable cv;
		bool done = false;
		OSStatus status = noErr;
		EncodedFrame out;

		void complete(EncoderConfig::Codec codec, BitstreamFormat bitstream_fmt, OSStatus st, CMSampleBufferRef sample)
		{
			std::lock_guard lock(mutex);
			status = st;
			if (st == noErr and sample)
				convert(codec, bitstream_fmt, sample);
			done = true;
			cv.notify_all();
		}
		void convert(EncoderConfig::Codec codec, BitstreamFormat bitstream_fmt, CMSampleBufferRef sample);
	};
};

static void append_be32_nal(std::vector<uint8_t> & out, std::span<const uint8_t> nal)
{
	const uint32_t n = uint32_t(nal.size());
	const uint8_t len[4] = {uint8_t(n >> 24), uint8_t(n >> 16), uint8_t(n >> 8), uint8_t(n)};
	out.insert(out.end(), len, len + 4);
	out.insert(out.end(), nal.begin(), nal.end());
}

static bool append_length_prefixed_4b(std::vector<uint8_t> & out, std::span<const uint8_t> data, int length_size)
{
	if (length_size != 1 and length_size != 2 and length_size != 4)
		return false;
	if (length_size == 4)
	{
		size_t pos = 0;
		while (pos < data.size())
		{
			if (data.size() - pos < 4)
				return false;
			const uint32_t len = (uint32_t(data[pos]) << 24) | (uint32_t(data[pos + 1]) << 16) |
			                     (uint32_t(data[pos + 2]) << 8) | uint32_t(data[pos + 3]);
			pos += 4;
			if (len == 0 or len > data.size() - pos)
				return false;
			pos += len;
		}
		out.insert(out.end(), data.begin(), data.end());
		return true;
	}
	size_t pos = 0;
	while (pos < data.size())
	{
		if (data.size() - pos < size_t(length_size))
			return false;
		size_t len = 0;
		for (int i = 0; i < length_size; ++i)
			len = (len << 8) | data[pos + i];
		pos += size_t(length_size);
		if (len == 0 or len > data.size() - pos)
			return false;
		append_be32_nal(out, data.subspan(pos, len));
		pos += len;
	}
	return true;
}

void VtEncoder::impl::Pending::convert(EncoderConfig::Codec codec, BitstreamFormat bitstream_fmt, CMSampleBufferRef sample)
{
	out.annexb.clear();
	out.idr = true;
	CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sample, false);
	if (att and CFArrayGetCount(att) > 0)
	{
		auto dict = (CFDictionaryRef)CFArrayGetValueAtIndex(att, 0);
		CFBooleanRef not_sync = nullptr;
		if (CFDictionaryGetValueIfPresent(dict, kCMSampleAttachmentKey_NotSync, (const void **)&not_sync))
			out.idr = not CFBooleanGetValue(not_sync);
	}

	CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sample);
	if (not fmt)
	{
		status = kVTVideoEncoderMalfunctionErr;
		return;
	}
	int length_size = 4;
	size_t count = 0;
	const uint8_t * ps = nullptr;
	size_t ps_size = 0;
	auto get_ps = [&](size_t i, size_t * n_out, int * len_out) -> OSStatus {
		return codec == EncoderConfig::Codec::hevc
		               ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, i, &ps, &ps_size, n_out, len_out)
		               : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &ps, &ps_size, n_out, len_out);
	};
	get_ps(0, &count, &length_size);

	CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
	const size_t total = block ? CMBlockBufferGetDataLength(block) : 0;
	if (total == 0)
	{
		out.idr = false;
		return;
	}

	size_t ps_bytes = 0;
	if (out.idr)
	{
		for (size_t i = 0; i < count; ++i)
			if (get_ps(i, nullptr, nullptr) == noErr)
				ps_bytes += 4 + ps_size;
	}
	const size_t body_cap = length_size == 4 ? total : (length_size == 2 ? total * 2 : total * 3);
	out.annexb.reserve(ps_bytes + body_cap + 64);

	if (out.idr)
	{
		for (size_t i = 0; i < count; ++i)
		{
			if (get_ps(i, nullptr, nullptr) == noErr)
			{
				if (bitstream_fmt == BitstreamFormat::annexb)
					annexb::append_nal(out.annexb, {ps, ps_size});
				else
					append_be32_nal(out.annexb, {ps, ps_size});
			}
		}
	}

	std::span<const uint8_t> src;
	std::vector<uint8_t> tmp;
	char * ptr = nullptr;
	size_t len_at = 0;
	if (CMBlockBufferIsRangeContiguous(block, 0, total) and
	    CMBlockBufferGetDataPointer(block, 0, &len_at, nullptr, &ptr) == kCMBlockBufferNoErr and
	    ptr and len_at >= total)
	{
		src = {reinterpret_cast<const uint8_t *>(ptr), total};
	}
	else
	{
		tmp.resize(total);
		if (CMBlockBufferCopyDataBytes(block, 0, total, tmp.data()) != kCMBlockBufferNoErr)
		{
			status = kVTVideoEncoderMalfunctionErr;
			return;
		}
		src = tmp;
	}

	const bool ok = bitstream_fmt == BitstreamFormat::annexb
	                        ? annexb::append_length_prefixed(out.annexb, src, length_size)
	                        : append_length_prefixed_4b(out.annexb, src, length_size);
	if (not ok)
		status = kVTVideoEncoderMalfunctionErr;
}

static void set_prop(VTCompressionSessionRef s, CFStringRef key, CFTypeRef value, bool required)
{
	OSStatus st = VTSessionSetProperty(s, key, value);
	if (st != noErr and required)
		throw std::runtime_error("VTSessionSetProperty " + std::string(CFStringGetCStringPtr(key, kCFStringEncodingUTF8) ?: "?") + " failed: " + std::to_string(st));
}

static void set_num(VTCompressionSessionRef s, CFStringRef key, double v, bool required)
{
	CFNumberRef n = CFNumberCreate(nullptr, kCFNumberDoubleType, &v);
	set_prop(s, key, n, required);
	CFRelease(n);
}

void VtEncoder::impl::open()
{
	rejected.clear();
	const void * spec_keys[] = {kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder,
	                            kVTVideoEncoderSpecification_EnableLowLatencyRateControl};
	const void * spec_values[] = {kCFBooleanTrue, cfg.low_latency_rc ? kCFBooleanTrue : kCFBooleanFalse};
	CFDictionaryRef spec = CFDictionaryCreate(nullptr, spec_keys, spec_values, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);

	CMVideoCodecType codec = cfg.codec == EncoderConfig::Codec::hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;
	// Callers supply IOSurface-backed '420f' CVPixelBuffers from SessionEncoderSink, so omit
	// source attributes here to avoid allocating a duplicate internal VT pixel buffer pool.
	OSStatus st = VTCompressionSessionCreate(nullptr, cfg.width, cfg.height, codec, spec, nullptr, nullptr, nullptr, nullptr, &session);
	CFRelease(spec);
	if (st != noErr)
		throw std::runtime_error("no hardware low-latency " + std::string(cfg.codec == EncoderConfig::Codec::hevc ? "HEVC" : "H.264") + " encoder for " + std::to_string(cfg.width) + "x" + std::to_string(cfg.height) + " (VTCompressionSessionCreate " + std::to_string(st) + ")");

	auto s = session;
	set_prop(s, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue, false);
	set_prop(s, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse, true);
	set_prop(s, kVTCompressionPropertyKey_ProfileLevel,
	         cfg.codec == EncoderConfig::Codec::hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel, false);
	// Infinite GOP: IDR only on request (WiVRn's IDR handler model).
	set_num(s, kVTCompressionPropertyKey_MaxKeyFrameInterval, INT32_MAX, false);
	set_num(s, kVTCompressionPropertyKey_ExpectedFrameRate, cfg.fps, false);
	set_num(s, kVTCompressionPropertyKey_AverageBitRate, cfg.bitrate_bps, false);
	if (not cfg.low_latency_rc and cfg.bitrate_bps > 0)
	{
		double bytes_per_sec = double(cfg.bitrate_bps) / 8.0;
		double one_sec = 1.0;
		CFNumberRef nums[2] = {
		        CFNumberCreate(nullptr, kCFNumberDoubleType, &bytes_per_sec),
		        CFNumberCreate(nullptr, kCFNumberDoubleType, &one_sec),
		};
		CFArrayRef limits = CFArrayCreate(nullptr, (const void **)nums, 2, &kCFTypeArrayCallBacks);
		set_prop(s, kVTCompressionPropertyKey_DataRateLimits, limits, false);
		CFRelease(limits);
		CFRelease(nums[0]);
		CFRelease(nums[1]);
	}
	// BT.709 full range, matching WiVRn's server colour conversion (foveation.comp) and client sampler setup.
	set_prop(s, kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2, false);
	set_prop(s, kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2, false);
	set_prop(s, kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2, false);

	auto opt = [&](CFStringRef key, CFTypeRef v, const char * name) {
		if (VTSessionSetProperty(s, key, v) != noErr)
			rejected.push_back(name);
	};
	auto opt_num = [&](CFStringRef key, double v, const char * name) {
		CFNumberRef n = CFNumberCreate(nullptr, kCFNumberDoubleType, &v);
		opt(key, n, name);
		CFRelease(n);
	};
	if (cfg.prioritize_speed)
		opt(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue, "PrioritizeEncodingSpeedOverQuality");
	if (cfg.max_frame_delay >= 0)
		opt_num(kVTCompressionPropertyKey_MaxFrameDelayCount, cfg.max_frame_delay, "MaxFrameDelayCount");
	if (cfg.qp > 0)
	{
		opt_num(kVTCompressionPropertyKey_MinAllowedFrameQP, cfg.qp, "MinAllowedFrameQP");
		opt_num(kVTCompressionPropertyKey_MaxAllowedFrameQP, cfg.qp, "MaxAllowedFrameQP");
	}

	// RequireHardwareAcceleratedVideoEncoder makes session creation fail without a hardware encoder. The read-back
	// property is not supported by every encoder (the low-latency HEVC one returns an error), so only an explicit
	// "false" counts as software.
	hw = true;
	CFBooleanRef using_hw = nullptr;
	OSStatus hs = VTSessionCopyProperty(s, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder, nullptr, &using_hw);
	if (hs == noErr and using_hw)
	{
		hw = CFBooleanGetValue(using_hw);
		CFRelease(using_hw);
	}
	// Session creation fails when EnableLowLatencyRateControl cannot be honoured, so a session = low-latency RC.
	lowlat = cfg.low_latency_rc;
	if (not hw)
		throw std::runtime_error("VideoToolbox picked a software encoder; hardware is required");
	VTCompressionSessionPrepareToEncodeFrames(s);
}

VtEncoder::VtEncoder(const EncoderConfig & cfg) :
        p(std::make_unique<impl>())
{
	p->cfg = cfg;
	p->open();
}

VtEncoder::~VtEncoder() = default;

VtEncoder::impl::~impl()
{
	if (lazy_pool)
	{
		CVPixelBufferPoolRelease(lazy_pool);
		lazy_pool = nullptr;
	}
	if (session)
	{
		VTCompressionSessionInvalidate(session);
		CFRelease(session);
	}
}

// The watchdog fired: count, log the first one, and continue on a new session. The old one may be wedged in
// VideoToolbox, so it is torn down off this thread (a blocking Invalidate must not stall the encoder again); its late
// callbacks only reach their own abandoned Pending.
void VtEncoder::impl::stalled()
{
	if (n_stalls++ == 0)
		fprintf(stderr, "vrhost: VideoToolbox gave no output for %u ms (%ux%u %s): session replaced; further stalls are only counted\n",
		        cfg.stall_timeout_ms, cfg.width, cfg.height, cfg.codec == EncoderConfig::Codec::hevc ? "HEVC" : "H.264");
	VTCompressionSessionRef old = std::exchange(session, nullptr);
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
		VTCompressionSessionInvalidate(old);
		CFRelease(old);
	});
	try
	{
		open();
	}
	catch (const std::exception & e)
	{
		if (session)
		{
			VTCompressionSessionInvalidate(session);
			CFRelease(session);
			session = nullptr;
		}
		fprintf(stderr, "vrhost: VideoToolbox session not recreated after a stall: %s\n", e.what());
	}
}

EncodedFrame VtEncoder::encode(CVPixelBufferRef buf, int64_t pts_ns, bool force_idr, BitstreamFormat bitstream_fmt)
{
	return encode(buf, pts_ns, force_idr, bitstream_fmt, {});
}

EncodedFrame VtEncoder::encode(CVPixelBufferRef buf, int64_t pts_ns, bool force_idr, std::vector<uint8_t> reuse_buf)
{
	return encode(buf, pts_ns, force_idr, BitstreamFormat::annexb, std::move(reuse_buf));
}

EncodedFrame VtEncoder::encode(CVPixelBufferRef buf, int64_t pts_ns, bool force_idr, BitstreamFormat bitstream_fmt,
                               std::vector<uint8_t> reuse_buf)
{
	if (not p->session)
		throw std::runtime_error("no VideoToolbox session (not recreated after a stall)");
	// Reuse Pending across normal frames; detached only when the watchdog gives up on a stalled callback.
	if (not p->reusable_pending)
		p->reusable_pending = std::make_shared<impl::Pending>();
	auto pending = p->reusable_pending;
	{
		std::lock_guard lk(pending->mutex);
		pending->done = false;
		pending->status = noErr;
		pending->out.idr = false;
		if (reuse_buf.capacity() > pending->out.annexb.capacity())
			pending->out.annexb = std::move(reuse_buf);
		pending->out.annexb.clear();
		if (p->last_annexb_cap > 0)
			pending->out.annexb.reserve(p->last_annexb_cap);
	}
	const EncoderConfig::Codec codec = p->cfg.codec;
	bool late = false;
	for (int n = p->delay_frames; n > 0 and not late;)
		late = p->delay_frames.compare_exchange_weak(n, n - 1);
	const int64_t delay = late ? int64_t(p->delay_ms) * 1'000'000 : 0;
	int64_t begin = now_ns();
	static const CFDictionaryRef kForceKeyFrameDict = [] {
		const void * k[] = {kVTEncodeFrameOptionKey_ForceKeyFrame};
		const void * v[] = {kCFBooleanTrue};
		return CFDictionaryCreate(nullptr, k, v, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	}();
	CFDictionaryRef props = force_idr ? kForceKeyFrameDict : nullptr;
	OSStatus st = VTCompressionSessionEncodeFrameWithOutputHandler(
	        p->session, buf, CMTimeMake(pts_ns, 1'000'000'000), kCMTimeInvalid, props, nullptr,
	        ^(OSStatus status, VTEncodeInfoFlags infoFlags, CMSampleBufferRef sample) {
		        CMSampleBufferRef use_sample = (infoFlags & kVTEncodeInfo_FrameDropped) ? nullptr : sample;
		        if (not delay)
			        return pending->complete(codec, bitstream_fmt, status, use_sample);
		        if (use_sample)
			        CFRetain(use_sample);
		        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
			        pending->complete(codec, bitstream_fmt, status, use_sample);
			        if (use_sample)
				        CFRelease(use_sample);
		        });
	        });
	if (st != noErr)
	{
		p->reusable_pending.reset();
		throw std::runtime_error("VTCompressionSessionEncodeFrame failed: " + std::to_string(st));
	}

	std::unique_lock lock(pending->mutex);
	auto ready = [&] { return pending->done; };
	if (p->cfg.stall_timeout_ms == 0)
		pending->cv.wait(lock, ready);
	else if (not pending->cv.wait_for(lock, std::chrono::milliseconds(p->cfg.stall_timeout_ms), ready))
	{
		lock.unlock();
		p->reusable_pending.reset(); // detach so late callback never touches reused Pending
		p->stalled();
		throw EncodeStalled("VideoToolbox gave no output for " + std::to_string(p->cfg.stall_timeout_ms) + " ms");
	}
	if (pending->status != noErr)
		throw std::runtime_error("encode failed: " + std::to_string(pending->status));
	p->last_annexb_cap = std::max(p->last_annexb_cap, pending->out.annexb.capacity());
	EncodedFrame r = std::move(pending->out);
	r.encode_begin = begin;
	r.encode_end = now_ns();
	return r;
}

void VtEncoder::set_bitrate(uint32_t bps)
{
	if (p->session)
		set_num(p->session, kVTCompressionPropertyKey_AverageBitRate, bps, false);
	p->cfg.bitrate_bps = bps;
}

bool VtEncoder::hardware() const { return p->hw; }
bool VtEncoder::low_latency() const { return p->lowlat; }
const std::vector<std::string> & VtEncoder::rejected() const { return p->rejected; }
const EncoderConfig & VtEncoder::config() const { return p->cfg; }
CVPixelBufferPoolRef VtEncoder::pool() const
{
	if (not p->session)
		return nullptr;
	if (CVPixelBufferPoolRef vt_pool = VTCompressionSessionGetPixelBufferPool(p->session))
		return vt_pool;
	if (not p->lazy_pool)
	{
		int32_t pixfmt = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
		CFNumberRef pf = CFNumberCreate(nullptr, kCFNumberSInt32Type, &pixfmt);
		CFNumberRef w = CFNumberCreate(nullptr, kCFNumberSInt32Type, &p->cfg.width);
		CFNumberRef h = CFNumberCreate(nullptr, kCFNumberSInt32Type, &p->cfg.height);
		CFDictionaryRef empty = CFDictionaryCreate(nullptr, nullptr, nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
		const void * keys[] = {kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey, kCVPixelBufferHeightKey,
		                       kCVPixelBufferIOSurfacePropertiesKey, kCVPixelBufferMetalCompatibilityKey};
		const void * values[] = {pf, w, h, empty, kCFBooleanTrue};
		CFDictionaryRef attrs = CFDictionaryCreate(nullptr, keys, values, 5, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
		CVPixelBufferPoolCreate(nullptr, nullptr, attrs, &p->lazy_pool);
		CFRelease(attrs);
		CFRelease(empty);
		CFRelease(h);
		CFRelease(w);
		CFRelease(pf);
	}
	return p->lazy_pool;
}
uint64_t VtEncoder::stalls() const { return p->n_stalls; }
void VtEncoder::test_delay_outputs(int frames, uint32_t ms)
{
	p->delay_ms = ms;
	p->delay_frames = frames;
}

EncodedFrame VtEncoder::test_convert_sample(EncoderConfig::Codec codec, BitstreamFormat fmt, CMSampleBufferRef sample)
{
	impl::Pending pending;
	if (sample)
		pending.convert(codec, fmt, sample);
	if (pending.status != noErr)
		throw std::runtime_error("convert failed: " + std::to_string(pending.status));
	return std::move(pending.out);
}
} // namespace vrhost
