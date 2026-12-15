// SPDX-License-Identifier: GPL-3.0-or-later
// libFuzzer target: VR link validation helpers (vrlink_validate.h) fed by untrusted vm-side structs
// (VRL_SWAPCHAIN, VRL_SUBMIT) and IOSurface dimensions.
// Build (Homebrew LLVM; Apple clang has no libFuzzer), from host/vrhost:
//   clang++ -std=c++23 -g -O1 -fsanitize=fuzzer,address,undefined -Isrc -Iinclude \
//     tests/fuzz/fuzz_vrlink_validate.cpp -o fuzz_vrlink_validate
#include "compositor/vrlink_validate.h"

#include <cstddef>
#include <cstdint>
#include <cstring>

extern "C" int LLVMFuzzerTestOneInput(const uint8_t * data, size_t size)
{
	struct Input
	{
		vrl_swapchain sc;
		vrl_submit sub;
		size_t surf_w, surf_h, surf_bpe;
	} in{};
	if (size < sizeof in)
		return 0;
	memcpy(&in, data, sizeof in);
	bool ok = vrhost::vrl_swapchain_ok(in.sc);
	ok ^= vrhost::vrl_surface_ok(in.sc, in.surf_w, in.surf_h, in.surf_bpe);
	ok ^= vrhost::vrl_eye_rect_ok(in.sub.eye[0], in.sc);
	ok ^= vrhost::vrl_eye_rect_ok(in.sub.eye[1], in.sc);
	ok ^= vrhost::vrl_fov_ok(in.sub.fov[0]);
	ok ^= vrhost::vrl_fov_ok(in.sub.fov[1]);
	ok ^= vrhost::vrl_poses_ok(in.sub);
	volatile bool sink = ok;
	(void)sink;
	return 0;
}
