// SPDX-License-Identifier: GPL-3.0-or-later
// Opt-in M2 GPU contention benchmark: Wave 2 (eager compose + 1-deep latest-wins sink) vs synchronous compose,
// compose-when-encoder-idle, and AdaptiveRelease superseded-aware backoff under a synthetic GPU-bound Metal producer
// (fragment + compute passes sharing the GPU with EyeCompositor and dual-eye HEVC VideoToolbox encoding).
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>

#include "compositor/eye_compositor.h"
#include "compositor/vrlink_server.h"
#include "encoder/vt_encoder.h"
#include "pipeline/vr_pipeline.h"
#include "session/clock.h"
#include "session/frames_in_flight.h"
#include "session/vr_session.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <exception>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

using namespace vrhost;

namespace
{
constexpr ns kMs = 1'000'000;

const char * kProducerMsl = R"MSL(
#include <metal_stdlib>
using namespace metal;

struct VSOut {
	float4 pos [[position]];
	float2 uv;
};

struct FragArgs {
	uint frame;
	uint iters;
	float eye;
};

vertex VSOut prod_vs(uint vid [[vertex_id]]) {
	float2 pos[3] = { float2(-1.0f, -1.0f), float2(3.0f, -1.0f), float2(-1.0f, 3.0f) };
	VSOut o;
	o.pos = float4(pos[vid], 0.0f, 1.0f);
	o.uv = pos[vid] * 0.5f + 0.5f;
	return o;
}

fragment float4 prod_fs(VSOut in [[stage_in]],
                        texture2d<float, access::sample> noise_tex [[texture(0)]],
                        constant FragArgs &args [[buffer(0)]]) {
	constexpr sampler s(coord::normalized, address::repeat, filter::linear);
	float2 uv = in.uv;
	float acc = 0.0f;
	float ph = float(args.frame & 255u) * 0.0245437f + args.eye * 1.1f;
	for (uint i = 0; i < args.iters; ++i) {
		float2 suv = uv + float2(sin(ph + float(i) * 0.13f), cos(ph + float(i) * 0.17f)) * 0.08f;
		float3 c = noise_tex.sample(s, suv).rgb;
		acc += sin(c.r * 6.2831f + ph) * cos(c.g * 6.2831f - ph) + c.b * 0.5f;
		uv = fract(uv * 1.07f + c.rg * 0.03f);
	}
	float v = 0.25f + 0.25f * sin(acc * 0.1f + in.uv.x * 4.0f);
	return args.eye > 0.5f ? float4(0.08f, 0.45f + v * 0.2f, 0.12f, 1.0f)
	                       : float4(0.45f + v * 0.2f, 0.08f, 0.12f, 1.0f);
}

kernel void prod_cs(texture2d<float, access::read_write> tex [[texture(0)]],
                    device float *scratch [[buffer(0)]],
                    constant FragArgs &args [[buffer(1)]],
                    uint2 gid [[thread_position_in_grid]]) {
	uint w = tex.get_width(), h = tex.get_height();
	if (gid.x >= w || gid.y >= h)
		return;
	float x = float((gid.x ^ gid.y) & 255u) * 0.01f + float(args.frame & 31u);
	for (uint i = 0; i < 8; ++i)
		x = fma(x, 0.9993f, 0.125f);
	if (gid.y < 16 && gid.x < 256) {
		float4 bitc = ((args.frame >> (gid.x / 16u)) & 1u) ? float4(1.0f) : float4(0.0f, 0.0f, 0.0f, 1.0f);
		tex.write(bitc, gid);
	} else if ((gid.x & 3u) == 0u && (gid.y & 3u) == 0u) {
		float4 px = tex.read(gid);
		px.b = clamp(px.b + x * 1e-4f, 0.0f, 1.0f);
		tex.write(px, gid);
		scratch[(gid.y * w + gid.x) & 65535u] = x;
	}
}
)MSL";

struct FragArgs
{
	uint32_t frame;
	uint32_t iters;
	float eye;
};

struct GpuProducer
{
	static constexpr int kRing = 8;
	id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
	id<MTLCommandQueue> q = [dev newCommandQueue];
	id<MTLRenderPipelineState> frag_pso;
	id<MTLComputePipelineState> comp_pso;
	id<MTLTexture> noise_tex;
	id<MTLBuffer> scratch;
	IOSurfaceRef surf[kRing][2]{};
	id<MTLTexture> tex[kRing][2]{};
	id<MTLTexture> render_tex[kRing][2]{};
	uint32_t w, h;
	uint32_t frag_iters = 24;

