// SPDX-License-Identifier: GPL-3.0-or-later
// Geometry of the foveated stream as the headset sees it: a grid eye image at the Quest 3 render size goes through
// EyeCompositor into the stream size the Quest 3 WiVRn client asks for (half per axis), is defoveated with the WiVRn
// v26.9 client's algorithm (wivrn_defoveate.h) and every grid line must come back where it was in the game's image.
// A mismatch here is a squashed / stretched picture in the headset. Covers separate eye images, a double-wide image
// with per-eye rects and bottom-up rows; also checks that a turning head does not change the parameters (eye x).
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "check.h"
#include "compositor/eye_compositor.h"
#include "compositor/vrlink_server.h"
#include "wivrn_defoveate.h"

#include <CoreVideo/CoreVideo.h>
#include <IOSurface/IOSurface.h>
#include <cmath>
#include <cstdio>
#include <algorithm>
#include <string>
#include <vector>

using namespace vrhost;

namespace
{
constexpr uint32_t kGrid = 64, kLine = 4; // white lines at multiples of 64 px, 4 px wide

IOSurfaceRef grid_surface(uint32_t w, uint32_t h, uint32_t eye_w, uint32_t grid = kGrid, uint32_t lw = kLine)
{
	NSDictionary * props = @{
		(id)kIOSurfaceWidth: @(w),
		(id)kIOSurfaceHeight: @(h),
		(id)kIOSurfaceBytesPerElement: @4,
		(id)kIOSurfacePixelFormat: @(uint32_t('BGRA')),
	};
	IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)props);
	IOSurfaceLock(s, 0, nullptr);
	auto * base = (uint8_t *)IOSurfaceGetBaseAddress(s);
	size_t bpr = IOSurfaceGetBytesPerRow(s);
	for (uint32_t y = 0; y < h; y++)
		for (uint32_t x = 0; x < w; x++)
		{
			// grid relative to each eye's own origin (both halves of a double-wide image are eye-sized)
			bool line = ((x % eye_w) % grid) < lw or (y % grid) < lw;
			uint8_t v = line ? 255 : 0;
			uint8_t * p = base + y * bpr + x * 4;
			p[0] = p[1] = p[2] = v;
			p[3] = 255;
		}
	IOSurfaceUnlock(s, 0, nullptr);
	return s;
}

