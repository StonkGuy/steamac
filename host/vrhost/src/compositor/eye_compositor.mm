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
#include <cstring>
#include <stdexcept>

namespace vrhost
{
namespace
{
// MSL port of WiVRn foveation.comp (one eye per dispatch):
// - 2x2 chroma-quad per thread in both foveate and foveate_identity (zero threadgroup memory or barrier)
// - fp16 (half) color math + quad-averaged chroma (Cb/Cr computed once per 2x2 quad)
// - hardware _sRGB texture unit decodes sRGB -> linear for free when averaging/sharpening
// - raw non-sRGB view bypasses sRGB <-> linear roundtrip on 1:1 unsharpened pixels (zero OETF math)
// - branch-free minimax Estrin sRGB OETF in v^(1/4) (<= 0.0008 error in fp16, zero powr())
// - specialized foveate_identity fast path when 1:1 and unsharpened
const char * kShader = R"MSL(
#include <metal_stdlib>
using namespace metal;

constant bool kSharpen [[function_constant(0)]];
constant bool kInputIsSrgb [[function_constant(1)]];

constant half3x3 color_space = half3x3(
	half3(0.2126h, -0.1146h, 0.5h),
	half3(0.7152h, -0.3854h, -0.4542h),
	half3(0.0722h, 0.5h, -0.0458h)); // columns = R, G, B weights for (Y, Cb, Cr)

constant half3 y_w  = half3(0.2126h, 0.7152h, 0.0722h);
constant half3 cb_w = half3(-0.1146h, -0.3854h, 0.5h);
constant half3 cr_w = half3(0.5h, -0.4542h, -0.0458h);

#define MAX_SAMPLES 4

struct FoveateArgs {
	float sharpness;
	uint src_x;
	uint src_y;
	uint src_h;
	uint flip_y;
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
                               int2 lim, float sharpness) {
	uint xmin = min(b0, b1), xmax = max(b0, b1);
	uint ymin = min(b2, b3), ymax = max(b2, b3);
	uint dx = xmax - xmin;
	uint dy = ymax - ymin;
	if (!kSharpen && kInputIsSrgb && dx == 1u && dy == 1u)
		return source_raw.read(uint2(xmin, ymin)).rgb;

	half3 colour = half3(0.0h);
	if (dx == 1u && dy == 1u) {
		colour = source.read(uint2(xmin, ymin)).rgb;
	} else if (dx <= MAX_SAMPLES && dy <= MAX_SAMPLES) {
		// Hardware _sRGB bilinear filter averages 2x2 linear texel blocks in a single fetch.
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
		half3 n = source.read(uint2(clamp(int2(int(xmin) - 1, ym), int2(0), lim))).rgb
		        + source.read(uint2(clamp(int2(int(xmax), ym), int2(0), lim))).rgb
		        + source.read(uint2(clamp(int2(xm, int(ymin) - 1), int2(0), lim))).rgb
		        + source.read(uint2(clamp(int2(xm, int(ymax)), int2(0), lim))).rgb;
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
                    device const uint *bx [[buffer(0)]],
                    device const uint *by [[buffer(1)]],
                    constant FoveateArgs &args [[buffer(2)]],
                    uint2 gid [[thread_position_in_grid]])
{
	uint lw = luma.get_width(), lh = luma.get_height();
	uint ix0 = gid.x * 2u, iy0 = gid.y * 2u;
	if (ix0 >= lw || iy0 >= lh)
		return;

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
		luma.write(half4(dot(y_w, rgb00), 0.0h, 0.0h, 0.0h), uint2(ix0, iy0));
		luma.write(half4(dot(y_w, rgb10), 0.0h, 0.0h, 0.0h), uint2(ix0 + 1u, iy0));
		luma.write(half4(dot(y_w, rgb01), 0.0h, 0.0h, 0.0h), uint2(ix0, iy0 + 1u));
		luma.write(half4(dot(y_w, rgb11), 0.0h, 0.0h, 0.0h), uint2(ix0 + 1u, iy0 + 1u));
		write_chroma(chroma, gid, (rgb00 + rgb10) + (rgb01 + rgb11));
		return;
	}
	int2 lim = kSharpen ? int2(int(source.get_width()) - 1, int(source.get_height()) - 1) : int2(0);

	half3 rgb_sum = eval_pixel(source, source_raw, bx0, bx1, by0, by1, lim, args.sharpness);
	luma.write(half4(dot(y_w, rgb_sum), 0.0h, 0.0h, 0.0h), uint2(ix0, iy0));

	if (has_x1) {
		half3 rgb = eval_pixel(source, source_raw, bx1, bx2, by0, by1, lim, args.sharpness);
		luma.write(half4(dot(y_w, rgb), 0.0h, 0.0h, 0.0h), uint2(ix0 + 1u, iy0));
		rgb_sum += rgb;
	}
	if (has_y1) {
		half3 rgb = eval_pixel(source, source_raw, bx0, bx1, by1, by2, lim, args.sharpness);
		luma.write(half4(dot(y_w, rgb), 0.0h, 0.0h, 0.0h), uint2(ix0, iy0 + 1u));
		rgb_sum += rgb;
	}
	if (has_x1 && has_y1) {
		half3 rgb = eval_pixel(source, source_raw, bx1, bx2, by1, by2, lim, args.sharpness);
		luma.write(half4(dot(y_w, rgb), 0.0h, 0.0h, 0.0h), uint2(ix0 + 1u, iy0 + 1u));
		rgb_sum += rgb;
	}

	write_chroma(chroma, gid, rgb_sum);
}

kernel void foveate_identity(texture2d<half, access::read> source [[texture(0)]],
                             texture2d<half, access::write> luma [[texture(1)]],
                             texture2d<half, access::write> chroma [[texture(2)]],
                             constant FoveateArgs &args [[buffer(2)]],
                             uint2 gid [[thread_position_in_grid]])
{
	uint lw = luma.get_width(), lh = luma.get_height();
	uint ix0 = gid.x * 2u, iy0 = gid.y * 2u;
	if (ix0 >= lw || iy0 >= lh)
		return;

	bool has_x1 = (ix0 + 1u) < lw;
	bool has_y1 = (iy0 + 1u) < lh;
	uint sx0 = args.src_x + ix0;
	uint sy0 = args.flip_y ? (args.src_y + args.src_h - 1u - iy0) : (args.src_y + iy0);
	uint sy1 = args.flip_y ? (sy0 - 1u) : (sy0 + 1u);

	half2 cbcr_sum = half2(0.0h);
	{
		half3 rgb = source.read(uint2(sx0, sy0)).rgb;
		if (!kInputIsSrgb) rgb = to_srgb3(rgb);
		half3 ycc = color_space * rgb + half3(0.0h, 0.5h, 0.5h);
		luma.write(half4(ycc.x, 0.0h, 0.0h, 0.0h), uint2(ix0, iy0));
		cbcr_sum += ycc.yz;
	}
	if (has_x1) {
		half3 rgb = source.read(uint2(sx0 + 1u, sy0)).rgb;
		if (!kInputIsSrgb) rgb = to_srgb3(rgb);
		half3 ycc = color_space * rgb + half3(0.0h, 0.5h, 0.5h);
		luma.write(half4(ycc.x, 0.0h, 0.0h, 0.0h), uint2(ix0 + 1u, iy0));
		cbcr_sum += ycc.yz;
	} else {
		cbcr_sum += half2(0.5h, 0.5h);
	}
	if (has_y1) {
		half3 rgb = source.read(uint2(sx0, sy1)).rgb;
		if (!kInputIsSrgb) rgb = to_srgb3(rgb);
		half3 ycc = color_space * rgb + half3(0.0h, 0.5h, 0.5h);
		luma.write(half4(ycc.x, 0.0h, 0.0h, 0.0h), uint2(ix0, iy0 + 1u));
		cbcr_sum += ycc.yz;
	} else {
		cbcr_sum += half2(0.5h, 0.5h);
	}
	if (has_x1 && has_y1) {
		half3 rgb = source.read(uint2(sx0 + 1u, sy1)).rgb;
		if (!kInputIsSrgb) rgb = to_srgb3(rgb);
		half3 ycc = color_space * rgb + half3(0.0h, 0.5h, 0.5h);
		luma.write(half4(ycc.x, 0.0h, 0.0h, 0.0h), uint2(ix0 + 1u, iy0 + 1u));
		cbcr_sum += ycc.yz;
	} else {
		cbcr_sum += half2(0.5h, 0.5h);
	}

	if (gid.x < chroma.get_width() && gid.y < chroma.get_height())
		chroma.write(half4(cbcr_sum * 0.25h, 0.0h, 0.0h), gid);
}
)MSL";

struct FoveateArgs
{
	float sharpness;
	uint32_t src_x;
	uint32_t src_y;
	uint32_t src_h;
	uint32_t flip_y;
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
} // namespace

struct EyeCompositor::impl
{
	uint32_t out_w, out_h;
	id<MTLDevice> dev;
	id<MTLCommandQueue> queue;
	id<MTLComputePipelineState> pso[2], pso_identity[2]; // indexed by input_is_srgb (0/1)
	CVMetalTextureCacheRef cache = nullptr;
	id<MTLBuffer> bounds[2][2]; // [eye][x|y], out_dim + 1 uint32 each
	// parameter cache, like WiVRn update_ubo: recompute only when the inputs change
	struct Key
	{
		EyeFov fov;
		float eye_x;
		uint32_t x, y, w, h;
		bool flip;
		bool operator==(const Key &) const = default;
	} key[2]{};
	bool key_valid[2]{};
	FoveationParams params[2];
	int64_t gpu_ns = 0;
	CompositorOptions opt;
	// upscaling (render scale < 1): eye rect copied to crop[e] if sub-rect, scaled into up[e]
	id<MTLTexture> crop[2], up[2], up_raw[2];
	id<MTLFXSpatialScaler> fx;
	MPSImageBilinearScale * bilinear = nil;
	MTLPixelFormat crop_fmt = MTLPixelFormatInvalid;
	MTLPixelFormat up_fmt = MTLPixelFormatInvalid;
	uint32_t crop_w = 0, crop_h = 0;
	bool metalfx_supported = false; // MTLFXSpatialScalerDescriptor supportsDevice:
	const char * used = "";