	GpuProducer(uint32_t w, uint32_t h) : w(w), h(h)
	{
		if (!dev || !q)
			throw std::runtime_error("no Metal device");
		NSError * err = nil;
		id<MTLLibrary> lib = [dev newLibraryWithSource:@(kProducerMsl) options:nil error:&err];
		if (!lib)
			throw std::runtime_error(err ? err.localizedDescription.UTF8String : "producer MSL compile failed");
		MTLRenderPipelineDescriptor * rp = [MTLRenderPipelineDescriptor new];
		rp.vertexFunction = [lib newFunctionWithName:@"prod_vs"];
		rp.fragmentFunction = [lib newFunctionWithName:@"prod_fs"];
		rp.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
		frag_pso = [dev newRenderPipelineStateWithDescriptor:rp error:&err];
		comp_pso = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"prod_cs"] error:&err];
		if (!frag_pso || !comp_pso)
			throw std::runtime_error("producer pipeline creation failed");

		MTLTextureDescriptor * nd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
		                                                                               width:256
		                                                                              height:256
		                                                                           mipmapped:NO];
		noise_tex = [dev newTextureWithDescriptor:nd];
		std::vector<uint8_t> noise(256 * 256 * 4);
		uint32_t rng = 0x12345678u;
		for (auto & b: noise)
		{
			rng = rng * 1664525u + 1013904223u;
			b = uint8_t(rng >> 24);
		}
		[noise_tex replaceRegion:MTLRegionMake2D(0, 0, 256, 256) mipmapLevel:0 withBytes:noise.data() bytesPerRow:256 * 4];
		scratch = [dev newBufferWithLength:65536 * sizeof(float) options:MTLResourceStorageModePrivate];

		NSDictionary * props = @{
			(id)kIOSurfaceWidth: @(w),
			(id)kIOSurfaceHeight: @(h),
			(id)kIOSurfaceBytesPerElement: @4,
			(id)kIOSurfacePixelFormat: @(uint32_t('BGRA')),
		};
		MTLTextureDescriptor * td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
		                                                                               width:w
		                                                                              height:h
		                                                                           mipmapped:NO];
		td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite |
		           MTLTextureUsagePixelFormatView;
		for (int i = 0; i < kRing; ++i)
		{
			for (int e = 0; e < 2; ++e)
			{
				surf[i][e] = IOSurfaceCreate((__bridge CFDictionaryRef)props);
				tex[i][e] = [dev newTextureWithDescriptor:td iosurface:surf[i][e] plane:0];
				render_tex[i][e] = [tex[i][e] newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB];
			}
		}
	}

	~GpuProducer()
	{
		for (auto & r: surf)
			for (auto & s: r)
				if (s)
					CFRelease(s);
	}

	id<MTLCommandBuffer> render(uint32_t slot, uint32_t frame)
	{
		id<MTLCommandBuffer> cb = [q commandBuffer];
		for (uint32_t e = 0; e < 2; ++e)
		{
			MTLRenderPassDescriptor * rpd = [MTLRenderPassDescriptor renderPassDescriptor];
			rpd.colorAttachments[0].texture = render_tex[slot][e];
			rpd.colorAttachments[0].loadAction = MTLLoadActionDontCare;
			rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
			id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rpd];
			[re setRenderPipelineState:frag_pso];
			[re setFragmentTexture:noise_tex atIndex:0];
			FragArgs fa{frame, frag_iters, float(e)};
			[re setFragmentBytes:&fa length:sizeof fa atIndex:0];
			[re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			[re endEncoding];

			id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
			[ce setComputePipelineState:comp_pso];
			[ce setTexture:tex[slot][e] atIndex:0];
			[ce setBuffer:scratch offset:0 atIndex:0];
			[ce setBytes:&fa length:sizeof fa atIndex:1];
			[ce dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
			[ce endEncoding];
		}
		[cb commit];
		return cb;
	}

	double measure_gpu_ms(int count = 5)
	{
		std::vector<double> ms;
		for (int i = 0; i < count; ++i)
		{
			id<MTLCommandBuffer> cb = render(0, uint32_t(i + 1));
			[cb waitUntilCompleted];
			ms.push_back((cb.GPUEndTime - cb.GPUStartTime) * 1e3);
		}
		std::sort(ms.begin(), ms.end());
		return ms[ms.size() / 2];
	}

	double calibrate(double target_gpu_ms)
	{
		measure_gpu_ms(2);
		for (int k = 0; k < 6; ++k)
		{
			double cur = std::max(measure_gpu_ms(5), 0.1);
			double ratio = target_gpu_ms / cur;
			if (ratio > 0.90 && ratio < 1.10)
				break;
			frag_iters = uint32_t(std::clamp(frag_iters * ratio, 1.0, 2000.0));
		}
		return measure_gpu_ms(7);
	}
};