CVPixelBufferPoolRef nv12_pool(uint32_t w, uint32_t h)
{
	NSDictionary * attrs = @{
		(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
		(id)kCVPixelBufferWidthKey: @(w),
		(id)kCVPixelBufferHeightKey: @(h),
		(id)kCVPixelBufferIOSurfacePropertiesKey: @{},
		(id)kCVPixelBufferMetalCompatibilityKey: @YES,
	};
	CVPixelBufferPoolRef pool = nullptr;
	CVPixelBufferPoolCreate(nullptr, nullptr, (__bridge CFDictionaryRef)attrs, &pool);
	return pool;
}

// centres of bright runs along a row (horizontal = true) or a column of the defoveated image
std::vector<double> line_centres(const test::Image & img, uint32_t fixed, bool horizontal)
{
	std::vector<double> c;
	uint32_t n = horizontal ? img.w : img.h;
	int start = -1;
	for (uint32_t i = 0; i <= n; i++)
	{
		bool bright = i < n and (horizontal ? img.luma(i, fixed) : img.luma(fixed, i)) > 90;
		if (bright and start < 0)
			start = int(i);
		if (not bright and start >= 0)
		{
			c.push_back((start + i - 1) / 2.0);
			start = -1;
		}
	}
	return c;
}

// every grid line of the game image must be found within tol px of its source position
void check_axis(const char * what, const test::Image & img, uint32_t fixed, bool horizontal, uint32_t src_dim, bool flip)
{
	auto found = line_centres(img, fixed, horizontal);
	int missing = 0;
	double worst = 0;
	for (uint32_t k = 0; k * kGrid < src_dim; k++)
	{
		double expect = k * kGrid + (kLine - 1) / 2.0;
		if (flip)
			expect = src_dim - 1 - expect;
		double best = 1e9;
		for (double f: found)
			best = std::min(best, std::abs(f - expect));
		if (best > kGrid / 2)
			missing++;
		else
			worst = std::max(worst, best);
	}
	printf("%s: %zu lines found, %d missing, worst offset %.1f px\n", what, found.size(), missing, worst);
	CHECK(missing <= 1);  // the last periphery line may fall below threshold when averaged into 1:4 bands
	CHECK(worst <= 4.0); // the client stretches peripheral stream pixels up to 4x: nearest-sample error < 4 px
}

// upscaler: render scale 0.5 (Settings > VR "Render resolution"): the game renders a half-size grid (lines every
// 32 px, 2 px wide), the compositor upscales it to the headset's render size, and the headset must see the full-size
// grid at the same places as without the scale.
int64_t run(const char * label, bool wide, bool flip, const CompositorOptions * upscale = nullptr)
{
	// Quest 3 under WiVRn v26.9 (21:09 live log): render 1836x1924 per eye, stream 918x962 per eye
	const uint32_t eye_w = 1836, eye_h = 1924, out_w = 918, out_h = 962;
	const uint32_t div = upscale ? 2 : 1, rw = eye_w / div, rh = eye_h / div;
	IOSurfaceRef surf[2] = {};
	EyeSource src[2];
	if (wide)
	{
		surf[0] = grid_surface(2 * rw, rh, rw, kGrid / div, kLine / div);
		for (int e = 0; e < 2; e++)
			src[e] = {surf[0], uint32_t(MTLPixelFormatBGRA8Unorm), false, e * rw, 0, rw, rh, flip};
	}
	else
		for (int e = 0; e < 2; e++)
		{
			surf[e] = grid_surface(rw, rh, rw, kGrid / div, kLine / div);
			src[e] = {surf[e], uint32_t(MTLPixelFormatBGRA8Unorm), false, 0, 0, rw, rh, flip};
		}
	// Quest 3-like asymmetric per-eye FOV (radians: left, right, up, down)
	EyeFov fov[2] = {{-0.94f, 0.70f, 0.77f, -0.96f}, {-0.70f, 0.94f, 0.77f, -0.96f}};
	float eye_x[2] = {-0.032f, 0.032f};
	CompositorOptions opt = upscale ? *upscale : CompositorOptions{};
	if (upscale)
		opt.upscale_w = eye_w, opt.upscale_h = eye_h;
	EyeCompositor comp(out_w, out_h, opt);
	CVPixelBufferPoolRef pool = nv12_pool(out_w, out_h);
	CVPixelBufferRef out[2] = {};
	for (auto & b: out)
		CVPixelBufferPoolCreatePixelBuffer(nullptr, pool, &b);
	FoveationParams params[2];
	REQUIRE(comp.compose(src, fov, eye_x, out, params));
	if (upscale)
		CHECK(std::string(comp.last_upscaler()) == (opt.upscaler == CompositorOptions::Upscaler::metalfx ? "metalfx" : "bilinear"));
	else
		CHECK(std::string(comp.last_upscaler()).empty());
	// GPU cost: median of 20 more frames (the first one includes pipeline/scaler setup)
	std::vector<int64_t> gpu;
	for (int i = 0; i < 20; i++)
	{
		REQUIRE(comp.compose(src, fov, eye_x, out, params));
		gpu.push_back(comp.last_gpu_ns());
	}
	std::sort(gpu.begin(), gpu.end());
	printf("[%s] compose GPU p50 %.3f ms\n", label, gpu[10] / 1e6);
	for (int e = 0; e < 2; e++)
	{
		auto img = test::defoveate(out[e], params[e].x, params[e].y);
		printf("[%s] eye %d: params x %zu y %zu, defoveated %ux%u\n", label, e, params[e].x.size(), params[e].y.size(), img.w,
		       img.h);
		CHECK(img.w == eye_w and img.h == eye_h); // the client's image has the game's size, so the FOV maps 1:1
		char what[64];
		// rows / columns between grid lines: centre, and near the edges (strongest compression)
		for (uint32_t y: {eye_h / 2 + kGrid / 2, uint32_t(kGrid / 2 + 3 * kGrid), eye_h - 3 * kGrid})
		{
			snprintf(what, sizeof what, "[%s] eye %d row %u", label, e, y);
			check_axis(what, img, y - y % kGrid + kGrid / 2, true, eye_w, false);
		}
		for (uint32_t x: {eye_w / 2 + kGrid / 2, uint32_t(kGrid / 2 + 3 * kGrid), eye_w - 3 * kGrid})
		{
			snprintf(what, sizeof what, "[%s] eye %d column %u", label, e, x);
			// bottom-up source rows: the compositor turns them the right way up, so the headset's image is the grid
			// as the game meant it (row 0 at the top); the grid is not symmetric vertically (eye_h % 64 != 0)
			check_axis(what, img, x - x % kGrid + kGrid / 2, false, eye_h, flip);
		}
	}
	for (auto b: out)
		CVPixelBufferRelease(b);
	CVPixelBufferPoolRelease(pool);
	for (auto s: surf)
		if (s)
			CFRelease(s);
	return gpu[10];
}

// one uniform-colour 64x64 eye through the compositor; returns the centre luma
IOSurfaceRef flat_surface(uint8_t v, uint32_t n = 64, bool edge = false)
{
	NSDictionary * props = @{(id)kIOSurfaceWidth: @(n), (id)kIOSurfaceHeight: @(n), (id)kIOSurfaceBytesPerElement: @4,
	                         (id)kIOSurfacePixelFormat: @(uint32_t('BGRA'))};
	IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)props);
	IOSurfaceLock(s, 0, nullptr);
	auto * base = (uint8_t *)IOSurfaceGetBaseAddress(s);
	for (uint32_t y = 0; y < n; y++)
		for (uint32_t x = 0; x < n; x++)
		{
			uint8_t * p = base + y * IOSurfaceGetBytesPerRow(s) + x * 4;
			p[0] = p[1] = p[2] = edge ? (x < n / 2 ? 64 : 192) : v;
			p[3] = 255;
		}
	IOSurfaceUnlock(s, 0, nullptr);
	return s;
}

