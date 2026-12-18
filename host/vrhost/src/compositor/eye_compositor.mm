// SPDX-License-Identifier: GPL-3.0-or-later
// See eye_compositor.h. Built with -fobjc-arc.
#include "eye_compositor.h"

#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <condition_variable>
#include <cstring>
#include <mutex>
#include <simd/simd.h>
#include <stdexcept>
#include <utility>

namespace vrhost
{
namespace
{
// MSL port of WiVRn foveation.comp:
// - 2x2 chroma-quad per thread in both foveate and foveate_identity (zero threadgroup memory or barrier)
// - fp16 (half) color math + quad-averaged chroma (Cb/Cr computed once per 2x2 quad)
// - hardware _sRGB texture unit decodes sRGB -> linear for free when averaging/sharpening
// - raw non-sRGB view bypasses sRGB <-> linear roundtrip on 1:1 unsharpened pixels (zero OETF math)
// - branch-free minimax Estrin sRGB OETF in v^(1/4) (<= 0.0008 error in fp16, zero powr())
// - specialized foveate_identity fast path when 1:1 and unsharpened
// - constant-cache boundary tables + 16x8 threadgroup geometry
const char * kShader = R"MSL(
#include <metal_stdlib>
using namespace metal;

constant bool kSharpen [[function_constant(0)]];
constant bool kInputIsSrgb [[function_constant(1)]];

constant half3 y_w  = half3(0.2126h, 0.7152h, 0.0722h);
constant half3 cb_w = half3(-0.1146h, -0.3854h, 0.5h);
constant half3 cr_w = half3(0.5h, -0.4542h, -0.0458h);

#define MAX_SAMPLES 4

struct FoveateArgs {
	uint2 src_min;
	uint2 src_max;
	float sharpness;
	uint src_x;
	uint src_y;
	uint src_h;
	uint flip_y;
	uint eye_w;
	uint out_h;
	uint out_x_off;
};

// Branch-free minimax Estrin polynomial in v^(1/4) matching sRGB OETF to <= 0.0008 (0.20 / 255) in fp16.
static inline half3 to_srgb3(half3 v) {
	half3 vc = clamp(v, half3(0.0h), half3(1.0h));
	half3 s2 = sqrt(vc);
	half3 s1 = sqrt(s2);
	half3 lin = 12.92h * vc;
	half3 lo = fma(half3(0.25830078h), s1, half3(-0.07196045h));
	half3 hi = fma(half3(-0.13439941h), s1, half3(0.94775391h));
	half3 gam = fma(hi, s2, lo);
	return select(lin, gam, vc >= half3(0.0031308h));
}

constexpr sampler box_sampler(coord::pixel, address::clamp_to_edge, filter::linear);

static inline half3 eval_pixel(texture2d<half, access::sample> source,
                               texture2d<half, access::read> source_raw,
                               uint b0, uint b1, uint b2, uint b3,
                               int2 src_min, int2 src_max, float sharpness) {
	uint xmin = min(b0, b1), xmax = max(b0, b1);
	uint ymin = min(b2, b3), ymax = max(b2, b3);
	if (xmin == xmax) {
		uint x = clamp(xmin, uint(src_min.x), uint(src_max.x));
		xmin = x;
		xmax = x + 1u;
	}
	if (ymin == ymax) {
		uint y = clamp(ymin, uint(src_min.y), uint(src_max.y));
		ymin = y;
		ymax = y + 1u;
	}
	uint dx = xmax - xmin;
	uint dy = ymax - ymin;
	if (!kSharpen && kInputIsSrgb && dx == 1u && dy == 1u)
		return source_raw.read(uint2(xmin, ymin)).rgb;

	half3 colour = half3(0.0h);
	if (dx == 1u && dy == 1u) {
		colour = source.read(uint2(xmin, ymin)).rgb;
	} else if (dx <= MAX_SAMPLES && dy <= MAX_SAMPLES) {
		float x0 = float(xmin) + 0.5f * float(min(dx, 2u));
		float y0 = float(ymin) + 0.5f * float(min(dy, 2u));
		if (dx <= 2u && dy <= 2u) {
			colour = source.sample(box_sampler, float2(x0, y0)).rgb;
		} else if (dy <= 2u) {
			float x1 = float(xmin) + 2.0f + 0.5f * float(dx - 2u);
			half3 s0 = source.sample(box_sampler, float2(x0, y0)).rgb;
			half3 s1 = source.sample(box_sampler, float2(x1, y0)).rgb;
			colour = (dx == 4u) ? (s0 + s1) * 0.5h : fma(half3(2.0h), s0, s1) * half3(1.0h / 3.0h);
		} else if (dx <= 2u) {
			float y1 = float(ymin) + 2.0f + 0.5f * float(dy - 2u);
			half3 s0 = source.sample(box_sampler, float2(x0, y0)).rgb;
			half3 s1 = source.sample(box_sampler, float2(x0, y1)).rgb;
			colour = (dy == 4u) ? (s0 + s1) * 0.5h : fma(half3(2.0h), s0, s1) * half3(1.0h / 3.0h);
		} else {
			float x1 = float(xmin) + 2.0f + 0.5f * float(dx - 2u);
			float y1 = float(ymin) + 2.0f + 0.5f * float(dy - 2u);
			half3 s00 = source.sample(box_sampler, float2(x0, y0)).rgb;
			half3 s10 = source.sample(box_sampler, float2(x1, y0)).rgb;
			half3 s01 = source.sample(box_sampler, float2(x0, y1)).rgb;
			half3 s11 = source.sample(box_sampler, float2(x1, y1)).rgb;
			half wx1 = half(dx - 2u), wy1 = half(dy - 2u);
			half3 r0 = fma(half3(2.0h), s00, wx1 * s10);
			half3 r1 = fma(half3(2.0h), s01, wx1 * s11);
			colour = fma(half3(2.0h), r0, wy1 * r1) * (1.0h / half(dx * dy));
		}
	} else {
		uint xstep = max((dx + (MAX_SAMPLES - 1u)) >> 2, 1u);
		uint ystep = max((dy + (MAX_SAMPLES - 1u)) >> 2, 1u);
		uint count = 0u;
		for (uint y = ymin; y < ymax; y += ystep) {
			for (uint x = xmin; x < xmax; x += xstep) {
				colour += source.read(uint2(x, y)).rgb;
				++count;
			}
		}
		colour *= (1.0h / half(max(count, 1u)));
	}
	if (kSharpen) {
		int xm = int(xmin + xmax) >> 1;
		int ym = int(ymin + ymax) >> 1;
		half3 n = source.read(uint2(clamp(int2(int(xmin) - 1, ym), src_min, src_max))).rgb
		        + source.read(uint2(clamp(int2(int(xmax), ym), src_min, src_max))).rgb
		        + source.read(uint2(clamp(int2(xm, int(ymin) - 1), src_min, src_max))).rgb
		        + source.read(uint2(clamp(int2(xm, int(ymax)), src_min, src_max))).rgb;
		colour = fma(half(sharpness), fma(n, half3(-0.25h), colour), colour);
	}
	return to_srgb3(colour);
}

static inline void write_chroma(texture2d<half, access::write> chroma, uint2 gid, half3 rgb_sum) {
	if (gid.x < chroma.get_width() && gid.y < chroma.get_height()) {
		half2 cbcr = fma(half2(dot(cb_w, rgb_sum), dot(cr_w, rgb_sum)), half2(0.25h), half2(0.5h));
		chroma.write(half4(cbcr, 0.0h, 0.0h), gid);
	}
}

kernel void foveate(texture2d<half, access::sample> source [[texture(0)]],
                    texture2d<half, access::write> luma [[texture(1)]],
                    texture2d<half, access::write> chroma [[texture(2)]],
                    texture2d<half, access::read> source_raw [[texture(3)]],
                    constant uint *bx [[buffer(0)]],
                    constant uint *by [[buffer(1)]],
                    constant FoveateArgs &args [[buffer(2)]],
                    uint2 gid [[thread_position_in_grid]])
{
	uint lw = args.eye_w, lh = args.out_h;
	uint ix0 = gid.x * 2u, iy0 = gid.y * 2u;
	if (ix0 >= lw || iy0 >= lh)
		return;

	uint ox0 = args.out_x_off + ix0;
	uint2 cg = uint2((args.out_x_off >> 1u) + gid.x, gid.y);
	bool has_x1 = (ix0 + 1u) < lw;
	bool has_y1 = (iy0 + 1u) < lh;
	uint bx0 = bx[ix0], bx1 = bx[ix0 + 1u];
	uint bx2 = has_x1 ? bx[ix0 + 2u] : bx1;
	uint by0 = by[iy0], by1 = by[iy0 + 1u];
	uint by2 = has_y1 ? by[iy0 + 2u] : by1;
	if (!kSharpen && has_x1 && has_y1 &&
	    max(bx0, bx1) - min(bx0, bx1) == 1u && max(bx1, bx2) - min(bx1, bx2) == 1u &&
	    max(by0, by1) - min(by0, by1) == 1u && max(by1, by2) - min(by1, by2) == 1u) {
		uint x0 = min(bx0, bx1), x1 = min(bx1, bx2);
		uint y0 = min(by0, by1), y1 = min(by1, by2);
		half3 rgb00, rgb10, rgb01, rgb11;
		if (kInputIsSrgb) {
			rgb00 = source_raw.read(uint2(x0, y0)).rgb;
			rgb10 = source_raw.read(uint2(x1, y0)).rgb;
			rgb01 = source_raw.read(uint2(x0, y1)).rgb;
			rgb11 = source_raw.read(uint2(x1, y1)).rgb;
		} else {
			rgb00 = to_srgb3(source.read(uint2(x0, y0)).rgb);
			rgb10 = to_srgb3(source.read(uint2(x1, y0)).rgb);
			rgb01 = to_srgb3(source.read(uint2(x0, y1)).rgb);
			rgb11 = to_srgb3(source.read(uint2(x1, y1)).rgb);
		}
		luma.write(half4(dot(y_w, rgb00), 0.0h, 0.0h, 0.0h), uint2(ox0, iy0));
		luma.write(half4(dot(y_w, rgb10), 0.0h, 0.0h, 0.0h), uint2(ox0 + 1u, iy0));
		luma.write(half4(dot(y_w, rgb01), 0.0h, 0.0h, 0.0h), uint2(ox0, iy0 + 1u));
		luma.write(half4(dot(y_w, rgb11), 0.0h, 0.0h, 0.0h), uint2(ox0 + 1u, iy0 + 1u));
		write_chroma(chroma, cg, (rgb00 + rgb10) + (rgb01 + rgb11));
		return;
	}
	int2 src_min = int2(args.src_min);
	int2 src_max = int2(args.src_max);

	half3 rgb_sum = eval_pixel(source, source_raw, bx0, bx1, by0, by1, src_min, src_max, args.sharpness);
	luma.write(half4(dot(y_w, rgb_sum), 0.0h, 0.0h, 0.0h), uint2(ox0, iy0));

	if (has_x1) {
		half3 rgb = eval_pixel(source, source_raw, bx1, bx2, by0, by1, src_min, src_max, args.sharpness);
		luma.write(half4(dot(y_w, rgb), 0.0h, 0.0h, 0.0h), uint2(ox0 + 1u, iy0));
		rgb_sum += rgb;
	}
	if (has_y1) {
		half3 rgb = eval_pixel(source, source_raw, bx0, bx1, by1, by2, src_min, src_max, args.sharpness);
		luma.write(half4(dot(y_w, rgb), 0.0h, 0.0h, 0.0h), uint2(ox0, iy0 + 1u));
		rgb_sum += rgb;
	}
	if (has_x1 && has_y1) {
		half3 rgb = eval_pixel(source, source_raw, bx1, bx2, by1, by2, src_min, src_max, args.sharpness);
		luma.write(half4(dot(y_w, rgb), 0.0h, 0.0h, 0.0h), uint2(ox0 + 1u, iy0 + 1u));
		rgb_sum += rgb;
	}

	write_chroma(chroma, cg, rgb_sum);
}

kernel void foveate_identity(texture2d<half, access::read> source [[texture(0)]],
                             texture2d<half, access::write> luma [[texture(1)]],
                             texture2d<half, access::write> chroma [[texture(2)]],
                             constant FoveateArgs &args [[buffer(2)]],
                             uint2 gid [[thread_position_in_grid]])
{
	uint lw = args.eye_w, lh = args.out_h;
	uint ix0 = gid.x * 2u, iy0 = gid.y * 2u;
	if (ix0 >= lw || iy0 >= lh)
		return;

	uint ox0 = args.out_x_off + ix0;
	bool has_x1 = (ix0 + 1u) < lw;
	bool has_y1 = (iy0 + 1u) < lh;
	uint sx0 = args.src_x + ix0;
	uint sy0 = args.flip_y ? (args.src_y + args.src_h - 1u - iy0) : (args.src_y + iy0);
	uint sy1 = args.flip_y ? (sy0 - 1u) : (sy0 + 1u);

	half3 rgb_sum = source.read(uint2(sx0, sy0)).rgb;
	if (!kInputIsSrgb) rgb_sum = to_srgb3(rgb_sum);
	luma.write(half4(dot(y_w, rgb_sum), 0.0h, 0.0h, 0.0h), uint2(ox0, iy0));

	if (has_x1) {
		half3 rgb = source.read(uint2(sx0 + 1u, sy0)).rgb;
		if (!kInputIsSrgb) rgb = to_srgb3(rgb);
		luma.write(half4(dot(y_w, rgb), 0.0h, 0.0h, 0.0h), uint2(ox0 + 1u, iy0));
		rgb_sum += rgb;
	}
	if (has_y1) {
		half3 rgb = source.read(uint2(sx0, sy1)).rgb;
		if (!kInputIsSrgb) rgb = to_srgb3(rgb);
		luma.write(half4(dot(y_w, rgb), 0.0h, 0.0h, 0.0h), uint2(ox0, iy0 + 1u));
		rgb_sum += rgb;
	}
	if (has_x1 && has_y1) {
		half3 rgb = source.read(uint2(sx0 + 1u, sy1)).rgb;
		if (!kInputIsSrgb) rgb = to_srgb3(rgb);
		luma.write(half4(dot(y_w, rgb), 0.0h, 0.0h, 0.0h), uint2(ox0 + 1u, iy0 + 1u));
		rgb_sum += rgb;
	}

	write_chroma(chroma, uint2((args.out_x_off >> 1u) + gid.x, gid.y), rgb_sum);
}
)MSL";

struct FoveateArgs
{
	simd::uint2 src_min;
	simd::uint2 src_max;
	float sharpness;
	uint32_t src_x;
	uint32_t src_y;
	uint32_t src_h;
	uint32_t flip_y;
	uint32_t eye_w;
	uint32_t out_h;
	uint32_t out_x_off;
};

bool is_8bit_srgb(MTLPixelFormat f)
{
	return f == MTLPixelFormatRGBA8Unorm_sRGB || f == MTLPixelFormatBGRA8Unorm_sRGB;
}

bool is_8bit_rgba_bgra(MTLPixelFormat f)
{
	switch (f)
	{
		case MTLPixelFormatRGBA8Unorm:
		case MTLPixelFormatRGBA8Unorm_sRGB:
		case MTLPixelFormatBGRA8Unorm:
		case MTLPixelFormatBGRA8Unorm_sRGB:
			return true;
		default:
			return false;
	}
}

MTLPixelFormat raw_unorm_view(MTLPixelFormat f)
{
	switch (f)
	{
		case MTLPixelFormatRGBA8Unorm_sRGB:
			return MTLPixelFormatRGBA8Unorm;
		case MTLPixelFormatBGRA8Unorm_sRGB:
			return MTLPixelFormatBGRA8Unorm;
		default:
			return f;
	}
}

MTLPixelFormat srgb_view(MTLPixelFormat f)
{
	switch (f)
	{
		case MTLPixelFormatRGBA8Unorm:
			return MTLPixelFormatRGBA8Unorm_sRGB;
		case MTLPixelFormatBGRA8Unorm:
			return MTLPixelFormatBGRA8Unorm_sRGB;
		default:
			return f;
	}
}

constexpr size_t kBoundsRing = 8;
} // namespace