// Minimal VrSession running dual-eye concurrent VideoToolbox HEVC encoding (exact WivrnSession::submit model).
class BenchEncodeSession final : public VrSession
{
public:
	BenchEncodeSession(uint32_t w, uint32_t h, float fps, uint32_t bitrate_bps = 50'000'000)
	{
		for (int e = 0; e < 2; ++e)
		{
			encoders[e] = std::make_unique<VtEncoder>(EncoderConfig{
			        .codec = EncoderConfig::Codec::hevc,
			        .width = w,
			        .height = h,
			        .fps = fps,
			        .bitrate_bps = bitrate_bps / 2,
			        .low_latency_rc = true,
			});
		}
	}
	void start(SessionListener *) override {}
	void stop() override {}
	bool connected() const override { return true; }
	std::optional<HeadsetInfo> headset() const override { return std::nullopt; }
	FrameTiming next_frame_timing() override { return {}; }
	bool views_at(ns, std::array<Pose, 2> &, std::array<Fov, 2> &) override { return false; }
	std::optional<TrackedPose> pose_at(Device, ns) override { return std::nullopt; }
	void haptics(Device, float, float, float) override {}
	void request_idr() override {}
	void send_audio(std::span<const int16_t>) override {}
	void set_microphone(bool) override {}

	void submit(const Frame & f) override
	{
		ns t0 = now_ns();
		std::array<CVPixelBufferRef, 2> buf{};
		for (int e = 0; e < 2; ++e)
			if (f.eye[e].surface)
				CVPixelBufferCreateWithIOSurface(nullptr, f.eye[e].surface, nullptr, &buf[e]);
		std::exception_ptr err;
		std::thread right([&] {
			try
			{
				if (buf[1])
					(void)encoders[1]->encode(buf[1], f.display_time, false);
			}
			catch (...)
			{
				err = std::current_exception();
			}
		});
		try
		{
			if (buf[0])
				(void)encoders[0]->encode(buf[0], f.display_time, false);
		}
		catch (...)
		{
			right.join();
			for (auto b: buf)
				if (b)
					CVPixelBufferRelease(b);
			throw;
		}
		right.join();
		for (auto b: buf)
			if (b)
				CVPixelBufferRelease(b);
		if (err)
			std::rethrow_exception(err);
		last_enc_ns = now_ns() - t0;
	}

	int64_t last_encode_ns() const { return last_enc_ns; }

private:
	std::unique_ptr<VtEncoder> encoders[2];
	std::atomic<int64_t> last_enc_ns{0};
};

enum class Mode
{
	wave2_eager,  // bd72123: composes every frame eagerly on link thread, supersedes in SessionEncoderSink
	sync_compose, // pre-Wave-2: 1-deep uncomposed mailbox, composes only right before encoding on worker
	idle_gated,   // async sink: skips compose whenever encoder already has work in-flight (compose-when-encoder-idle)
	paced_auto,   // bd72123 + Task 2: FramesInFlight superseded-aware backoff + encoded() feedback
};

const char * mode_name(Mode m)
{
	switch (m)
	{
		case Mode::wave2_eager:
			return "wave2_eager";
		case Mode::sync_compose:
			return "sync_compose";
		case Mode::idle_gated:
			return "idle_gated";
		case Mode::paced_auto:
			return "paced_auto";
	}
	return "";
}

struct RoundStats
{
	double prod_fps = 0;
	double enc_fps = 0;
	int produced = 0;
	int composed = 0;
	int encoded = 0;
	int superseded = 0;
	int skipped_pre_comp = 0;
	double prod_gpu_p50 = 0;
	double prod_gpu_p95 = 0;
	double prod_gpu_p99 = 0;
	double comp_gpu_p50 = 0;
	double wasted_comp_gpu_ms = 0;
	double enc_p50 = 0;
	double pose_to_enc_p50 = 0;
	double pose_to_enc_p95 = 0;
	double pose_to_enc_p99 = 0;
};