	// Cached IOSurface -> MTLTexture mappings (avoids per-frame descriptor/texture/CVMetalTextureCache churn)
	struct InEntry
	{
		IOSurfaceID sid = 0;
		MTLPixelFormat fmt = MTLPixelFormatInvalid;
		uint32_t w = 0, h = 0;
		uint64_t stamp = 0;
		uint64_t frame = 0; // compose() that last used it
		id<MTLTexture> tex;
	};
	std::array<InEntry, 24> in_cache{};
	// A live swapchain hands over each of its images (VRL_MAX_IMAGES = 4 at most) every few frames. A mapping unused for
	// longer belongs to a replaced set of surfaces (game restart, new swapchain) and would keep that surface's memory
	// until LRU reuse, which never comes when the new set fits in the free slots: drop it.
	static constexpr uint64_t kInputIdleFrames = 16;
	uint64_t frames = 0;
	void drop_idle_inputs();

	struct OutEntry
	{
		IOSurfaceID sid = 0;
		uint32_t w = 0, h = 0;
		uint64_t stamp = 0;
		id<MTLTexture> luma;
		id<MTLTexture> chroma;
	};
	std::array<OutEntry, 16> out_cache{};
	uint64_t cache_stamp = 0;
	OutCacheStats out_stats;

	id<MTLTexture> acquire_input_texture(IOSurfaceRef surface, MTLPixelFormat fmt);
	bool acquire_output_textures(CVPixelBufferRef out, id<MTLTexture> __strong & luma, id<MTLTexture> __strong & chroma,
	                             CVMetalTextureRef planes[2]);
	bool prepare_upscale(MTLPixelFormat fmt, uint32_t w, uint32_t h);
};

id<MTLTexture> EyeCompositor::impl::acquire_input_texture(IOSurfaceRef surface, MTLPixelFormat fmt)
{
	uint32_t sw = uint32_t(IOSurfaceGetWidth(surface));
	uint32_t sh = uint32_t(IOSurfaceGetHeight(surface));
	IOSurfaceID sid = IOSurfaceGetID(surface);
	uint64_t stamp = ++cache_stamp;
	if (sid != 0)
	{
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

void EyeCompositor::impl::drop_idle_inputs()
{
	// the previous compose() waited for its command buffer: no GPU work references these textures
	for (auto & e: in_cache)
		if (e.tex && frames - e.frame > kInputIdleFrames)
			e = InEntry{};
}

bool EyeCompositor::impl::acquire_output_textures(CVPixelBufferRef out, id<MTLTexture> __strong & luma,
                                                  id<MTLTexture> __strong & chroma, CVMetalTextureRef planes[2])
{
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
			out_cache[lru] = OutEntry{sid, lw, lh, stamp, lt, ct};
			luma = lt;
			chroma = ct;
			return true;
		}
	}
	if (sid == 0)
		out_stats.misses++;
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

bool EyeCompositor::impl::prepare_upscale(MTLPixelFormat fmt, uint32_t w, uint32_t h)
{
	if (crop[0] && crop_fmt == fmt && crop_w == w && crop_h == h)
		return true;
	fx = nil;
	MTLTextureDescriptor * d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
	d.usage = MTLTextureUsageShaderRead;
	d.storageMode = MTLStorageModePrivate;
	bool srgb_in = is_8bit_srgb(fmt);
	// MetalFX only on a device that supports it (every newSpatialScalerWithDevice: below is behind that check); else,
	// and when no scaler can be made, the bilinear path with its RGBA16Float output, as if bilinear had been chosen.
	bool use_fx = opt.upscaler == CompositorOptions::Upscaler::metalfx && metalfx_supported;
	// Match sRGB input with Perceptual sRGB output so MetalFX avoids mixed sRGB/linear fallback; linear input uses RGBA16Float
	MTLPixelFormat out_fmt = (use_fx && srgb_in) ? fmt : MTLPixelFormatRGBA16Float;
	MTLTextureUsage up_usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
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
		fx = [sd newSpatialScalerWithDevice:dev];
		if (!fx && out_fmt != MTLPixelFormatRGBA16Float)
		{
			out_fmt = MTLPixelFormatRGBA16Float;
			sd.outputTextureFormat = out_fmt;
			sd.colorProcessingMode = MTLFXSpatialScalerColorProcessingModeLinear;
			fx = [sd newSpatialScalerWithDevice:dev];
		}
		if (fx)
		{
			d.usage |= fx.colorTextureUsage;
			up_usage |= fx.outputTextureUsage;
		}
	}
	if (!fx && !bilinear)
	{
		bilinear = [[MPSImageBilinearScale alloc] initWithDevice:dev];
		// the default (zero) blends transparent black into the outermost row and column of the eye
		bilinear.edgeMode = MPSImageEdgeModeClamp;
	}
	MTLTextureDescriptor * u = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:out_fmt width:opt.upscale_w
	                                                                             height:opt.upscale_h mipmapped:NO];
	u.usage = up_usage;
	u.storageMode = MTLStorageModePrivate;
	for (int e = 0; e < 2; e++)
	{
		crop[e] = [dev newTextureWithDescriptor:d];
		up[e] = [dev newTextureWithDescriptor:u];
		if (!crop[e] || !up[e])
			return false;
		up_raw[e] = is_8bit_srgb(out_fmt) ? [up[e] newTextureViewWithPixelFormat:raw_unorm_view(out_fmt)] : up[e];
	}
	crop_fmt = fmt;
	up_fmt = out_fmt;
	crop_w = w;
	crop_h = h;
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
	for (auto & eye: p->bounds)
	{
		eye[0] = [p->dev newBufferWithLength:(out_w + 1) * 4 options:MTLResourceStorageModeShared];
		eye[1] = [p->dev newBufferWithLength:(out_h + 1) * 4 options:MTLResourceStorageModeShared];
	}
}