struct EyeCompositor::impl
{
	uint32_t out_w, out_h;
	id<MTLDevice> dev;
	id<MTLCommandQueue> queue;
	id<MTLComputePipelineState> pso[2], pso_identity[2];
	CVMetalTextureCacheRef cache = nullptr;
	std::array<id<MTLBuffer>, 2> bounds[kBoundsRing][2]; // [ring_slot][eye][x|y]

	struct Key
	{
		EyeFov fov;
		float eye_x;
		uint32_t x, y, w, h;
		bool flip;
		bool operator==(const Key &) const = default;
	} key[2]{};
	bool key_valid[2]{};
	std::shared_ptr<const FoveationParams> params[2];
	std::vector<uint32_t> cached_bx[2], cached_by[2];
	uint64_t key_gen[2]{};
	uint64_t bounds_gen[kBoundsRing][2]{};
	std::atomic<int64_t> gpu_ns{0};
	CompositorOptions opt;

	// Per-eye upscaling resources (independent formats/sizes supported cleanly without thrashing)
	id<MTLTexture> crop[2], up[2], up_raw[2];
	id<MTLFXSpatialScaler> fx[2];
	MPSImageBilinearScale * bilinear[2] = {nil, nil};
	MTLPixelFormat crop_fmt[2] = {MTLPixelFormatInvalid, MTLPixelFormatInvalid};
	MTLPixelFormat up_fmt[2] = {MTLPixelFormatInvalid, MTLPixelFormatInvalid};
	uint32_t crop_w[2]{}, crop_h[2]{};
	MTLTextureUsage crop_usage[2]{};
	bool metalfx_supported = false;
	std::atomic<const char *> used{""};

