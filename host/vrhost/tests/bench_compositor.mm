// SPDX-License-Identifier: GPL-3.0-or-later
// Compositor benchmark: EyeCompositor::compose() (both eyes) at the stream configurations the host runs, as wall time
// (CPU, includes the wait for the GPU) and GPU time (MTLCommandBuffer GPUEndTime - GPUStartTime), p50 and p99.
// Not a default ctest (it takes ~20 s and measures, it does not check): run it directly, or `ctest -C Bench -L bench`.
// Each eye has a swapchain of 3 images that the frames cycle through (as a game submits them); output buffers come
// from a '420f' pool like the encoder's; frames are paced at 90 Hz by default (--interval-us 0: back to back).
//   bench_compositor [--frames N] [--warmup N] [--interval-us N] [--only SUBSTRING]
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "compositor/eye_compositor.h"
#include "compositor/vrlink_server.h"

#include <CoreVideo/CoreVideo.h>
#include <IOSurface/IOSurface.h>
#include <algorithm>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <time.h>
#include <unistd.h>
#include <vector>

using namespace vrhost;

namespace
{
int64_t now_ns()
{
	return int64_t(clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
}

// a BGRA image with detail everywhere (gradients and a grid), w wide; eye_w: each eye's width (double-wide)
IOSurfaceRef eye_surface(uint32_t w, uint32_t h, uint32_t eye_w, int seed)
{
	NSDictionary * props = @{(id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h), (id)kIOSurfaceBytesPerElement: @4,
	                         (id)kIOSurfacePixelFormat: @(uint32_t('BGRA'))};
	IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)props);
	IOSurfaceLock(s, 0, nullptr);
	auto * base = (uint8_t *)IOSurfaceGetBaseAddress(s);
	size_t bpr = IOSurfaceGetBytesPerRow(s);
	for (uint32_t y = 0; y < h; y++)
		for (uint32_t x = 0; x < w; x++)
		{
			uint32_t ex = x % eye_w;
			bool line = (ex % 64) < 2 or (y % 64) < 2;
			uint8_t * p = base + y * bpr + x * 4;
			p[0] = line ? 255 : uint8_t(ex * 255 / eye_w);
			p[1] = line ? 255 : uint8_t(y * 255 / h);
			p[2] = line ? 255 : uint8_t((ex + y + 40 * seed) & 255);
			p[3] = 255;
		}
	IOSurfaceUnlock(s, 0, nullptr);
	return s;
}

struct Workload
{
	const char * name;
	uint32_t src_w, src_h; // per eye
	uint32_t out_w, out_h;
	bool wide; // both eyes side by side in one texture
	CompositorOptions opt;
	const char * upscaler; // expected last_upscaler()
	bool sbs = false;
	bool fence_single_ev = false;
	bool rotate_yaw = false;
};

double pct(std::vector<double> v, double q)
{
	std::sort(v.begin(), v.end());
	size_t i = size_t(std::ceil(q * v.size()));
	return v[std::min(v.size() - 1, i ? i - 1 : 0)];
}

