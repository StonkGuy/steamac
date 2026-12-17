// SPDX-License-Identifier: GPL-3.0-or-later
// Per-eye Metal compositor: foveation (WiVRn's algorithm and parameters) and RGB -> YCbCr 4:2:0 into the
// encoder's '420f' (NV12 full range) CVPixelBuffer. The kernel is a Metal Shading Language port of WiVRn
// v26.9 server/compositor/shaders/foveation.comp (GPL-3.0-or-later; Collabora BSL-1.0 parts): same source
// ranges, same sRGB encode and BT.709 matrix. The chroma 2x2 average uses threadgroup memory instead of
// subgroup shuffles (identical result: WiVRn's 8x8 lane swizzle groups 2x2 quads).
#pragma once
#include "foveation_params.h"
#include <CoreVideo/CoreVideo.h>
#include <IOSurface/IOSurface.h>
#include <cstdint>
#include <functional>
#include <memory>
#include <span>

namespace vrhost
{
struct EyeSource
{
	IOSurfaceRef surface;  // eye image (vrlink swapchain image)
	uint32_t pixel_format; // MTLPixelFormat of the surface
	bool srgb;             // data gamma encoded: sampled through the _sRGB view (linear), as WiVRn samples
	uint32_t x, y, w, h;   // sub-rect
	bool flip_y;
};

// Machine-side image options (Settings > VR "Quality"): the game may render below the headset's size (render scale,
// WivrnConfig) and is upscaled here to `upscale_w x upscale_h` before foveation; sharpening in the foveation pass.
struct CompositorOptions
{
	enum class Upscaler
	{
		metalfx,  // MetalFX spatial scaler (MTLFXSpatialScaler); bilinear where the device does not support it
		bilinear, // MPSImageBilinearScale
	} upscaler = Upscaler::metalfx;
	uint32_t upscale_w = 0, upscale_h = 0; // 0 = never upscale (eyes larger than this are not touched)
	float sharpness = 0;                   // 0..1, unsharp mask strength in the foveation pass
	// Decode every 8-bit RGBA/BGRA eye image as sRGB, also when the game's format did not say so (DXGI *_TYPELESS
	// swapchains that hold sRGB data): fixes a washed-out picture; wrong for a game that really submits linear data.
	bool force_srgb = false;
	// Virtual Desktop's fixed foveated encoding instead of WiVRn's (vd_foveation_boundaries); no parameters are sent
	bool vd_foveation = false;
};

class EyeCompositor
{
public:
	// out_w/out_h: encoded eye size (the encoder's configured size)
	EyeCompositor(uint32_t out_w, uint32_t out_h, CompositorOptions = {});
	// The upscaler of the last compose(): "metalfx", "bilinear" or "" (none)
	const char * last_upscaler() const;
	~EyeCompositor();
	EyeCompositor(const EyeCompositor &) = delete;
	EyeCompositor & operator=(const EyeCompositor &) = delete;

	// Encodes both eyes and waits for the GPU (the encoder reads the buffers right after). out[i] must be
	// '420f' IOSurface-backed CVPixelBuffers of out_w x out_h (VtEncoder::pool()). Returns false on error.
	// params[i] receives the foveation parameters to send to the headset with the frame.
	struct ComposeFence
	{
		void * wait_event = nullptr; // id<MTLSharedEvent>
		uint64_t wait_value = 0;
		void * signal_event[2] = {}; // optional id<MTLSharedEvent> per eye
		uint64_t signal_value[2] = {};
	};
	using AsyncDone = std::function<void(bool ok, int64_t gpu_ns)>;
	using AsyncDoneFn = void (*)(void * ctx, bool ok, int64_t gpu_ns);

	// Encodes both eyes and waits for the GPU (out[1] == nullptr writes side-by-side stereo 2*out_w x out_h into out[0]).
	bool compose(const EyeSource src[2], const EyeFov fov[2], const float eye_x[2], CVPixelBufferRef out[2],
	             FoveationParams params[2]);
	void compose_async(const EyeSource src[2], const EyeFov fov[2], const float eye_x[2], CVPixelBufferRef out[2],
	                   FoveationParams params[2], const ComposeFence & fence, AsyncDone done);
	void compose_async(const EyeSource src[2], const EyeFov fov[2], const float eye_x[2], CVPixelBufferRef out[2],
	                   std::shared_ptr<const FoveationParams> params[2], const ComposeFence & fence, AsyncDone done);
	void compose_async(const EyeSource src[2], const EyeFov fov[2], const float eye_x[2], CVPixelBufferRef out[2],
	                   std::shared_ptr<const FoveationParams> params[2], const ComposeFence & fence,
	                   AsyncDoneFn done_fn, void * done_ctx);
	void drop_surfaces(std::span<const IOSurfaceID> sids);
	void wait_idle();

	// GPU time of the last compose() in ns (MTLCommandBuffer GPUEndTime - GPUStartTime)
	int64_t last_gpu_ns() const;

	// Eye-image IOSurfaces currently mapped as Metal textures (at most 24; one per surface and view format). A
	// mapping unused for 16 compose() calls is dropped (the game replaced its swapchain).
	size_t cached_inputs() const;

	// Output buffers whose Metal textures came from the cache (the encoder's pool handed back a buffer this compositor
	// wrote before) vs. ones mapped anew, since construction
	struct OutCacheStats
	{
		uint64_t hits = 0, misses = 0;
	};
	OutCacheStats out_cache_stats() const;

	// Test seam: compositors made from now on act as if the device had no MetalFX spatial scaler (bilinear fallback).
	static void test_force_metalfx_unsupported(bool);

private:
	struct impl;
	std::unique_ptr<impl> p;
};
} // namespace vrhost