	std::mutex cache_mutex;
	struct InEntry
	{
		IOSurfaceID sid = 0;
		MTLPixelFormat fmt = MTLPixelFormatInvalid;
		uint32_t w = 0, h = 0;
		uint64_t stamp = 0;
		uint64_t frame = 0;
		id<MTLTexture> tex;
	};
	std::array<InEntry, 24> in_cache{};
	static constexpr uint64_t kInputIdleFrames = 16;
	static constexpr uint64_t kOutputIdleFrames = 32;
	uint64_t frames = 0;

	struct OutEntry
	{
		IOSurfaceID sid = 0;
		uint32_t w = 0, h = 0;
		uint64_t stamp = 0;
		uint64_t frame = 0;
		id<MTLTexture> luma;
		id<MTLTexture> chroma;
	};
	std::array<OutEntry, 8> out_cache{};
	uint64_t cache_stamp = 0;
	OutCacheStats out_stats;

	std::mutex inflight_mutex;
	std::condition_variable inflight_cv;
	size_t inflight_cbs = 0;

	struct SharedCompletion
	{
		impl * owner = nullptr;
		int slot = -1;
		CVPixelBufferRef out[2]{};
		CVMetalTextureRef planes[2][2]{};
		CVMetalTextureCacheRef tex_cache = nullptr;
		AsyncDone done;
		AsyncDoneFn done_fn = nullptr;
		void * done_ctx = nullptr;

		void release_resources()
		{
			bool flush = false;
			for (auto & ep: planes)
				for (auto & t: ep)
					if (t)
					{
						CFRelease(t);
						t = nullptr;
						flush = true;
					}
			if (flush && tex_cache)
				CVMetalTextureCacheFlush(tex_cache, 0);
			if (tex_cache)
			{
				CFRelease(tex_cache);
				tex_cache = nullptr;
			}
			for (auto & b: out)
				if (b)
				{
					CVPixelBufferRelease(b);
					b = nullptr;
				}
			done = {};
			done_fn = nullptr;
			done_ctx = nullptr;
			owner = nullptr;
		}