EyeCompositor::~EyeCompositor()
{
	if (p->cache)
		CFRelease(p->cache);
}

int64_t EyeCompositor::last_gpu_ns() const
{
	return p->gpu_ns;
}

EyeCompositor::OutCacheStats EyeCompositor::out_cache_stats() const
{
	return p->out_stats;
}

const char * EyeCompositor::last_upscaler() const
{
	return p->used;
}

size_t EyeCompositor::cached_inputs() const
{
	return size_t(std::count_if(p->in_cache.begin(), p->in_cache.end(), [](const auto & e) { return e.tex != nil; }));
}

bool EyeCompositor::compose(const EyeSource src_in[2], const EyeFov fov[2], const float eye_x[2], CVPixelBufferRef out[2],
                            FoveationParams params[2])
{
	@autoreleasepool
	{
		p->frames++;
		p->drop_idle_inputs();
		// Unretained references only without the upscale path: prepare_upscale() may replace crop/up/fx between the
		// eyes (different rects or formats), and MetalFX/MPS keep their own resources.
		bool upscaling = false;
		for (int e = 0; e < 2; e++)
			upscaling |= p->opt.upscale_w > src_in[e].w && p->opt.upscale_h > src_in[e].h;
		id<MTLCommandBuffer> cb = upscaling ? [p->queue commandBuffer] : [p->queue commandBufferWithUnretainedReferences];
		CVMetalTextureRef planes[2][2] = {};
		bool need_cache_flush = false;
		id<MTLTexture> in[2], in_raw[2];
		bool input_is_srgb[2]{};
		EyeSource src[2] = {src_in[0], src_in[1]};
		bool ok = true;
		p->used = "";
		for (int e = 0; e < 2 && ok; e++)
		{
			MTLPixelFormat raw_fmt = (MTLPixelFormat)src[e].pixel_format;
			bool srgb = is_8bit_srgb(raw_fmt) || ((src[e].srgb || p->opt.force_srgb) && is_8bit_rgba_bgra(raw_fmt));
			MTLPixelFormat fmt = srgb ? srgb_view(raw_fmt) : raw_fmt;
			in[e] = p->acquire_input_texture(src[e].surface, fmt);
			ok = in[e] != nil;
			if (!ok)
				break;
			if (p->opt.upscale_w > src[e].w && p->opt.upscale_h > src[e].h)
			{
				ok = p->prepare_upscale(fmt, src[e].w, src[e].h);
				if (!ok)
					break;
				id<MTLTexture> up_src = nil;
				bool full_surface = src[e].x == 0 && src[e].y == 0 &&
				                    src[e].w == IOSurfaceGetWidth(src[e].surface) &&
				                    src[e].h == IOSurfaceGetHeight(src[e].surface);
				MTLTextureUsage req_usage = p->fx ? p->fx.colorTextureUsage : MTLTextureUsageShaderRead;
				if (full_surface && (in[e].usage & req_usage) == req_usage)
				{
					up_src = in[e];
				}
				else
				{
					id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
					[be copyFromTexture:in[e] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(src[e].x, src[e].y, 0)
					         sourceSize:MTLSizeMake(src[e].w, src[e].h, 1) toTexture:p->crop[e] destinationSlice:0
					   destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
					[be endEncoding];
					up_src = p->crop[e];
				}
				if (p->fx)
				{
					p->fx.colorTexture = up_src;
					p->fx.outputTexture = p->up[e];
					p->fx.inputContentWidth = src[e].w;
					p->fx.inputContentHeight = src[e].h;
					[p->fx encodeToCommandBuffer:cb];
					p->used = "metalfx";
				}
				else
				{
					[p->bilinear encodeToCommandBuffer:cb sourceTexture:up_src destinationTexture:p->up[e]];
					p->used = "bilinear";
				}
				in[e] = p->up[e];
				src[e].x = src[e].y = 0;
				src[e].w = p->opt.upscale_w;
				src[e].h = p->opt.upscale_h;
				bool up_srgb = is_8bit_srgb(p->up_fmt);
				input_is_srgb[e] = up_srgb;
				in_raw[e] = p->up_raw[e];
			}
			else
			{
				bool srgb8 = srgb && is_8bit_rgba_bgra(raw_fmt);
				input_is_srgb[e] = srgb8;
				in_raw[e] = srgb8 ? p->acquire_input_texture(src[e].surface, raw_unorm_view(raw_fmt)) : in[e];
				ok = in_raw[e] != nil;
			}
		}
		id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
		float sharp = p->opt.sharpness;
		MTLSize tg = MTLSizeMake(8, 8, 1);
		MTLSize grid_quad = MTLSizeMake(((p->out_w + 1u) / 2u + 7u) / 8u, ((p->out_h + 1u) / 2u + 7u) / 8u, 1);
		id<MTLComputePipelineState> bound_pso = nil;
		for (int e = 0; e < 2 && ok; e++)
		{
			impl::Key k{fov[e], eye_x[e], src[e].x, src[e].y, src[e].w, src[e].h, src[e].flip_y};
			if (!p->key_valid[e] || !(p->key[e] == k))
			{
				std::vector<uint32_t> bx, by;
				if (p->opt.vd_foveation)
				{
					p->params[e] = {};
					bx = vd_foveation_boundaries(false, src[e].x, src[e].w, p->out_w);
					by = vd_foveation_boundaries(src[e].flip_y, src[e].y, src[e].h, p->out_h);
				}
				else
				{
					p->params[e] = compute_foveation(fov[e], eye_x[e], src[e].w, src[e].h, p->out_w, p->out_h);
					bx = foveation_boundaries(p->params[e].x, false, src[e].x, src[e].w, p->out_w);
					by = foveation_boundaries(p->params[e].y, src[e].flip_y, src[e].y, src[e].h, p->out_h);
				}
				if (not bx.empty())
					memcpy(p->bounds[e][0].contents, bx.data(), bx.size() * 4);
				if (not by.empty())
					memcpy(p->bounds[e][1].contents, by.data(), by.size() * 4);
				p->key[e] = k;
				p->key_valid[e] = true;
			}
			params[e] = p->params[e];
			id<MTLTexture> luma = nil, chroma = nil;
			if (!p->acquire_output_textures(out[e], luma, chroma, planes[e]))
			{
				ok = false;
				break;
			}
			if (planes[e][0] || planes[e][1])
				need_cache_flush = true;

			bool identity = sharp <= 0.0f && !p->opt.vd_foveation && src[e].w == p->out_w && src[e].h == p->out_h &&
			                params[e].x.size() == 1 && params[e].y.size() == 1;
			int srgb_idx = input_is_srgb[e] ? 1 : 0;
			id<MTLComputePipelineState> want_pso = identity ? p->pso_identity[srgb_idx] : p->pso[srgb_idx];
			if (bound_pso != want_pso)
			{
				[ce setComputePipelineState:want_pso];
				bound_pso = want_pso;
			}
			FoveateArgs args{sharp, src[e].x, src[e].y, src[e].h, uint32_t(src[e].flip_y)};
			[ce setTexture:identity ? in_raw[e] : in[e] atIndex:0];
			[ce setTexture:luma atIndex:1];
			[ce setTexture:chroma atIndex:2];
			if (!identity)
			{
				[ce setTexture:in_raw[e] atIndex:3];
				[ce setBuffer:p->bounds[e][0] offset:0 atIndex:0];
				[ce setBuffer:p->bounds[e][1] offset:0 atIndex:1];
			}
			[ce setBytes:&args length:sizeof args atIndex:2];
			[ce dispatchThreadgroups:grid_quad threadsPerThreadgroup:tg];
		}
		[ce endEncoding];
		if (ok)
		{
			[cb commit];
			[cb waitUntilCompleted];
			ok = cb.status == MTLCommandBufferStatusCompleted;
			p->gpu_ns = int64_t((cb.GPUEndTime - cb.GPUStartTime) * 1e9);
		}
		// also a plane left from a failed acquire_output_textures
		for (auto & e: planes)
			for (auto t: e)
				if (t)
				{
					CFRelease(t);
					need_cache_flush = true;
				}
		if (need_cache_flush)
			CVMetalTextureCacheFlush(p->cache, 0);
		return ok;
	}
}
} // namespace vrhost