std::vector<uint8_t> luma_row(CompositorOptions opt, IOSurfaceRef s, bool srgb)
{
	const uint32_t n = 64;
	EyeCompositor comp(n, n, opt);
	CVPixelBufferPoolRef pool = nv12_pool(n, n);
	CVPixelBufferRef out[2] = {};
	for (auto & b: out)
		CVPixelBufferPoolCreatePixelBuffer(nullptr, pool, &b);
	EyeSource src[2] = {{s, uint32_t(MTLPixelFormatBGRA8Unorm), srgb, 0, 0, n, n, false},
	                    {s, uint32_t(MTLPixelFormatBGRA8Unorm), srgb, 0, 0, n, n, false}};
	EyeFov fov[2] = {{-0.8f, 0.8f, 0.8f, -0.8f}, {-0.8f, 0.8f, 0.8f, -0.8f}};
	float ex[2] = {-0.032f, 0.032f};
	FoveationParams params[2];
	std::vector<uint8_t> row;
	if (comp.compose(src, fov, ex, out, params))
	{
		CVPixelBufferLockBaseAddress(out[0], kCVPixelBufferLock_ReadOnly);
		auto * y = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(out[0], 0) + n / 2 * CVPixelBufferGetBytesPerRowOfPlane(out[0], 0);
		row.assign(y, y + n);
		CVPixelBufferUnlockBaseAddress(out[0], kCVPixelBufferLock_ReadOnly);
	}
	for (auto b: out)
		CVPixelBufferRelease(b);
	CVPixelBufferPoolRelease(pool);
	return row;
}

// sharpening: a flat image stays flat, an edge gets more contrast; force_srgb: an sRGB-encoded mid grey that the
// game's format did not mark sRGB comes out as itself, not brightened by a second sRGB encode
void check_sharpness_and_srgb()
{
	IOSurfaceRef flat = flat_surface(128), edge = flat_surface(0, 64, true);
	CompositorOptions sharp;
	sharp.sharpness = 1;
	auto f0 = luma_row({}, flat, true), f1 = luma_row(sharp, flat, true);
	REQUIRE(f0.size() == 64 and f1.size() == 64);
	CHECK(std::abs(int(f0[32]) - int(f1[32])) <= 1);
	auto e0 = luma_row({}, edge, true), e1 = luma_row(sharp, edge, true);
	int c0 = int(e0[32]) - int(e0[31]), c1 = int(e1[32]) - int(e1[31]); // the two pixels at the edge
	printf("sharpness: flat %u -> %u, edge contrast %d -> %d\n", f0[32], f1[32], c0, c1);
	CHECK(c1 > c0);
	CompositorOptions force;
	force.force_srgb = true;
	auto lin = luma_row({}, flat, false), forced = luma_row(force, flat, false), marked = luma_row({}, flat, true);
	printf("srgb: unmarked %u, forced %u, marked %u\n", lin[32], forced[32], marked[32]);
	CHECK(lin[32] > marked[32] + 30);             // unmarked sRGB data is encoded twice: washed out
	CHECK(std::abs(int(forced[32]) - int(marked[32])) <= 1);
	CFRelease(flat);
	CFRelease(edge);
}