		~SharedCompletion() { release_resources(); }
	};
	static_assert(kBoundsRing <= 8);
	std::array<SharedCompletion, kBoundsRing> completion_pool{};
	uint8_t completion_in_use = 0;

	SharedCompletion * acquire_completion()
	{
		std::unique_lock l(inflight_mutex);
		inflight_cv.wait(l, [&] { return inflight_cbs < kBoundsRing && completion_in_use != 0xFF; });
		uint8_t free_mask = uint8_t(~completion_in_use);
		int slot = __builtin_ctz(free_mask);
		completion_in_use |= uint8_t(1u << slot);
		inflight_cbs++;
		auto * sc = &completion_pool[size_t(slot)];
		sc->owner = this;
		sc->slot = slot;
		return sc;
	}
	void release_completion(SharedCompletion * sc)
	{
		{
			std::lock_guard l(inflight_mutex);
			if (sc->slot >= 0)
				completion_in_use &= uint8_t(~(1u << sc->slot));
			sc->slot = -1;
			if (inflight_cbs > 0)
				inflight_cbs--;
		}
		inflight_cv.notify_all();
	}
	void wait_idle()
	{
		std::unique_lock l(inflight_mutex);
		inflight_cv.wait(l, [&] { return inflight_cbs == 0; });
	}

	void compose_async_impl(const EyeSource src_in[2], const EyeFov fov[2], const float eye_x[2],
	                        CVPixelBufferRef out[2], std::shared_ptr<const FoveationParams> params[2],
	                        const ComposeFence & fence, AsyncDone done, AsyncDoneFn done_fn, void * done_ctx);

	void drop_idle_entries_locked();
	void drop_idle_entries();
	id<MTLTexture> acquire_input_texture_locked(IOSurfaceRef surface, MTLPixelFormat fmt);
	id<MTLTexture> acquire_input_texture(IOSurfaceRef surface, MTLPixelFormat fmt);
	bool acquire_output_textures_locked(CVPixelBufferRef out, id<MTLTexture> __strong & luma,
	                                    id<MTLTexture> __strong & chroma, CVMetalTextureRef planes[2],
	                                    bool * fallback_out);
	bool acquire_output_textures(CVPixelBufferRef out, id<MTLTexture> __strong & luma, id<MTLTexture> __strong & chroma,
	                             CVMetalTextureRef planes[2]);
	bool prepare_upscale(int e, MTLPixelFormat fmt, uint32_t w, uint32_t h);
};

void EyeCompositor::impl::drop_idle_entries_locked()
{
	for (auto & e: in_cache)
		if (e.tex && frames - e.frame > kInputIdleFrames)
			e = InEntry{};
	if ((frames & 31u) == 0)
	{
		for (auto & e: out_cache)
			if (e.luma && frames - e.frame > kOutputIdleFrames)
				e = OutEntry{};
	}
}

void EyeCompositor::impl::drop_idle_entries()
{
	std::lock_guard l(cache_mutex);
	drop_idle_entries_locked();
}

id<MTLTexture> EyeCompositor::impl::acquire_input_texture_locked(IOSurfaceRef surface, MTLPixelFormat fmt)
{
	uint32_t sw = uint32_t(IOSurfaceGetWidth(surface));
	uint32_t sh = uint32_t(IOSurfaceGetHeight(surface));
	IOSurfaceID sid = IOSurfaceGetID(surface);
	if (sid != 0)
	{
		uint64_t stamp = ++cache_stamp;
		size_t lru = 0;
		for (size_t i = 0; i < in_cache.size(); i++)
		{
			auto & e = in_cache[i];
			if (e.sid == sid && e.fmt == fmt && e.w == sw && e.h == sh && e.tex)
			{
				e.stamp = stamp;
				e.frame = frames;
				return e.tex;
			}
			if (!e.tex || e.stamp < in_cache[lru].stamp)
				lru = i;
		}
		MTLTextureDescriptor * d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:sw height:sh mipmapped:NO];
		d.usage = MTLTextureUsageShaderRead;
		id<MTLTexture> tex = [dev newTextureWithDescriptor:d iosurface:surface plane:0];
		if (tex)
			in_cache[lru] = InEntry{sid, fmt, sw, sh, stamp, frames, tex};
		return tex;
	}
	MTLTextureDescriptor * d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:sw height:sh mipmapped:NO];
	d.usage = MTLTextureUsageShaderRead;
	return [dev newTextureWithDescriptor:d iosurface:surface plane:0];
}

id<MTLTexture> EyeCompositor::impl::acquire_input_texture(IOSurfaceRef surface, MTLPixelFormat fmt)
{
	IOSurfaceID sid = IOSurfaceGetID(surface);
	if (sid != 0)
	{
		std::lock_guard l(cache_mutex);
		return acquire_input_texture_locked(surface, fmt);
	}
	return acquire_input_texture_locked(surface, fmt);
}

bool EyeCompositor::impl::acquire_output_textures_locked(CVPixelBufferRef out, id<MTLTexture> __strong & luma,
                                                         id<MTLTexture> __strong & chroma, CVMetalTextureRef planes[2],
                                                         bool * fallback_out)
{
	if (fallback_out)
		*fallback_out = false;
	IOSurfaceRef os = CVPixelBufferGetIOSurface(out);
	IOSurfaceID sid = os ? IOSurfaceGetID(os) : 0;
	uint32_t lw = uint32_t(CVPixelBufferGetWidthOfPlane(out, 0));
	uint32_t lh = uint32_t(CVPixelBufferGetHeightOfPlane(out, 0));
	if (sid != 0)
	{
		uint64_t stamp = ++cache_stamp;
		size_t lru = 0;
		for (size_t i = 0; i < out_cache.size(); i++)
		{
			auto & e = out_cache[i];
			if (e.sid == sid && e.w == lw && e.h == lh && e.luma && e.chroma)
			{
				out_stats.hits++;
				e.stamp = stamp;
				e.frame = frames;
				luma = e.luma;
				chroma = e.chroma;
				return true;
			}
			if (!e.luma || e.stamp < out_cache[lru].stamp)
				lru = i;
		}
		out_stats.misses++;
		uint32_t cw = uint32_t(CVPixelBufferGetWidthOfPlane(out, 1));
		uint32_t ch = uint32_t(CVPixelBufferGetHeightOfPlane(out, 1));
		MTLTextureDescriptor * ld = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
		                                                                               width:lw height:lh mipmapped:NO];
		ld.usage = MTLTextureUsageShaderWrite;
		MTLTextureDescriptor * cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm
		                                                                               width:cw height:ch mipmapped:NO];
		cd.usage = MTLTextureUsageShaderWrite;
		id<MTLTexture> lt = [dev newTextureWithDescriptor:ld iosurface:os plane:0];
		id<MTLTexture> ct = [dev newTextureWithDescriptor:cd iosurface:os plane:1];
		if (lt && ct)
		{
			out_cache[lru] = OutEntry{sid, lw, lh, stamp, frames, lt, ct};
			luma = lt;
			chroma = ct;
			return true;
		}
	}
	else
	{
		out_stats.misses++;
	}
	if (fallback_out)
	{
		*fallback_out = true;
		return true;
	}
	for (int pl = 0; pl < 2; pl++)
	{
		if (CVMetalTextureCacheCreateTextureFromImage(nullptr, cache, out, nullptr,
		                                              pl ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm,
		                                              CVPixelBufferGetWidthOfPlane(out, pl),
		                                              CVPixelBufferGetHeightOfPlane(out, pl), pl, &planes[pl]) != kCVReturnSuccess)
			return false;
	}
	luma = CVMetalTextureGetTexture(planes[0]);
	chroma = CVMetalTextureGetTexture(planes[1]);
	return luma != nil && chroma != nil;
}