bool run(const Workload & w, int frames, int warmup, int64_t interval_ns)
{
	const int images = 3;
	std::vector<IOSurfaceRef> surf;
	for (int i = 0; i < (w.wide ? 1 : 2) * images; i++)
		surf.push_back(eye_surface(w.wide ? 2 * w.src_w : w.src_w, w.src_h, w.src_w, i));
	EyeCompositor comp(w.out_w, w.out_h, w.opt);
	NSDictionary * attrs = @{
		(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
		(id)kCVPixelBufferWidthKey: @(w.sbs ? w.out_w * 2 : w.out_w),
		(id)kCVPixelBufferHeightKey: @(w.out_h),
		(id)kCVPixelBufferIOSurfacePropertiesKey: @{},
		(id)kCVPixelBufferMetalCompatibilityKey: @YES,
	};
	CVPixelBufferPoolRef pool = nullptr;
	CVPixelBufferPoolCreate(nullptr, nullptr, (__bridge CFDictionaryRef)attrs, &pool);
	id<MTLDevice> dev = w.fence_single_ev ? MTLCreateSystemDefaultDevice() : nil;
	id<MTLSharedEvent> sig_ev = dev ? [dev newSharedEvent] : nil;
	// Quest 3-like asymmetric per-eye FOV (radians: left, right, up, down)
	EyeFov fov[2] = {{-0.94f, 0.70f, 0.77f, -0.96f}, {-0.70f, 0.94f, 0.77f, -0.96f}};
	float ex[2] = {-0.032f, 0.032f};
	FoveationParams params[2];
	std::vector<double> wall, gpu, cpu;
	bool ok = true;
	int64_t next = now_ns();
	for (int i = 0; i < warmup + frames and ok; i++)
	{
		if (interval_ns > 0)
		{
			int64_t t = now_ns();
			if (next > t)
				usleep(useconds_t((next - t) / 1000));
			next += interval_ns;
		}
		@autoreleasepool
		{
			EyeSource src[2];
			int img = i % images;
			for (int e = 0; e < 2; e++)
				src[e] = w.wide ? EyeSource{surf[img], uint32_t(MTLPixelFormatBGRA8Unorm), true, e * w.src_w, 0, w.src_w, w.src_h, false}
				                : EyeSource{surf[2 * img + e], uint32_t(MTLPixelFormatBGRA8Unorm), true, 0, 0, w.src_w, w.src_h, false};
			if (w.rotate_yaw)
			{
				float yaw = float(i) * 0.03f;
				float half = 0.032f;
				LinkFrame lf{};
				lf.pose[0][4] = -half * std::cos(yaw);
				lf.pose[0][6] = half * std::sin(yaw);
				lf.pose[1][4] = half * std::cos(yaw);
				lf.pose[1][6] = -half * std::sin(yaw);
				CompositorBridge::eye_offsets(lf, ex);
			}
			CVPixelBufferRef out[2] = {};
			CVPixelBufferPoolCreatePixelBuffer(nullptr, pool, &out[0]);
			if (!w.sbs)
				CVPixelBufferPoolCreatePixelBuffer(nullptr, pool, &out[1]);
			int64_t t0 = now_ns();
			if (w.fence_single_ev)
			{
				EyeCompositor::ComposeFence fence{};
				fence.signal_event[0] = (__bridge void *)sig_ev;
				fence.signal_value[0] = uint64_t(i + 1);
				std::mutex m;
				std::condition_variable cv;
				bool finished = false;
				bool async_ok = false;
				comp.compose_async(src, fov, ex, out, params, fence, [&](bool res, int64_t) {
					{
						std::lock_guard l(m);
						async_ok = res;
						finished = true;
					}
					cv.notify_one();
				});
				std::unique_lock l(m);
				cv.wait(l, [&] { return finished; });
				ok = out[0] and (w.sbs or out[1]) and async_ok;
			}
			else
			{
				ok = out[0] and (w.sbs or out[1]) and comp.compose(src, fov, ex, out, params);
			}
			int64_t t1 = now_ns();
			for (auto b: out)
				if (b)
					CVPixelBufferRelease(b);
			if (i >= warmup)
			{
				wall.push_back((t1 - t0) / 1e3);
				gpu.push_back(comp.last_gpu_ns() / 1e3);
				cpu.push_back(wall.back() - gpu.back());
			}
		}
	}
	if (not ok)
		fprintf(stderr, "%s: compose failed\n", w.name);
	else if (strcmp(comp.last_upscaler(), w.upscaler) != 0)
	{
		fprintf(stderr, "%s: upscaler \"%s\", expected \"%s\"\n", w.name, comp.last_upscaler(), w.upscaler);
		ok = false;
	}
	else
		printf("%-26s %6d %9.1f %9.1f %9.1f %9.1f %9.1f   %zux%zu  %s\n", w.name, frames, pct(wall, .5), pct(wall, .99),
		       pct(gpu, .5), pct(gpu, .99), pct(cpu, .5), params[0].x.size(), params[0].y.size(),
		       *w.upscaler ? w.upscaler : "-");
	fflush(stdout);
	CVPixelBufferPoolRelease(pool);
	for (auto s: surf)
		CFRelease(s);
	return ok;
}
} // namespace

int main(int argc, char ** argv)
{
	int frames = 300, warmup = 30;
	int64_t interval_ns = 1'000'000'000 / 90;
	std::string only;
	for (int i = 1; i < argc; i++)
	{
		std::string a = argv[i];
		if (a == "--frames" and i + 1 < argc)
			frames = std::max(1, atoi(argv[++i]));
		else if (a == "--warmup" and i + 1 < argc)
			warmup = std::max(0, atoi(argv[++i]));
		else if (a == "--interval-us" and i + 1 < argc)
			interval_ns = int64_t(std::max(0, atoi(argv[++i]))) * 1000;
		else if (a == "--only" and i + 1 < argc)
			only = argv[++i];
		else
		{
			fprintf(stderr, "usage: %s [--frames N] [--warmup N] [--interval-us N] [--only SUBSTRING]\n", argv[0]);
			return 2;
		}
	}
	CompositorOptions plain, vd, mfx, bilinear;
	vd.vd_foveation = true;
	mfx.upscale_w = bilinear.upscale_w = 1836;
	mfx.upscale_h = bilinear.upscale_h = 1924;
	bilinear.upscaler = CompositorOptions::Upscaler::bilinear;
	const Workload all[] = {
		// WiVRn at the Quest 3 render size, 1:1 (no foveation): the identity kernel
		{"identity_1836x1924_srgb", 1836, 1924, 1836, 1924, false, plain, ""},
		// WiVRn foveation to the Quest 3 WiVRn stream size
		{"wivrn_fov_1836->918", 1836, 1924, 918, 962, false, plain, ""},
		{"wivrn_fov_fence_yaw", 1836, 1924, 918, 962, false, plain, "", false, true, true},
		// Virtual Desktop fixed foveated encoding (render 1.5x the stream)
		{"vd_fov_1728->1152", 1728, 1824, 1152, 1216, false, vd, ""},
		{"vd_fov_1728->1152_sbs", 1728, 1824, 1152, 1216, false, vd, "", true, true, true},
		// render scale 0.5: MetalFX up to the render size, then WiVRn foveation
		{"mfx_918->1836->918", 918, 962, 918, 962, false, mfx, "metalfx"},
		{"mfx_918->1836->918_wide", 918, 962, 918, 962, true, mfx, "metalfx"},
		{"bilinear_918->1836->918", 918, 962, 918, 962, false, bilinear, "bilinear"},
	};
	printf("compose() both eyes, %d frames after %d warm-up, interval %.0f us; times in us\n", frames, warmup,
	       interval_ns / 1e3);
	printf("%-26s %6s %9s %9s %9s %9s %9s   %s\n", "workload", "frames", "wall p50", "wall p99", "gpu p50", "gpu p99",
	       "cpu p50", "params  upscaler");
	bool ok = true;
	@autoreleasepool
	{
		for (auto & w: all)
			if (only.empty() or std::string(w.name).find(only) != std::string::npos)
				ok &= run(w, frames, warmup, interval_ns);
	}
	return ok ? 0 : 1;
}