double pct_val(std::vector<double> v, double q)
{
	if (v.empty())
		return 0;
	std::sort(v.begin(), v.end());
	return v[std::min(v.size() - 1, size_t(q * (v.size() - 1) + 0.5))];
}

// Synchronous/pre-compose mailbox: holds at most 1 uncomposed LinkFrame (retaining its IOSurfaces) and
// runs EyeCompositor::compose() + BenchEncodeSession::submit() together on the worker thread so no compose is wasted.
class SyncComposeWorker
{
public:
	SyncComposeWorker(uint32_t out_w, uint32_t out_h, CompositorOptions opt, BenchEncodeSession & session,
	                  std::function<void(const LinkFrame &, int64_t sent, int64_t comp_gpu_ns, int64_t enc_ns)> on_sent) :
	        comp(out_w, out_h, opt), session(session), on_sent(std::move(on_sent))
	{
		NSDictionary * attrs = @{
			(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
			(id)kCVPixelBufferWidthKey: @(out_w),
			(id)kCVPixelBufferHeightKey: @(out_h),
			(id)kCVPixelBufferIOSurfacePropertiesKey: @{},
			(id)kCVPixelBufferMetalCompatibilityKey: @YES,
		};
		if (CVPixelBufferPoolCreate(nullptr, nullptr, (__bridge CFDictionaryRef)attrs, &pool) != kCVReturnSuccess)
			throw std::runtime_error("pool failed");
		worker = std::thread([this] { run(); });
	}

	~SyncComposeWorker()
	{
		{
			std::lock_guard l(m);
			stop = true;
		}
		cv.notify_all();
		if (worker.joinable())
			worker.join();
		release_surfaces(queued);
		CVPixelBufferPoolRelease(pool);
	}

	void push(const LinkFrame & lf)
	{
		LinkFrame copy = lf;
		for (auto & e: copy.eye)
			if (e.surface)
				CFRetain(e.surface);
		std::lock_guard l(m);
		if (has_job)
		{
			release_surfaces(queued);
			skipped++;
		}
		queued = copy;
		has_job = true;
		cv.notify_all();
	}

private:
	static void release_surfaces(LinkFrame & lf)
	{
		for (auto & e: lf.eye)
		{
			if (e.surface)
				CFRelease(e.surface);
			e.surface = nullptr;
		}
	}

	void run()
	{
		for (;;)
		{
			LinkFrame lf{};
			{
				std::unique_lock l(m);
				cv.wait(l, [&] { return stop || has_job; });
				if (stop)
					return;
				lf = queued;
				queued = LinkFrame{};
				has_job = false;
			}
			@autoreleasepool
			{
				CVPixelBufferRef out[2]{};
				for (int e = 0; e < 2; ++e)
					CVPixelBufferPoolCreatePixelBuffer(nullptr, pool, &out[e]);
				FoveationParams params[2];
				float eye_x[2];
				CompositorBridge::eye_offsets(lf, eye_x);
				bool ok = out[0] && out[1] && comp.compose(lf.eye, lf.fov, eye_x, out, params);
				int64_t comp_gpu = comp.last_gpu_ns();
				release_surfaces(lf);
				if (ok)
				{
					Frame f;
					f.frame_id = lf.frame_id;
					f.display_time = lf.display_time;
					for (int e = 0; e < 2; ++e)
					{
						f.pose[e].orientation = {lf.pose[e][0], lf.pose[e][1], lf.pose[e][2], lf.pose[e][3]};
						f.pose[e].position = {lf.pose[e][4], lf.pose[e][5], lf.pose[e][6]};
						f.fov[e] = {lf.fov[e].left, lf.fov[e].right, lf.fov[e].up, lf.fov[e].down};
						f.eye[e].surface = CVPixelBufferGetIOSurface(out[e]);
						f.foveation[e] = {params[e].x, params[e].y};
					}
					session.submit(f);
					if (on_sent)
						on_sent(lf, now_ns(), comp_gpu, session.last_encode_ns());
				}
				for (auto b: out)
					if (b)
						CVPixelBufferRelease(b);
			}
		}
	}

	EyeCompositor comp;
	BenchEncodeSession & session;
	std::function<void(const LinkFrame &, int64_t, int64_t, int64_t)> on_sent;
	CVPixelBufferPoolRef pool = nullptr;
	std::mutex m;
	std::condition_variable cv;
	LinkFrame queued{};
	bool has_job = false, stop = false;
	std::atomic<int> skipped{0};
	std::thread worker;
};

struct Config
{
	uint32_t src_w = 1836, src_h = 1924;
	uint32_t out_w = 1836, out_h = 1924;
	double prod_gpu_ms = 12.0;
	double prod_cpu_ms = 2.0;
	float refresh_hz = 72.0f;
	float sharpness = 0.5f;
	uint32_t upscale_w = 0, upscale_h = 0;
	int rounds = 5;
	int warmup_encoded = 20;
	int measure_encoded = 80;
	int cooldown_ms = 500;
};

RoundStats run_mode(Mode mode, GpuProducer & prod, const Config & cfg)
{
	const ns period = ns(1e9 / cfg.refresh_hz);
	const ns cpu_ns = ns(cfg.prod_cpu_ms * 1e6);
	CompositorOptions opt{};
	opt.sharpness = cfg.sharpness;
	opt.upscale_w = cfg.upscale_w;
	opt.upscale_h = cfg.upscale_h;

	BenchEncodeSession session(cfg.out_w, cfg.out_h, cfg.refresh_hz);
	FramesInFlight in_flight(FramesInFlight::adaptive);

	std::mutex stat_m;
	std::condition_variable done_cv;
	std::vector<double> prod_gpu_ms, comp_gpu_ms, enc_ms, pose_to_enc_ms;
	int encoded_total = 0;
	bool measuring = false, done_measuring = false;
	std::atomic<bool> done_flag{false};
	std::atomic<int> composed_total{0}, encoded_atomic{0};
	ns measure_start_ns = 0, measure_end_ns = 0;
	int measure_produced = 0, measure_composed = 0, measure_skipped = 0;
	uint64_t sup_at_start = 0, sup_at_end = 0;
	int64_t measure_wasted_ns = 0;
	const int target_total = cfg.warmup_encoded + cfg.measure_encoded;

	struct PoseEntry
	{
		uint64_t id = 0;
		ns pose_t = 0;
	};
	std::array<PoseEntry, 256> pose_ring{};

	std::atomic<uint64_t> sink_superseded{0};
	auto record_sent = [&](const LinkFrame & lf, int64_t sent_t, int64_t override_comp_gpu, int64_t enc_dur) {
		if (mode == Mode::paced_auto)
			in_flight.encoded(sent_t, enc_dur);
		std::lock_guard l(stat_m);
		int n = ++encoded_total;
		encoded_atomic = n;
		if (n == cfg.warmup_encoded)
		{
			measuring = true;
			measure_start_ns = sent_t;
			measure_produced = 0;
			measure_composed = 0;
			measure_skipped = 0;
			measure_wasted_ns = 0;
			sup_at_start = sink_superseded.load();
			prod_gpu_ms.clear();
			comp_gpu_ms.clear();
			enc_ms.clear();
			pose_to_enc_ms.clear();
		}
		else if (measuring && !done_measuring)
		{
			if (override_comp_gpu >= 0)
				comp_gpu_ms.push_back(override_comp_gpu / 1e6);
			enc_ms.push_back(enc_dur / 1e6);
			const auto & pe = pose_ring[lf.frame_id % pose_ring.size()];
			if (pe.id == lf.frame_id && pe.pose_t > 0)
				pose_to_enc_ms.push_back((sent_t - pe.pose_t) / 1e6);
			if (n >= target_total)
			{
				done_measuring = true;
				done_flag = true;
				measure_end_ns = sent_t;
				sup_at_end = sink_superseded.load();
				done_cv.notify_all();
			}
		}
	};

	std::unique_ptr<SessionEncoderSink> sink;
	std::unique_ptr<CompositorBridge> bridge;
	std::unique_ptr<SyncComposeWorker> sync_worker;

	if (mode == Mode::sync_compose)
	{
		sync_worker = std::make_unique<SyncComposeWorker>(
		        cfg.out_w, cfg.out_h, opt, session,
		        [&](const LinkFrame & lf, int64_t sent_t, int64_t cg, int64_t enc_dur) {
			        record_sent(lf, sent_t, cg, enc_dur);
		        });
	}
	else
	{
		sink = std::make_unique<SessionEncoderSink>(
		        session, cfg.out_w, cfg.out_h,
		        [&](const LinkFrame & lf, int64_t sent_t) { record_sent(lf, sent_t, -1, session.last_encode_ns()); },
		        &sink_superseded);
		bridge = std::make_unique<CompositorBridge>(cfg.out_w, cfg.out_h, *sink, opt);
	}

	struct CopyJob
	{
		uint64_t frame_id = 0;
		uint32_t slot = 0;
		ns pose_t = 0;
		ns submit_t = 0;
		id<MTLCommandBuffer> cb = nil;
	};
	std::mutex copy_m;
	std::condition_variable copy_cv;
	std::deque<CopyJob> copy_q;
	std::atomic<bool> stop{false};

	std::thread exporter([&] {
		uint64_t last_sup_seen = 0;
		int64_t queued_comp_gpu_ns = 0;
		for (;;)
		{
			@autoreleasepool
			{
				CopyJob j;
				{
					std::unique_lock l(copy_m);
					copy_cv.wait(l, [&] { return stop || !copy_q.empty(); });
					if (stop && copy_q.empty())
						return;
					j = copy_q.front();
					copy_q.pop_front();
				}
				copy_cv.notify_all();
				[j.cb waitUntilCompleted];
				ns copied_t = now_ns();
				double gpu_ms = (j.cb.GPUEndTime - j.cb.GPUStartTime) * 1e3;
				in_flight.ready(j.frame_id, copied_t, j.submit_t, copied_t);
				{
					std::lock_guard l(stat_m);
					if (measuring && !done_measuring)
						prod_gpu_ms.push_back(gpu_ms);
				}

				LinkFrame lf{};
				lf.frame_id = j.frame_id;
				lf.display_time = copied_t + 30 * kMs;
				lf.app_submit_time = j.submit_t;
				lf.ready_time = copied_t;
				lf.received_time = copied_t;
				for (int e = 0; e < 2; ++e)
				{
					lf.eye[e] = EyeSource{prod.surf[j.slot][e], uint32_t(MTLPixelFormatBGRA8Unorm_sRGB), true, 0, 0,
					                      cfg.src_w, cfg.src_h, false};
					lf.fov[e] = e == 0 ? EyeFov{-0.94f, 0.70f, 0.77f, -0.96f} : EyeFov{-0.70f, 0.94f, 0.77f, -0.96f};
					lf.pose[e][3] = 1.0f;
					lf.pose[e][4] = e ? 0.032f : -0.032f;
				}

				int in_sink = composed_total.load() - encoded_atomic.load() - int(sink_superseded.load());
				if (mode == Mode::sync_compose)
				{
					composed_total++;
					{
						std::lock_guard l(stat_m);
						if (measuring && !done_measuring)
							measure_composed++;
					}
					sync_worker->push(lf);
				}
				else if (mode == Mode::idle_gated && in_sink > 0)
				{
					std::lock_guard l(stat_m);
					if (measuring && !done_measuring)
						measure_skipped++;
				}
				else
				{
					(*bridge)(lf);
					int64_t cg = bridge->last_timing().compose_gpu_ns;
					composed_total++;
					uint64_t cur_sup = sink_superseded.load();
					int64_t superseded_cg = (cur_sup > last_sup_seen) ? queued_comp_gpu_ns : 0;
					last_sup_seen = cur_sup;
					queued_comp_gpu_ns = cg;
					{
						std::lock_guard l(stat_m);
						if (measuring && !done_measuring)
						{
							measure_composed++;
							comp_gpu_ms.push_back(cg / 1e6);
							measure_wasted_ns += superseded_cg;
						}
					}
					if (mode == Mode::paced_auto)
						in_flight.report_superseded(cur_sup, now_ns());
				}
			}
		}
	});

	std::thread producer([&] {
		ns next_tick = 0;
		uint64_t frame_id = 0, issued = 0;
		id<MTLCommandBuffer> prev_cb = nil;
		while (!stop && !done_flag)
		{
			@autoreleasepool
			{
				if (issued > 0)
					in_flight.wait(issued, period, now_ns());
				ns now = now_ns();
				if (next_tick == 0 || now - next_tick > period)
					next_tick = now;
				if (next_tick > now)
					std::this_thread::sleep_for(std::chrono::nanoseconds(next_tick - now));
				ns rel_t = now_ns();
				next_tick += period;

				frame_id++;
				issued = frame_id;
				in_flight.released(frame_id, rel_t);
				{
					std::lock_guard l(stat_m);
					pose_ring[frame_id % pose_ring.size()] = {frame_id, rel_t};
					if (measuring && !done_measuring)
						measure_produced++;
				}

				if (cpu_ns > 0)
					std::this_thread::sleep_for(std::chrono::nanoseconds(cpu_ns));
				ns submit_t = now_ns();
				{
					std::unique_lock l(copy_m);
					copy_cv.wait(l, [&] { return stop || copy_q.size() < size_t(GpuProducer::kRing - 3); });
					if (stop)
						break;
				}
				uint32_t slot = uint32_t(frame_id % GpuProducer::kRing);
				id<MTLCommandBuffer> cb = prod.render(slot, uint32_t(frame_id));
				{
					std::lock_guard l(copy_m);
					copy_q.push_back({frame_id, slot, rel_t, submit_t, cb});
				}
				copy_cv.notify_one();

				if (prev_cb)
					[prev_cb waitUntilCompleted];
				prev_cb = cb;
			}
		}
		@autoreleasepool
		{
			if (prev_cb)
				[prev_cb waitUntilCompleted];
		}
	});

	bool finished = false;
	{
		std::unique_lock l(stat_m);
		finished = done_cv.wait_for(l, std::chrono::seconds(60), [&] { return done_measuring; });
	}
	stop = true;
	in_flight.shutdown();
	copy_cv.notify_all();
	producer.join();
	exporter.join();

	if (!finished)
	{
		fprintf(stderr, "bench_pacer_gpu: %s timed out waiting for %d encoded frames\n", mode_name(mode), target_total);
		std::exit(1);
	}
	if (sink && sink->failed())
	{
		fprintf(stderr, "bench_pacer_gpu: %s encoder sink failed\n", mode_name(mode));
		std::exit(1);
	}

	RoundStats r;
	std::lock_guard l(stat_m);
	double secs = (measure_end_ns > measure_start_ns) ? (measure_end_ns - measure_start_ns) / 1e9 : 0.0;
	r.produced = measure_produced;
	r.composed = (mode == Mode::sync_compose) ? cfg.measure_encoded : measure_composed;
	r.encoded = cfg.measure_encoded;
	r.superseded = int(sup_at_end - sup_at_start);
	r.skipped_pre_comp = measure_skipped;
	if (secs > 0)
	{
		r.prod_fps = r.produced / secs;
		r.enc_fps = r.encoded / secs;
	}
	r.prod_gpu_p50 = pct_val(prod_gpu_ms, 0.50);
	r.prod_gpu_p95 = pct_val(prod_gpu_ms, 0.95);
	r.prod_gpu_p99 = pct_val(prod_gpu_ms, 0.99);
	r.comp_gpu_p50 = pct_val(comp_gpu_ms, 0.50);
	r.wasted_comp_gpu_ms = measure_wasted_ns / 1e6;
	r.enc_p50 = pct_val(enc_ms, 0.50);
	r.pose_to_enc_p50 = pct_val(pose_to_enc_ms, 0.50);
	r.pose_to_enc_p95 = pct_val(pose_to_enc_ms, 0.95);
	r.pose_to_enc_p99 = pct_val(pose_to_enc_ms, 0.99);
	return r;
}

double median(std::vector<double> v)
{
	return pct_val(std::move(v), 0.50);
}
} // namespace