bool EyeCompositor::impl::acquire_output_textures(CVPixelBufferRef out, id<MTLTexture> __strong & luma,
                                                  id<MTLTexture> __strong & chroma, CVMetalTextureRef planes[2])
{
	bool need_fallback = false;
	bool res;
	{
		std::lock_guard l(cache_mutex);
		res = acquire_output_textures_locked(out, luma, chroma, planes, &need_fallback);
	}
	if (!res || !need_fallback)
		return res;
	for (int pl = 0; pl < 2; pl++)
	{
		if (CVMetalTextureCacheCreateTextureFromImage(nullptr, cache, out, nullptr,
		                                              pl ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm,
		                                              CVPixelBufferGetWidthOfPlane(out, pl),
		                                              CVPixelBufferGetHeightOfPlane(out, pl), pl, &planes[pl]) != kCVReturnSuccess)
			return false;
	}
	luma = CVMetalTextureGetTexture(planes[0]);
	chroma = CVMetalTextureGetTexture(planes[1]);
	return luma != nil && chroma != nil;
}

bool EyeCompositor::impl::prepare_upscale(int e, MTLPixelFormat fmt, uint32_t w, uint32_t h)
{
	if (up[e] && crop_fmt[e] == fmt && crop_w[e] == w && crop_h[e] == h)
		return true;
	wait_idle();
	fx[e] = nil;
	crop[e] = nil;
	up[e] = nil;
	up_raw[e] = nil;

	crop_usage[e] = MTLTextureUsageShaderRead;
	bool srgb_in = is_8bit_srgb(fmt);
	bool use_fx = opt.upscaler == CompositorOptions::Upscaler::metalfx && metalfx_supported;
	MTLPixelFormat out_fmt = (use_fx && srgb_in) ? fmt : MTLPixelFormatRGBA16Float;
	MTLTextureUsage up_usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
	if (!is_8bit_srgb(out_fmt))
		up_usage |= MTLTextureUsageShaderWrite;

	if (use_fx)
	{
		MTLFXSpatialScalerDescriptor * sd = [MTLFXSpatialScalerDescriptor new];
		sd.inputWidth = w;
		sd.inputHeight = h;
		sd.outputWidth = opt.upscale_w;
		sd.outputHeight = opt.upscale_h;
		sd.colorTextureFormat = fmt;
		sd.outputTextureFormat = out_fmt;
		sd.colorProcessingMode = srgb_in ? MTLFXSpatialScalerColorProcessingModePerceptual
		                                 : MTLFXSpatialScalerColorProcessingModeLinear;
		fx[e] = [sd newSpatialScalerWithDevice:dev];
		if (!fx[e] && out_fmt != MTLPixelFormatRGBA16Float)
		{
			out_fmt = MTLPixelFormatRGBA16Float;
			sd.outputTextureFormat = out_fmt;
			sd.colorProcessingMode = MTLFXSpatialScalerColorProcessingModeLinear;
			fx[e] = [sd newSpatialScalerWithDevice:dev];
			up_usage |= MTLTextureUsageShaderWrite;
		}
		if (fx[e])
		{
			crop_usage[e] |= fx[e].colorTextureUsage;
			up_usage |= fx[e].outputTextureUsage;
		}
	}
	if (!fx[e] && !bilinear[e])
	{
		bilinear[e] = [[MPSImageBilinearScale alloc] initWithDevice:dev];
		bilinear[e].edgeMode = MPSImageEdgeModeClamp;
		out_fmt = MTLPixelFormatRGBA16Float;
		up_usage |= MTLTextureUsageShaderWrite;
	}
	MTLTextureDescriptor * u = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:out_fmt width:opt.upscale_w
	                                                                             height:opt.upscale_h mipmapped:NO];
	u.storageMode = MTLStorageModePrivate;

	if (is_8bit_srgb(out_fmt))
	{
		if (up_usage & MTLTextureUsageShaderWrite)
		{
			u.pixelFormat = raw_unorm_view(out_fmt);
			u.usage = up_usage | MTLTextureUsagePixelFormatView;
			up_raw[e] = [dev newTextureWithDescriptor:u];
			up[e] = up_raw[e] ? [up_raw[e] newTextureViewWithPixelFormat:out_fmt] : nil;
		}
		else
		{
			u.usage = (up_usage & ~MTLTextureUsageShaderWrite) | MTLTextureUsagePixelFormatView;
			up[e] = [dev newTextureWithDescriptor:u];
			up_raw[e] = up[e] ? [up[e] newTextureViewWithPixelFormat:raw_unorm_view(out_fmt)] : nil;
		}
	}
	else
	{
		u.usage = up_usage;
		up[e] = [dev newTextureWithDescriptor:u];
		up_raw[e] = up[e];
	}
	if (!up[e] || !up_raw[e])
	{
		crop[e] = up[e] = up_raw[e] = nil;
		fx[e] = nil;
		return false;
	}
	crop_fmt[e] = fmt;
	up_fmt[e] = out_fmt;
	crop_w[e] = w;
	crop_h[e] = h;
	return true;
}

static std::atomic<bool> g_metalfx_unsupported{false};

void EyeCompositor::test_force_metalfx_unsupported(bool on)
{
	g_metalfx_unsupported = on;
}