struct Rgb
{
	uint8_t r, g, b; // sRGB-encoded
};
struct Rect
{
	uint32_t x, y, w, h;
};

// a w x h BGRA image in `bg` with each rect filled with its own colour (eye rects of a double-wide texture)
IOSurfaceRef rects_surface(uint32_t w, uint32_t h, Rgb bg, std::initializer_list<std::pair<Rect, Rgb>> fill)
{
	NSDictionary * props = @{(id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h), (id)kIOSurfaceBytesPerElement: @4,
	                         (id)kIOSurfacePixelFormat: @(uint32_t('BGRA'))};
	IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)props);
	IOSurfaceLock(s, 0, nullptr);
	auto * base = (uint8_t *)IOSurfaceGetBaseAddress(s);
	for (uint32_t y = 0; y < h; y++)
		for (uint32_t x = 0; x < w; x++)
		{
			Rgb c = bg;
			for (auto & [r, col]: fill)
				if (x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h)
					c = col;
			uint8_t * p = base + y * IOSurfaceGetBytesPerRow(s) + x * 4;
			p[0] = c.b, p[1] = c.g, p[2] = c.r, p[3] = 255;
		}
	IOSurfaceUnlock(s, 0, nullptr);
	return s;
}

// largest |Y - ref| over the luma plane and |Cb/Cr - ref| over the chroma plane of a buffer that must be one flat
// colour (BT.709 full range on the sRGB values, as the kernel encodes)
int flat_error(CVPixelBufferRef b, Rgb c)
{
	float r = c.r, g = c.g, bl = c.b;
	int ry = int(std::lround(0.2126f * r + 0.7152f * g + 0.0722f * bl));
	int rcb = int(std::lround(-0.1146f * r - 0.3854f * g + 0.5f * bl + 127.5f));
	int rcr = int(std::lround(0.5f * r - 0.4542f * g - 0.0458f * bl + 127.5f));
	int err = 0;
	CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
	for (int pl = 0; pl < 2; pl++)
	{
		auto * base = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b, pl);
		size_t bpr = CVPixelBufferGetBytesPerRowOfPlane(b, pl);
		for (size_t y = 0; y < CVPixelBufferGetHeightOfPlane(b, pl); y++)
			for (size_t x = 0; x < CVPixelBufferGetWidthOfPlane(b, pl); x++)
				if (pl == 0)
					err = std::max(err, std::abs(int(base[y * bpr + x]) - ry));
				else
					err = std::max({err, std::abs(int(base[y * bpr + 2 * x]) - rcb), std::abs(int(base[y * bpr + 2 * x + 1]) - rcr)});
	}
	CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
	return err;
}