int main(int argc, char ** argv)
{
	@autoreleasepool
	{
		Config cfg;
		for (int i = 1; i < argc; ++i)
		{
			if (!strcmp(argv[i], "--gpu-ms") && i + 1 < argc)
				cfg.prod_gpu_ms = atof(argv[++i]);
			else if (!strcmp(argv[i], "--cpu-ms") && i + 1 < argc)
				cfg.prod_cpu_ms = atof(argv[++i]);
			else if (!strcmp(argv[i], "--rounds") && i + 1 < argc)
				cfg.rounds = atoi(argv[++i]);
			else if (!strcmp(argv[i], "--frames") && i + 1 < argc)
				cfg.measure_encoded = atoi(argv[++i]);
			else if (!strcmp(argv[i], "--warmup") && i + 1 < argc)
				cfg.warmup_encoded = atoi(argv[++i]);
			else if (!strcmp(argv[i], "--sharpness") && i + 1 < argc)
				cfg.sharpness = float(atof(argv[++i]));
			else if (!strcmp(argv[i], "--src") && i + 1 < argc)
				sscanf(argv[++i], "%ux%u", &cfg.src_w, &cfg.src_h);
			else if (!strcmp(argv[i], "--out") && i + 1 < argc)
				sscanf(argv[++i], "%ux%u", &cfg.out_w, &cfg.out_h);
			else if (!strcmp(argv[i], "--upscale") && i + 1 < argc)
				sscanf(argv[++i], "%ux%u", &cfg.upscale_w, &cfg.upscale_h);
			else if (!strcmp(argv[i], "--cooldown-ms") && i + 1 < argc)
				cfg.cooldown_ms = atoi(argv[++i]);
		}

		GpuProducer prod(cfg.src_w, cfg.src_h);
		double idle_gpu = prod.calibrate(cfg.prod_gpu_ms);
		printf("bench_pacer_gpu: src=%ux%u out=%ux%u upscale=%ux%u sharp=%.2f producer_idle_gpu=%.2f ms (frag_iters=%u) "
		       "cpu=%.1f ms rounds=%d measure=%d enc_frames\n",
		       cfg.src_w, cfg.src_h, cfg.out_w, cfg.out_h, cfg.upscale_w, cfg.upscale_h, cfg.sharpness, idle_gpu,
		       prod.frag_iters, cfg.prod_cpu_ms, cfg.rounds, cfg.measure_encoded);

		const std::array<Mode, 4> modes{Mode::wave2_eager, Mode::sync_compose, Mode::idle_gated, Mode::paced_auto};
		std::array<std::vector<RoundStats>, 4> all{};

		for (int r = 0; r < cfg.rounds; ++r)
		{
			printf("\n--- Round %d/%d ---\n", r + 1, cfg.rounds);
			for (int k = 0; k < 4; ++k)
			{
				int mi = (r % 2 == 0) ? ((r + k) % 4) : ((3 - k + r) % 4);
				if ((r > 0 || k > 0) && cfg.cooldown_ms > 0)
					std::this_thread::sleep_for(std::chrono::milliseconds(cfg.cooldown_ms));
				RoundStats s = run_mode(modes[mi], prod, cfg);
				all[mi].push_back(s);
				printf("%-13s | prod %5.1f fps | enc %5.1f fps | comp %3d sup %3d (waste %5.1f ms) | "
				       "prodGPU p50/p95/p99 %5.2f/%5.2f/%5.2f ms | compGPU %4.2f ms | enc %5.2f ms | pose->enc p50/p95/p99 %5.1f/%5.1f/%5.1f ms\n",
				       mode_name(modes[mi]), s.prod_fps, s.enc_fps, s.composed, s.superseded, s.wasted_comp_gpu_ms,
				       s.prod_gpu_p50, s.prod_gpu_p95, s.prod_gpu_p99, s.comp_gpu_p50, s.enc_p50, s.pose_to_enc_p50,
				       s.pose_to_enc_p95, s.pose_to_enc_p99);
				fflush(stdout);
			}
		}

		printf("\n=== %d-Round Medians (idle producer GPU = %.2f ms) ===\n", cfg.rounds, idle_gpu);
		for (int mi = 0; mi < 4; ++mi)
		{
			auto gather = [&](auto fn) {
				std::vector<double> v;
				for (const auto & s: all[mi])
					v.push_back(fn(s));
				return median(std::move(v));
			};
			printf("%-13s | prod %5.1f fps | enc %5.1f fps | sup %4.1f | waste %5.1f ms | "
			       "prodGPU p50/p95/p99 %5.2f/%5.2f/%5.2f ms | compGPU %4.2f ms | pose->enc p50/p95/p99 %5.1f/%5.1f/%5.1f ms\n",
			       mode_name(modes[mi]), gather([](const RoundStats & s) { return s.prod_fps; }),
			       gather([](const RoundStats & s) { return s.enc_fps; }),
			       gather([](const RoundStats & s) { return double(s.superseded); }),
			       gather([](const RoundStats & s) { return s.wasted_comp_gpu_ms; }),
			       gather([](const RoundStats & s) { return s.prod_gpu_p50; }),
			       gather([](const RoundStats & s) { return s.prod_gpu_p95; }),
			       gather([](const RoundStats & s) { return s.prod_gpu_p99; }),
			       gather([](const RoundStats & s) { return s.comp_gpu_p50; }),
			       gather([](const RoundStats & s) { return s.pose_to_enc_p50; }),
			       gather([](const RoundStats & s) { return s.pose_to_enc_p95; }),
			       gather([](const RoundStats & s) { return s.pose_to_enc_p99; }));
		}
		return 0;
	}
}