EyeCompositor::EyeCompositor(uint32_t out_w, uint32_t out_h, CompositorOptions opt) : p(std::make_unique<impl>())
{
	p->opt = opt;
	p->out_w = out_w;
	p->out_h = out_h;
	p->dev = MTLCreateSystemDefaultDevice();
	if (!p->dev)
		throw std::runtime_error("no Metal device");
	p->queue = [p->dev newCommandQueue];
	NSError * err = nil;
	id<MTLLibrary> lib = [p->dev newLibraryWithSource:@(kShader) options:nil error:&err];
	if (!lib)
		throw std::runtime_error(std::string("foveation shader: ") + err.localizedDescription.UTF8String);
	bool sharpen = opt.sharpness > 0.0f;
	for (int srgb_const = 0; srgb_const < 2; srgb_const++)
	{
		bool is_srgb = srgb_const != 0;
		MTLFunctionConstantValues * fcv = [MTLFunctionConstantValues new];
		[fcv setConstantValue:&sharpen type:MTLDataTypeBool atIndex:0];
		[fcv setConstantValue:&is_srgb type:MTLDataTypeBool atIndex:1];
		id<MTLFunction> fn_fov = [lib newFunctionWithName:@"foveate" constantValues:fcv error:&err];
		id<MTLFunction> fn_id = [lib newFunctionWithName:@"foveate_identity" constantValues:fcv error:&err];
		if (!fn_fov || !fn_id)
			throw std::runtime_error(std::string("foveation function: ") +
			                         (err ? err.localizedDescription.UTF8String : "unknown"));
		p->pso[srgb_const] = [p->dev newComputePipelineStateWithFunction:fn_fov error:&err];
		p->pso_identity[srgb_const] = [p->dev newComputePipelineStateWithFunction:fn_id error:&err];
		if (!p->pso[srgb_const] || !p->pso_identity[srgb_const])
			throw std::runtime_error("foveation pipeline");
	}
	p->metalfx_supported = !g_metalfx_unsupported && [MTLFXSpatialScalerDescriptor supportsDevice:p->dev];
	if (CVMetalTextureCacheCreate(nullptr, nullptr, p->dev, nullptr, &p->cache) != kCVReturnSuccess)
		throw std::runtime_error("CVMetalTextureCache");
	for (auto & ring_slot: p->bounds)
		for (auto & eye: ring_slot)
		{
			eye[0] = [p->dev newBufferWithLength:(out_w + 1) * 4 options:MTLResourceStorageModeShared];
			eye[1] = [p->dev newBufferWithLength:(out_h + 1) * 4 options:MTLResourceStorageModeShared];
		}
}

EyeCompositor::~EyeCompositor()
{
	if (p)
	{
		p->wait_idle();
		if (p->cache)
			CFRelease(p->cache);
	}
}

int64_t EyeCompositor::last_gpu_ns() const
{
	return p->gpu_ns.load(std::memory_order_relaxed);
}

EyeCompositor::OutCacheStats EyeCompositor::out_cache_stats() const
{
	std::lock_guard l(p->cache_mutex);
	return p->out_stats;
}

const char * EyeCompositor::last_upscaler() const
{
	return p->used.load(std::memory_order_relaxed);
}

size_t EyeCompositor::cached_inputs() const
{
	std::lock_guard l(p->cache_mutex);
	return size_t(std::count_if(p->in_cache.begin(), p->in_cache.end(), [](const auto & e) { return e.tex != nil; }));
}

void EyeCompositor::drop_surfaces(std::span<const IOSurfaceID> sids)
{
	if (sids.empty())
		return;
	std::lock_guard l(p->cache_mutex);
	for (auto & e: p->in_cache)
	{
		if (e.tex && std::ranges::contains(sids, e.sid))
			e = impl::InEntry{};
	}
}

void EyeCompositor::wait_idle()
{
	p->wait_idle();
}

void EyeCompositor::compose_async(const EyeSource src_in[2], const EyeFov fov[2], const float eye_x[2],
                                  CVPixelBufferRef out[2], FoveationParams params[2], const ComposeFence & fence,
                                  AsyncDone done)
{
	std::shared_ptr<const FoveationParams> shared[2];
	compose_async(src_in, fov, eye_x, out, params ? shared : nullptr, fence, std::move(done));
	if (params)
	{
		for (int e = 0; e < 2; e++)
			params[e] = shared[e] ? *shared[e] : FoveationParams{};
	}
}

void EyeCompositor::compose_async(const EyeSource src_in[2], const EyeFov fov[2], const float eye_x[2],
                                  CVPixelBufferRef out[2], std::shared_ptr<const FoveationParams> params[2],
                                  const ComposeFence & fence, AsyncDone done)
{
	p->compose_async_impl(src_in, fov, eye_x, out, params, fence, std::move(done), nullptr, nullptr);
}

void EyeCompositor::compose_async(const EyeSource src_in[2], const EyeFov fov[2], const float eye_x[2],
                                  CVPixelBufferRef out[2], std::shared_ptr<const FoveationParams> params[2],
                                  const ComposeFence & fence, AsyncDoneFn done_fn, void * done_ctx)
{
	p->compose_async_impl(src_in, fov, eye_x, out, params, fence, {}, done_fn, done_ctx);
}