// Upscale with eyes of different sizes: prepare_upscale() rebuilds the crop/upscale textures between the eyes, so the
// first eye's commands must keep theirs alive (a retained command buffer on this path). Each eye's flat colour must
// come out on its own output, frame after frame, on every pixel (luma and chroma within 1). Also a double-wide texture
// with the eyes as sub-rects (OpenVR texture bounds): side by side, offset from the top, a white border around them,
// in two colours, of equal and of different sizes; a wrong crop origin or a read past the eye's rect shows up as the
// other eye's colour or the border in the output. MetalFX on a device without it (forced through the test seam) falls
// back to the bilinear path, with the same result.
void check_upscale_mixed_eyes()
{
	const uint32_t n = 64;
	const Rgb grey200{200, 200, 200}, grey60{60, 60, 60}, white{255, 255, 255};
	const Rgb red{200, 60, 90}, blue{40, 170, 220};
	IOSurfaceRef bright = flat_surface(200, 40), dark = flat_surface(60, 48);
	IOSurfaceRef wide = rects_surface(84, 48, white, {{{0, 4, 40, 40}, red}, {{40, 4, 40, 40}, blue}});
	IOSurfaceRef wide_mixed = rects_surface(92, 52, white, {{{0, 4, 40, 40}, red}, {{40, 2, 46, 46}, blue}});
	struct Case
	{
		const char * name;
		EyeSource src[2];
		Rgb colour[2];
	} cases[] = {
		{"separate 40x40 + 48x48",
		 {{bright, uint32_t(MTLPixelFormatBGRA8Unorm), true, 0, 0, 40, 40, false},
		  {dark, uint32_t(MTLPixelFormatBGRA8Unorm), true, 0, 0, 48, 48, false}},
		 {grey200, grey60}},
		{"double-wide sub-rects 40x40 + 40x40",
		 {{wide, uint32_t(MTLPixelFormatBGRA8Unorm), true, 0, 4, 40, 40, false},
		  {wide, uint32_t(MTLPixelFormatBGRA8Unorm), true, 40, 4, 40, 40, false}},
		 {red, blue}},
		{"double-wide sub-rects 40x40 + 46x46",
		 {{wide_mixed, uint32_t(MTLPixelFormatBGRA8Unorm), true, 0, 4, 40, 40, false},
		  {wide_mixed, uint32_t(MTLPixelFormatBGRA8Unorm), true, 40, 2, 46, 46, false}},
		 {red, blue}},
	};
	struct Mode
	{
		CompositorOptions::Upscaler up;
		bool unsupported;
		const char * used;
	} modes[] = {{CompositorOptions::Upscaler::metalfx, false, "metalfx"},
	             {CompositorOptions::Upscaler::bilinear, false, "bilinear"},
	             {CompositorOptions::Upscaler::metalfx, true, "bilinear"}};
	for (auto & c: cases)
		for (auto m: modes)
		{
			EyeCompositor::test_force_metalfx_unsupported(m.unsupported);
			CompositorOptions opt;
			opt.upscaler = m.up;
			opt.upscale_w = opt.upscale_h = 96;
			EyeCompositor comp(n, n, opt);
			EyeCompositor::test_force_metalfx_unsupported(false);
			CVPixelBufferPoolRef pool = nv12_pool(n, n);
			EyeFov fov[2] = {{-0.8f, 0.8f, 0.8f, -0.8f}, {-0.8f, 0.8f, 0.8f, -0.8f}};
			float ex[2] = {-0.032f, 0.032f};
			FoveationParams params[2];
			int bad = 0, worst = 0;
			for (int i = 0; i < 20; i++)
			{
				CVPixelBufferRef out[2] = {};
				for (auto & b: out)
					CVPixelBufferPoolCreatePixelBuffer(nullptr, pool, &b);
				REQUIRE(out[0] and out[1]);
				bool ok = comp.compose(c.src, fov, ex, out, params);
				if (not ok)
					bad++;
				for (int e = 0; e < 2; e++)
				{
					if (ok) // a failed compose leaves the buffers unwritten
					{
						int err = flat_error(out[e], c.colour[e]);
						worst = std::max(worst, err);
						if (err > 1)
							bad++;
					}
					CVPixelBufferRelease(out[e]);
				}
			}
			printf("upscale %s (%s%s): %d bad of 40, worst pixel error %d\n", c.name, comp.last_upscaler(),
			       m.unsupported ? ", MetalFX unsupported" : "", bad, worst);
			CHECK(std::string(comp.last_upscaler()) == m.used);
			CHECK(bad == 0);
			CVPixelBufferPoolRelease(pool);
		}
	for (auto s: {bright, dark, wide, wide_mixed})
		CFRelease(s);
}

