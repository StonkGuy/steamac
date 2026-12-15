// SPDX-License-Identifier: GPL-3.0-or-later
// EyeCompositor's IOSurface -> MTLTexture cache across a swapchain replacement (a game restart): the mappings of the
// old surfaces are dropped once the new ones are in use, instead of holding the old images' memory (up to 24 eye
// images, ~85 MB at 8-bit 1836x1924) until LRU reuse, which never came when the new set fit in the free slots. The
// cache stays bounded at 24 entries with more surfaces than that.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "check.h"
#include "compositor/eye_compositor.h"

#include <CoreVideo/CoreVideo.h>
#include <IOSurface/IOSurface.h>
#include <algorithm>
#include <cstdio>
#include <memory>
#include <vector>

using namespace vrhost;

namespace
{
constexpr uint32_t kSize = 64;

IOSurfaceRef eye_surface()
{
	NSDictionary * props = @{(id)kIOSurfaceWidth: @(kSize), (id)kIOSurfaceHeight: @(kSize),
	                         (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfacePixelFormat: @(uint32_t('BGRA'))};
	return IOSurfaceCreate((__bridge CFDictionaryRef)props);
}

// a swapchain of `images` surfaces per eye
struct Chain
{
	std::vector<IOSurfaceRef> eye[2];
	explicit Chain(int images)
	{
		for (auto & v: eye)
			for (int i = 0; i < images; i++)
				v.push_back(eye_surface());
	}
	~Chain()
	{
		for (auto & v: eye)
			for (auto s: v)
				CFRelease(s);
	}
	// held by someone else than this test (the compositor's MTLTextures retain their IOSurface)
	bool retained() const
	{
		for (auto & v: eye)
			for (auto s: v)
				if (CFGetRetainCount(s) > 1)
					return true;
		return false;
	}
};

struct Rig
{
	EyeCompositor comp{kSize, kSize};
	CVPixelBufferPoolRef pool = nullptr;
	CVPixelBufferRef out[2] = {};
	Rig()
	{
		NSDictionary * attrs = @{
			(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
			(id)kCVPixelBufferWidthKey: @(kSize),
			(id)kCVPixelBufferHeightKey: @(kSize),
			(id)kCVPixelBufferIOSurfacePropertiesKey: @{},
			(id)kCVPixelBufferMetalCompatibilityKey: @YES,
		};
		CVPixelBufferPoolCreate(nullptr, nullptr, (__bridge CFDictionaryRef)attrs, &pool);
		for (auto & b: out)
			CVPixelBufferPoolCreatePixelBuffer(nullptr, pool, &b);
	}
	~Rig()
	{
		for (auto b: out)
			CVPixelBufferRelease(b);
		CVPixelBufferPoolRelease(pool);
	}
	// `n` frames cycling through the chain's images like a game does
	void frames(const Chain & c, int n, int first = 0)
	{
		EyeFov fov[2] = {{-0.8f, 0.8f, 0.8f, -0.8f}, {-0.8f, 0.8f, 0.8f, -0.8f}};
		float ex[2] = {-0.032f, 0.032f};
		FoveationParams params[2];
		for (int i = 0; i < n; i++)
		{
			EyeSource src[2];
			for (int e = 0; e < 2; e++)
			{
				// sRGB data in an 8-bit format: two views (sRGB and raw unorm) per surface
				src[e] = {c.eye[e][(first + i) % c.eye[e].size()], uint32_t(MTLPixelFormatBGRA8Unorm), true, 0, 0, kSize, kSize,
				          false};
			}
			REQUIRE(comp.compose(src, fov, ex, out, params));
		}
	}
};

void check_swapchain_replaced()
{
	Rig rig;
	auto old_chain = std::make_unique<Chain>(3);
	rig.frames(*old_chain, 30);
	size_t live = rig.comp.cached_inputs();
	printf("3 images per eye: %zu mappings\n", live);
	CHECK(live == 12); // 2 eyes x 3 images x 2 views
	bool old_retained = old_chain->retained();
	CHECK(old_retained);

	// the game restarts: a new swapchain, the old one is never submitted again
	Chain new_chain(3);
	rig.frames(new_chain, 1);
	CHECK(rig.comp.cached_inputs() == 16); // the old images are not dropped on the first new frame
	rig.frames(new_chain, 29);
	size_t after = rig.comp.cached_inputs();
	printf("after the swapchain replacement: %zu mappings (12 = only the new swapchain's)\n", after);
	CHECK(after == 12);
	// the old surfaces' memory is no longer held by the compositor
	printf("old surfaces retained by the compositor: before %s, after %s\n", old_retained ? "yes" : "no",
	       old_chain->retained() ? "yes" : "no");
	CHECK(not old_chain->retained());

	// a game that keeps submitting one image (paused): its mapping stays
	Chain one(1);
	rig.frames(one, 40);
	CHECK(rig.comp.cached_inputs() == 4);
}

void check_bounded()
{
	Rig rig;
	Chain many(16); // 32 surfaces, 64 views: more than the cache holds
	size_t most = 0;
	for (int i = 0; i < 64; i++)
	{
		rig.frames(many, 1, i);
		most = std::max(most, rig.comp.cached_inputs());
	}
	printf("16 images per eye: at most %zu mappings\n", most);
	CHECK(most == 24);
}
} // namespace

int main()
{
	@autoreleasepool
	{
		check_swapchain_replaced();
		check_bounded();
	}
	return test_result("compositor_cache");
}