void EyeCompositor::impl::compose_async_impl(const EyeSource src_in[2], const EyeFov fov[2], const float eye_x[2],
                                             CVPixelBufferRef out[2], std::shared_ptr<const FoveationParams> params[2],
                                             const ComposeFence & fence, AsyncDone done, AsyncDoneFn done_fn,
                                             void * done_ctx)
{
	@autoreleasepool
	{
		auto invoke_fail = [&]() {
			if (done_fn)
				done_fn(done_ctx, false, 0);
			else if (done)
				done(false, 0);
		};
		if (!out || !out[0])
		{
			invoke_fail();
			return;
		}
		const bool sbs = (out[1] == nullptr);
		frames++;

		id<MTLTexture> in[2]{}, in_raw[2]{};
		bool input_is_srgb[2]{};
		EyeSource src[2] = {src_in[0], src_in[1]};
		bool upscaling[2]{};
		MTLPixelFormat raw_fmt[2]{}, fmt[2]{};
		bool srgb[2]{};
		bool ok = true;
		const char * used = "";

		for (int e = 0; e < 2 && ok; e++)
		{
			if (!src[e].surface || src[e].w == 0 || src[e].h == 0)
			{
				ok = false;
				break;
			}
			raw_fmt[e] = (MTLPixelFormat)src[e].pixel_format;
			srgb[e] = is_8bit_srgb(raw_fmt[e]) || ((src[e].srgb || opt.force_srgb) && is_8bit_rgba_bgra(raw_fmt[e]));
			fmt[e] = srgb[e] ? srgb_view(raw_fmt[e]) : raw_fmt[e];
			upscaling[e] = opt.upscale_w > src[e].w && opt.upscale_h > src[e].h;
			if (upscaling[e])
			{
				ok = prepare_upscale(e, fmt[e], src[e].w, src[e].h);
				if (!ok)
					break;
			}
		}

		CVMetalTextureRef planes[2][2] = {};
		id<MTLTexture> luma[2]{}, chroma[2]{};
		bool need_fallback[2]{};
		if (ok)
		{
			std::lock_guard l(cache_mutex);
			drop_idle_entries_locked();
			for (int e = 0; e < 2 && ok; e++)
			{
				in[e] = acquire_input_texture_locked(src[e].surface, fmt[e]);
				if (!in[e])
				{
					ok = false;
					break;
				}
				if (!upscaling[e])
				{
					bool srgb8 = srgb[e] && is_8bit_rgba_bgra(raw_fmt[e]);
					input_is_srgb[e] = srgb8;
					in_raw[e] = srgb8 ? acquire_input_texture_locked(src[e].surface, raw_unorm_view(raw_fmt[e])) : in[e];
					ok = in_raw[e] != nil;
				}
			}
			if (ok)
			{
				if (sbs)
				{
					if (!acquire_output_textures_locked(out[0], luma[0], chroma[0], planes[0], &need_fallback[0]))
						ok = false;
					else if (!need_fallback[0])
					{
						luma[1] = luma[0];
						chroma[1] = chroma[0];
					}
				}
				else
				{
					for (int e = 0; e < 2 && ok; e++)
					{
						if (!acquire_output_textures_locked(out[e], luma[e], chroma[e], planes[e], &need_fallback[e]))
							ok = false;
					}
				}
			}
		}
		if (ok && (need_fallback[0] || (!sbs && need_fallback[1])))
		{
			int count = sbs ? 1 : 2;
			for (int e = 0; e < count && ok; e++)
			{
				if (!need_fallback[e])
					continue;
				for (int pl = 0; pl < 2; pl++)
				{
					if (CVMetalTextureCacheCreateTextureFromImage(nullptr, cache, out[e], nullptr,
					                                              pl ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm,
					                                              CVPixelBufferGetWidthOfPlane(out[e], pl),
					                                              CVPixelBufferGetHeightOfPlane(out[e], pl), pl, &planes[e][pl]) != kCVReturnSuccess)
					{
						ok = false;
						break;
					}
				}
				if (ok)
				{
					luma[e] = CVMetalTextureGetTexture(planes[e][0]);
					chroma[e] = CVMetalTextureGetTexture(planes[e][1]);
					ok = luma[e] != nil && chroma[e] != nil;
				}
			}
			if (ok && sbs)
			{
				luma[1] = luma[0];
				chroma[1] = chroma[0];
			}
		}

		if (!ok)
		{
			for (auto & ep: planes)
				for (auto t: ep)
					if (t)
						CFRelease(t);
			invoke_fail();
			return;
		}

		// Acquire after prepare_upscale() (which calls wait_idle() on resize) so the current
		// unsubmitted frame never deadlocks wait_idle().
		SharedCompletion * sc = acquire_completion();
		const size_t ring_slot = size_t(sc->slot);

		id<MTLSharedEvent> wait_ev = fence.wait_event ? (__bridge id<MTLSharedEvent>)fence.wait_event : nil;
		id<MTLSharedEvent> sig_ev[2] = {
			fence.signal_event[0] ? (__bridge id<MTLSharedEvent>)fence.signal_event[0] : nil,
			fence.signal_event[1] ? (__bridge id<MTLSharedEvent>)fence.signal_event[1] : nil,
		};
		const float sharp = opt.sharpness;
		const MTLSize tg = MTLSizeMake(16, 8, 1);
		const MTLSize grid_quad = MTLSizeMake(((out_w + 1u) / 2u + 15u) / 16u, ((out_h + 1u) / 2u + 7u) / 8u, 1);

		auto encode_eye = [&](int e, id<MTLCommandBuffer> cb, id<MTLComputeCommandEncoder> shared_ce) -> bool {
			id<MTLTexture> src_tex = in[e];
			id<MTLTexture> src_raw_tex = in_raw[e];
			bool is_srgb = input_is_srgb[e];
			EyeSource es = src[e];
			if (upscaling[e])
			{
				id<MTLTexture> up_src = nil;
				bool full_surface = es.x == 0 && es.y == 0 &&
				                    es.w == IOSurfaceGetWidth(es.surface) &&
				                    es.h == IOSurfaceGetHeight(es.surface);
				MTLTextureUsage req_usage = fx[e] ? fx[e].colorTextureUsage : MTLTextureUsageShaderRead;
				if (full_surface && (src_tex.usage & req_usage) == req_usage)
				{
					up_src = src_tex;
				}
				else
				{
					if (!crop[e])
					{
						MTLTextureDescriptor * cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:crop_fmt[e]
						                                                                         width:crop_w[e]
						                                                                        height:crop_h[e]
						                                                                     mipmapped:NO];
						cd.usage = crop_usage[e];
						cd.storageMode = MTLStorageModePrivate;
						crop[e] = [dev newTextureWithDescriptor:cd];
						if (!crop[e])
							return false;
					}
					id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
					[be copyFromTexture:src_tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(es.x, es.y, 0)
					         sourceSize:MTLSizeMake(es.w, es.h, 1) toTexture:crop[e] destinationSlice:0
					   destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
					[be endEncoding];
					up_src = crop[e];
				}
				if (fx[e])
				{
					fx[e].colorTexture = up_src;
					fx[e].outputTexture = up[e];
					fx[e].inputContentWidth = es.w;
					fx[e].inputContentHeight = es.h;
					[fx[e] encodeToCommandBuffer:cb];
					used = "metalfx";
				}
				else
				{
					[bilinear[e] encodeToCommandBuffer:cb sourceTexture:up_src destinationTexture:up[e]];
					used = "bilinear";
				}
				src_tex = up[e];
				src_raw_tex = up_raw[e];
				es.x = es.y = 0;
				es.w = opt.upscale_w;
				es.h = opt.upscale_h;
				is_srgb = is_8bit_srgb(up_fmt[e]);
			}

			Key k{opt.vd_foveation ? EyeFov{} : fov[e], opt.vd_foveation ? 0.0f : eye_x[e], es.x, es.y, es.w, es.h, es.flip_y};
			if (!key_valid[e] || !(key[e] == k))
			{
				if (opt.vd_foveation)
				{
					this->params[e] = std::make_shared<FoveationParams>();
					cached_bx[e] = vd_foveation_boundaries(false, es.x, es.w, out_w);
					cached_by[e] = vd_foveation_boundaries(es.flip_y, es.y, es.h, out_h);
				}
				else
				{
					auto computed = std::make_shared<FoveationParams>(
						compute_foveation(fov[e], eye_x[e], es.w, es.h, out_w, out_h));
					cached_bx[e] = foveation_boundaries(computed->x, false, es.x, es.w, out_w);
					cached_by[e] = foveation_boundaries(computed->y, es.flip_y, es.y, es.h, out_h);
					this->params[e] = std::move(computed);
				}
				key[e] = k;
				key_valid[e] = true;
				key_gen[e]++;
			}
			if (bounds_gen[ring_slot][e] != key_gen[e])
			{
				if (not cached_bx[e].empty())
					memcpy(bounds[ring_slot][e][0].contents, cached_bx[e].data(), cached_bx[e].size() * 4);
				if (not cached_by[e].empty())
					memcpy(bounds[ring_slot][e][1].contents, cached_by[e].data(), cached_by[e].size() * 4);
				bounds_gen[ring_slot][e] = key_gen[e];
			}
			if (params)
				params[e] = this->params[e];

			id<MTLComputeCommandEncoder> ce = shared_ce ? shared_ce : [cb computeCommandEncoder];
			if (!ce)
				return false;
			bool identity = sharp <= 0.0f && !opt.vd_foveation && es.w == out_w && es.h == out_h &&
			                this->params[e] && this->params[e]->x.size() == 1 && this->params[e]->y.size() == 1;
			int srgb_idx = is_srgb ? 1 : 0;
			[ce setComputePipelineState:identity ? pso_identity[srgb_idx] : pso[srgb_idx]];
			uint32_t x_off = (sbs && e == 1) ? out_w : 0u;
			FoveateArgs args{
				{es.x, es.y},
				{es.x + es.w - 1u, es.y + es.h - 1u},
				sharp,
				es.x,
				es.y,
				es.h,
				uint32_t(es.flip_y),
				out_w,
				out_h,
				x_off,
			};
			[ce setTexture:identity ? src_raw_tex : src_tex atIndex:0];
			[ce setTexture:luma[e] atIndex:1];
			[ce setTexture:chroma[e] atIndex:2];
			if (!identity)
			{
				[ce setTexture:src_raw_tex atIndex:3];
				[ce setBuffer:bounds[ring_slot][e][0] offset:0 atIndex:0];
				[ce setBuffer:bounds[ring_slot][e][1] offset:0 atIndex:1];
			}
			[ce setBytes:&args length:sizeof args atIndex:2];
			[ce dispatchThreadgroups:grid_quad threadsPerThreadgroup:tg];
			if (!shared_ce)
				[ce endEncoding];
			return true;
		};

		sc->out[0] = CVPixelBufferRetain(out[0]);
		sc->out[1] = sbs ? nullptr : CVPixelBufferRetain(out[1]);
		memcpy(sc->planes, planes, sizeof planes);
		sc->tex_cache = cache ? (CVMetalTextureCacheRef)CFRetain(cache) : nullptr;
		sc->done = std::move(done);
		sc->done_fn = done_fn;
		sc->done_ctx = done_ctx;

		auto fail_sc = [&]() {
			auto d = std::move(sc->done);
			auto fn = sc->done_fn;
			void * ctx = sc->done_ctx;
			sc->release_resources();
			if (fn)
				fn(ctx, false, 0);
			else if (d)
				d(false, 0);
			release_completion(sc);
		};

		id<MTLCommandBuffer> cb = [queue commandBuffer];
		if (!cb)
		{
			fail_sc();
			return;
		}
		if (wait_ev && fence.wait_value)
			[cb encodeWaitForEvent:wait_ev value:fence.wait_value];
		bool encoded = true;
		if (!upscaling[0] && !upscaling[1])
		{
			const MTLDispatchType dt = (!sbs || (out_w & 1u) == 0) ? MTLDispatchTypeConcurrent : MTLDispatchTypeSerial;
			id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoderWithDispatchType:dt];
			encoded = ce && encode_eye(0, cb, ce) && encode_eye(1, cb, ce);
			[ce endEncoding];
		}
		else
		{
			encoded = encode_eye(0, cb, nil) && encode_eye(1, cb, nil);
		}
		if (!encoded)
		{
			fail_sc();
			return;
		}
		if (sig_ev[0] && sig_ev[0] == sig_ev[1])
		{
			uint64_t val = std::max(fence.signal_value[0], fence.signal_value[1]);
			if (val)
				[cb encodeSignalEvent:sig_ev[0] value:val];
		}
		else
		{
			for (int e = 0; e < 2; e++)
			{
				if (sig_ev[e] && fence.signal_value[e])
					[cb encodeSignalEvent:sig_ev[e] value:fence.signal_value[e]];
			}
		}
		this->used.store(used, std::memory_order_relaxed);
		[cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
			impl * owner = sc->owner;
			bool c_ok = (completed.status == MTLCommandBufferStatusCompleted);
			int64_t dt = int64_t((completed.GPUEndTime - completed.GPUStartTime) * 1e9);
			owner->gpu_ns.store(dt, std::memory_order_relaxed);
			auto d = std::move(sc->done);
			auto fn = sc->done_fn;
			void * ctx = sc->done_ctx;
			sc->release_resources();
			if (fn)
				fn(ctx, c_ok, dt);
			else if (d)
				d(c_ok, dt);
			owner->release_completion(sc);
		}];
		[cb commit];
	}
}

bool EyeCompositor::compose(const EyeSource src_in[2], const EyeFov fov[2], const float eye_x[2], CVPixelBufferRef out[2],
                            FoveationParams params[2])
{
	struct SyncState
	{
		std::mutex m;
		std::condition_variable cv;
		bool finished = false;
		bool result = false;
	} state;
	std::shared_ptr<const FoveationParams> shared[2];
	compose_async(
		src_in, fov, eye_x, out, params ? shared : nullptr, {},
		+[](void * ctx, bool ok, int64_t) {
			auto * st = static_cast<SyncState *>(ctx);
			{
				std::lock_guard l(st->m);
				st->result = ok;
				st->finished = true;
			}
			st->cv.notify_one();
		},
		&state);
	std::unique_lock l(state.m);
	state.cv.wait(l, [&] { return state.finished; });
	if (params)
	{
		for (int e = 0; e < 2; e++)
			params[e] = shared[e] ? *shared[e] : FoveationParams{};
	}
	return state.result;
}
} // namespace vrhost