// The parameters (and the per-pixel source ranges) depend on the eye's x offset in head space. CompositorBridge
// derived it from stage-space x, which shrinks to 0 when the head turns 90 degrees: the foveation centre then moved
// with head yaw and the parameters were recomputed every frame.
void check_eye_x_stable()
{
	const float ipd = 0.064f;
	float prev[2] = {};
	for (int i = 0; i <= 8; i++)
	{
		float yaw = float(M_PI / 2) * i / 8;
		LinkFrame f{};
		for (int e = 0; e < 2; e++)
		{
			float off = (e ? 0.5f : -0.5f) * ipd;
			f.pose[e][0] = 0, f.pose[e][1] = std::sin(yaw / 2), f.pose[e][2] = 0, f.pose[e][3] = std::cos(yaw / 2);
			f.pose[e][4] = off * std::cos(yaw); // head x axis rotated by yaw about +y: (cos, 0, -sin)
			f.pose[e][5] = 1.6f;
			f.pose[e][6] = -off * std::sin(yaw);
		}
		float x[2];
		CompositorBridge::eye_offsets(f, x);
		if (i)
			CHECK(std::abs(x[0] - prev[0]) < 1e-6f and std::abs(x[1] - prev[1]) < 1e-6f);
		CHECK(std::abs(x[0] + ipd / 2) < 1e-4f and std::abs(x[1] - ipd / 2) < 1e-4f);
		prev[0] = x[0], prev[1] = x[1];
	}
	printf("eye x offsets independent of head yaw: %s\n", g_failures ? "no" : "yes");
}

// CPU reference matching WiVRn foveation.comp + BT.709 full-range NV12, verifying GPU kernel & texture cache accuracy.
void check_pixel_accuracy()
{
	auto srgb_to_lin = [](float c) -> float {
		return c <= 0.04045f ? c / 12.92f : std::pow((c + 0.055f) / 1.055f, 2.4f);
	};
	auto lin_to_srgb = [](float v) -> float {
		v = std::clamp(v, 0.0f, 1.0f);
		return v < 0.0031308f ? 12.92f * v : 1.055f * std::pow(v, 1.0f / 2.4f) - 0.055f;
	};
	auto verify_case = [&](const char * name, uint32_t sw, uint32_t sh, uint32_t ow, uint32_t oh, bool srgb, bool flip,
	                       float sharpness, bool wide, bool f16) {
		uint32_t tex_w = wide ? 2 * sw : sw;
		NSDictionary * props = @{
			(id)kIOSurfaceWidth: @(tex_w),
			(id)kIOSurfaceHeight: @(sh),
			(id)kIOSurfaceBytesPerElement: @(f16 ? 8 : 4),
			(id)kIOSurfacePixelFormat: @(uint32_t(f16 ? 'RGhA' : 'BGRA')),
		};
		IOSurfaceRef surf = IOSurfaceCreate((__bridge CFDictionaryRef)props);
		IOSurfaceLock(surf, 0, nullptr);
		auto * base = (uint8_t *)IOSurfaceGetBaseAddress(surf);
		size_t bpr = IOSurfaceGetBytesPerRow(surf);
		std::vector<float> img_rgb(tex_w * sh * 3);
		for (uint32_t y = 0; y < sh; y++)
		{
			for (uint32_t x = 0; x < tex_w; x++)
			{
				uint8_t r = uint8_t((x * 13 + y * 7) % 256);
				uint8_t g = uint8_t((x * 5 + y * 19 + 40) % 256);
				uint8_t b = uint8_t((x * 23 + y * 3 + 90) % 256);
				if (f16)
				{
					auto * fp = reinterpret_cast<__fp16 *>(base + y * bpr + x * 8);
					float rf = r / 255.0f, gf = g / 255.0f, bf = b / 255.0f;
					fp[0] = __fp16(rf);
					fp[1] = __fp16(gf);
					fp[2] = __fp16(bf);
					fp[3] = __fp16(1.0f);
					img_rgb[(y * tex_w + x) * 3 + 0] = float(fp[0]);
					img_rgb[(y * tex_w + x) * 3 + 1] = float(fp[1]);
					img_rgb[(y * tex_w + x) * 3 + 2] = float(fp[2]);
				}
				else
				{
					uint8_t * p = base + y * bpr + x * 4;
					p[0] = b;
					p[1] = g;
					p[2] = r;
					p[3] = 255;
					float rf = r / 255.0f, gf = g / 255.0f, bf = b / 255.0f;
					img_rgb[(y * tex_w + x) * 3 + 0] = srgb ? srgb_to_lin(rf) : rf;
					img_rgb[(y * tex_w + x) * 3 + 1] = srgb ? srgb_to_lin(gf) : gf;
					img_rgb[(y * tex_w + x) * 3 + 2] = srgb ? srgb_to_lin(bf) : bf;
				}
			}
		}
		IOSurfaceUnlock(surf, 0, nullptr);

		CompositorOptions opt;
		opt.sharpness = sharpness;
		EyeCompositor comp(ow, oh, opt);
		CVPixelBufferPoolRef pool = nv12_pool(ow, oh);
		CVPixelBufferRef out[2] = {};
		for (auto & b: out)
			CVPixelBufferPoolCreatePixelBuffer(nullptr, pool, &b);
		uint32_t fmt = uint32_t(f16 ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm);
		EyeSource src[2] = {
			{surf, fmt, srgb, 0, 0, sw, sh, flip},
			{surf, fmt, srgb, wide ? sw : 0, 0, sw, sh, flip},
		};
		EyeFov fov[2] = {{-0.94f, 0.70f, 0.77f, -0.96f}, {-0.70f, 0.94f, 0.77f, -0.96f}};
		float ex[2] = {-0.032f, 0.032f};
		FoveationParams params[2];
		// Run twice to exercise cached IOSurface/NV12 textures
		REQUIRE(comp.compose(src, fov, ex, out, params));
		REQUIRE(comp.compose(src, fov, ex, out, params));

		int max_y_err = 0, max_c_err = 0;
		for (int e = 0; e < 2; e++)
		{
			auto bx = foveation_boundaries(params[e].x, false, src[e].x, sw, ow);
			auto by = foveation_boundaries(params[e].y, flip, src[e].y, sh, oh);
			CVPixelBufferLockBaseAddress(out[e], kCVPixelBufferLock_ReadOnly);
			auto * y_ptr = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(out[e], 0);
			auto * c_ptr = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(out[e], 1);
			size_t y_bpr = CVPixelBufferGetBytesPerRowOfPlane(out[e], 0);
			size_t c_bpr = CVPixelBufferGetBytesPerRowOfPlane(out[e], 1);
			std::vector<float> cb_grid(ow * oh, 0.5f), cr_grid(ow * oh, 0.5f);
			for (uint32_t iy = 0; iy < oh; iy++)
			{
				uint32_t ymin = std::min(by[iy], by[iy + 1]), ymax = std::max(by[iy], by[iy + 1]);
				uint32_t ystep = std::max((ymax - ymin + 3u) / 4u, 1u);
				for (uint32_t ix = 0; ix < ow; ix++)
				{
					uint32_t xmin = std::min(bx[ix], bx[ix + 1]), xmax = std::max(bx[ix], bx[ix + 1]);
					uint32_t xstep = std::max((xmax - xmin + 3u) / 4u, 1u);
					float col[3]{};
					uint32_t cnt = 0;
					for (uint32_t y = ymin; y < ymax; y += ystep)
						for (uint32_t x = xmin; x < xmax; x += xstep)
						{
							for (int k = 0; k < 3; k++)
								col[k] += img_rgb[(y * tex_w + x) * 3 + k];
							cnt++;
						}
					for (int k = 0; k < 3; k++)
						col[k] /= std::max(cnt, 1u);
					if (sharpness > 0)
					{
						int xm = int(xmin + xmax) / 2, ym = int(ymin + ymax) / 2;
						auto samp = [&](int sx, int sy, int k) {
							sx = std::clamp(sx, int(src[e].x), int(src[e].x + sw) - 1);
							sy = std::clamp(sy, int(src[e].y), int(src[e].y + sh) - 1);
							return img_rgb[(sy * tex_w + sx) * 3 + k];
						};
						for (int k = 0; k < 3; k++)
						{
							float n = samp(int(xmin) - 1, ym, k) + samp(int(xmax), ym, k) +
							          samp(xm, int(ymin) - 1, k) + samp(xm, int(ymax), k);
							col[k] = std::clamp(col[k] + sharpness * (col[k] - n / 4.0f), 0.0f, 1.0f);
						}
					}
					float rr = lin_to_srgb(col[0]), gg = lin_to_srgb(col[1]), bb = lin_to_srgb(col[2]);
					float yy = 0.2126f * rr + 0.7152f * gg + 0.0722f * bb;
					float cb = -0.1146f * rr - 0.3854f * gg + 0.5f * bb + 0.5f;
					float cr = 0.5f * rr - 0.4542f * gg - 0.0458f * bb + 0.5f;
					cb_grid[iy * ow + ix] = cb;
					cr_grid[iy * ow + ix] = cr;
					int ref_y = int(std::lround(std::clamp(yy, 0.0f, 1.0f) * 255.0f));
					max_y_err = std::max(max_y_err, std::abs(int(y_ptr[iy * y_bpr + ix]) - ref_y));
				}
			}
			for (uint32_t cy = 0; cy < oh / 2; cy++)
			{
				for (uint32_t cx = 0; cx < ow / 2; cx++)
				{
					float cb = 0.25f * (cb_grid[(2 * cy) * ow + 2 * cx] + cb_grid[(2 * cy) * ow + 2 * cx + 1] +
					                    cb_grid[(2 * cy + 1) * ow + 2 * cx] + cb_grid[(2 * cy + 1) * ow + 2 * cx + 1]);
					float cr = 0.25f * (cr_grid[(2 * cy) * ow + 2 * cx] + cr_grid[(2 * cy) * ow + 2 * cx + 1] +
					                    cr_grid[(2 * cy + 1) * ow + 2 * cx] + cr_grid[(2 * cy + 1) * ow + 2 * cx + 1]);
					int ref_cb = int(std::lround(std::clamp(cb, 0.0f, 1.0f) * 255.0f));
					int ref_cr = int(std::lround(std::clamp(cr, 0.0f, 1.0f) * 255.0f));
					max_c_err = std::max(max_c_err, std::abs(int(c_ptr[cy * c_bpr + 2 * cx]) - ref_cb));
					max_c_err = std::max(max_c_err, std::abs(int(c_ptr[cy * c_bpr + 2 * cx + 1]) - ref_cr));
				}
			}
			CVPixelBufferUnlockBaseAddress(out[e], kCVPixelBufferLock_ReadOnly);
		}
		printf("pixel accuracy [%s]: max_y_err=%d max_c_err=%d\n", name, max_y_err, max_c_err);
		CHECK(max_y_err <= 1 and max_c_err <= 1);
		for (auto b: out)
			CVPixelBufferRelease(b);
		CVPixelBufferPoolRelease(pool);
		CFRelease(surf);
	};

	verify_case("id_srgb", 128, 128, 128, 128, true, false, 0.0f, false, false);
	verify_case("id_srgb_flip_wide", 128, 128, 128, 128, true, true, 0.0f, true, false);
	verify_case("id_srgb_sharp", 128, 128, 128, 128, true, false, 0.5f, false, false);
	verify_case("id_lin8", 128, 128, 128, 128, false, false, 0.0f, false, false);
	verify_case("id_f16", 128, 128, 128, 128, false, false, 0.0f, false, true);
	verify_case("fov_srgb", 256, 256, 128, 128, true, false, 0.0f, false, false);
	verify_case("fov_lin8", 256, 256, 128, 128, false, false, 0.0f, false, false);
	verify_case("fov_srgb_odd_chroma", 260, 260, 130, 130, true, false, 0.0f, false, false);
	verify_case("fov_srgb_sharp_odd_flip", 260, 260, 130, 130, true, true, 0.75f, false, false);
	verify_case("fov_srgb_sharp_flip_wide", 256, 256, 128, 128, true, true, 0.5f, true, false);
	verify_case("fov_srgb_4x", 512, 512, 128, 128, true, false, 0.0f, false, false);
	verify_case("fov_f16", 256, 256, 128, 128, false, false, 0.0f, false, true);
}
} // namespace

int main()
{
	@autoreleasepool
	{
		check_eye_x_stable();
		check_pixel_accuracy();
		int64_t base = run("separate", false, false);
		CompositorOptions fx, bl;
		bl.upscaler = CompositorOptions::Upscaler::bilinear;
		int64_t t_fx = run("scale 0.5 metalfx", false, false, &fx);
		int64_t t_bl = run("scale 0.5 bilinear", true, true, &bl);
		printf("upscale cost over the plain compose: metalfx +%.3f ms, bilinear +%.3f ms (both eyes)\n",
		       (t_fx - base) / 1e6, (t_bl - base) / 1e6);
		check_sharpness_and_srgb();
		check_upscale_mixed_eyes();
		run("double-wide", true, false);
		run("bottom-up", false, true);
	}
	return test_result("foveation_geometry");
}
