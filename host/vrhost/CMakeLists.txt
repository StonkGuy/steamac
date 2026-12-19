# SPDX-License-Identifier: GPL-3.0-or-later
# steamac-vrhost: Mac-native VR host (WiVRn-compatible server). A separate executable from steamac-vm because it
# contains GPL-3.0-or-later WiVRn code; see COPYING and docs/vr.md.
cmake_minimum_required(VERSION 3.25)
project(steamac-vrhost LANGUAGES C CXX OBJCXX)

set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_OBJCXX_STANDARD 23)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)
if(VRHOST_FUZZ)
	# -fsanitize=function breaks C++ exception handling on macOS (uncaught throws) with LLVM 23; alignment, bool and
	# enum: WiVRn's deserializer reads unaligned u32 and raw bool/enum bytes by design (benign on arm64/clang)
	add_compile_options(-fsanitize=address,undefined,fuzzer-no-link -fno-sanitize=function,alignment,bool,enum -fno-omit-frame-pointer)
	# lld: Apple ld rejects some LLVM 23 objects ("invalid r_symbolnum")
	add_link_options(-fsanitize=address,undefined -fno-sanitize=function -fuse-ld=lld)
	# LLVM's libc++ does not pull <array> in transitively where Apple's does (third_party crypto.cpp)
	add_compile_options($<$<COMPILE_LANGUAGE:CXX,OBJCXX>:-includearray>)
endif()

if(NOT APPLE)
	message(FATAL_ERROR "steamac-vrhost is macOS only")
endif()

include(FetchContent)
# Header-only dependencies, same versions as WiVRn v26.9 (CMakeLists.txt there). The protocol hash depends on the
# OpenXR header's array sizes, so the OpenXR-SDK version must match the pinned WiVRn tag.
FetchContent_Declare(openxr_sdk URL https://github.com/KhronosGroup/OpenXR-SDK/archive/refs/tags/release-1.1.58.tar.gz
	SOURCE_SUBDIR do-not-add)
FetchContent_Declare(boost_pfr URL https://github.com/boostorg/pfr/archive/refs/tags/boost-1.89.0.tar.gz
	SOURCE_SUBDIR do-not-add)
FetchContent_MakeAvailable(openxr_sdk boost_pfr)
# Virtual Desktop adapter (src/vd): LZ4 block decompression and XXH3 for the tracking/input packets (both BSD-2-Clause).
FetchContent_Declare(lz4 URL https://github.com/lz4/lz4/archive/refs/tags/v1.10.0.tar.gz
	URL_HASH SHA256=537512904744b35e232912055ccf8ec66d768639ff3abe5788d90d792ec5f48b SOURCE_SUBDIR do-not-add)
FetchContent_Declare(xxhash URL https://github.com/Cyan4973/xxHash/archive/refs/tags/v0.8.3.tar.gz
	URL_HASH SHA256=aae608dfe8213dfd05d909a57718ef82f30722c392344583d3f39050c7f29a80 SOURCE_SUBDIR do-not-add)
FetchContent_MakeAvailable(lz4 xxhash)
add_library(vd-lz4 STATIC ${lz4_SOURCE_DIR}/lib/lz4.c)
# xxHash first: lz4's lib/ carries an older xxhash.h without XXH3 (vd_session.cpp static_asserts the version).
target_include_directories(vd-lz4 SYSTEM PUBLIC ${xxhash_SOURCE_DIR} ${lz4_SOURCE_DIR}/lib)

# OpenSSL (libcrypto only: X448, PBKDF2, AES-128-CTR, BIGNUM for WiVRn's crypto/smp/secrets). Default: a static
# libcrypto built from a pinned release tarball into the build directory, so steamac-vrhost links no Homebrew dylib.
# -DVRHOST_SYSTEM_OPENSSL=ON uses find_package(OpenSSL) instead (development only).
option(VRHOST_SYSTEM_OPENSSL "Link the system/Homebrew OpenSSL instead of the pinned static build" OFF)
if(VRHOST_SYSTEM_OPENSSL)
	find_package(OpenSSL 3 REQUIRED COMPONENTS Crypto)
else()
	include(ExternalProject)
	set(VRHOST_OPENSSL_VERSION 3.5.4)
	set(VRHOST_OPENSSL_SHA256 967311f84955316969bdb1d8d4b983718ef42338639c621ec4c34fddef355e99)
	set(_ossl_prefix ${CMAKE_BINARY_DIR}/openssl-static)
	if(CMAKE_OSX_DEPLOYMENT_TARGET)
		set(_ossl_min -mmacosx-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET})
	endif()
	ExternalProject_Add(openssl_static
		URL https://github.com/openssl/openssl/releases/download/openssl-${VRHOST_OPENSSL_VERSION}/openssl-${VRHOST_OPENSSL_VERSION}.tar.gz
		URL_HASH SHA256=${VRHOST_OPENSSL_SHA256}
		DOWNLOAD_EXTRACT_TIMESTAMP ON
		BUILD_IN_SOURCE ON
		CONFIGURE_COMMAND ./Configure darwin64-arm64-cc no-shared no-module no-dso no-engine no-tests no-apps no-docs
			no-ssl no-tls no-dtls no-quic no-ui-console no-autoload-config ${_ossl_min}
			--prefix=${_ossl_prefix} --openssldir=${_ossl_prefix}/ssl --libdir=lib
		BUILD_COMMAND make -j8 build_libs
		INSTALL_COMMAND make install_dev
		BUILD_BYPRODUCTS ${_ossl_prefix}/lib/libcrypto.a
		LOG_CONFIGURE ON LOG_BUILD ON LOG_INSTALL ON)
	file(MAKE_DIRECTORY ${_ossl_prefix}/include)
	add_library(OpenSSL::Crypto STATIC IMPORTED)
	set_target_properties(OpenSSL::Crypto PROPERTIES IMPORTED_LOCATION ${_ossl_prefix}/lib/libcrypto.a
		INTERFACE_INCLUDE_DIRECTORIES ${_ossl_prefix}/include)
	add_dependencies(OpenSSL::Crypto openssl_static)
endif()

# --- WiVRn common (vendored unmodified from WiVRn v26.9, see third_party/wivrn/UPSTREAM.md) ---
add_library(wivrn-common STATIC
	third_party/wivrn/common/crypto.cpp
	third_party/wivrn/common/secrets.cpp
	third_party/wivrn/common/smp.cpp
	third_party/wivrn/common/wivrn_sockets.cpp)
target_include_directories(wivrn-common SYSTEM PUBLIC
	third_party/wivrn/common
	third_party/wivrn/external
	${openxr_sdk_SOURCE_DIR}/include
	${boost_pfr_SOURCE_DIR}/include)
target_compile_options(wivrn-common PUBLIC
	"SHELL:-include ${CMAKE_CURRENT_SOURCE_DIR}/compat/wivrn_macos_compat.h")
target_compile_options(wivrn-common PRIVATE -Wno-c++11-narrowing)
target_link_libraries(wivrn-common PUBLIC OpenSSL::Crypto)

# --- WiVRn pacer (server/compositor/pacer.*, unmodified) with minimal Monado stand-ins in compat/monado ---
add_library(wivrn-pacer STATIC
	third_party/wivrn/server/compositor/pacer.cpp
	src/wivrn/clock_offset_compat.cpp)
target_include_directories(wivrn-pacer SYSTEM PUBLIC third_party/wivrn/server compat/monado)
target_link_libraries(wivrn-pacer PUBLIC wivrn-common)
# std::jthread / std::stop_token are still behind -fexperimental-library in Apple's libc++.
target_compile_options(wivrn-pacer PUBLIC $<$<COMPILE_LANGUAGE:CXX,OBJCXX>:-fexperimental-library>)
target_link_options(wivrn-pacer PUBLIC -fexperimental-library)

# --- host core (session interface, WiVRn adapter, encoder, test pattern) ---
add_library(vrhost-core STATIC
	src/session/clock.cpp
	src/session/pose_history.cpp
	src/audio/pcm.cpp
	src/audio/audio_bridge.cpp
	src/wivrn/wivrn_session.cpp
	src/wivrn/video_shards.cpp
	src/wivrn/known_keys.cpp
	src/wivrn/dnssd_publisher.cpp
	src/wivrn/annexb.cpp
	src/wivrn/input_map.cpp
	src/wivrn/wivrn_control.cpp
	src/control/control_server.cpp
	src/vd/vd_accounts.cpp
	src/vd/vd_channel.cpp
	src/vd/vd_crypto.cpp
	src/vd/vd_discovery.cpp
	src/vd/vd_session.cpp
	src/vd/vd_settings.cpp
	src/vd/vd_streamer_key.cpp
	src/vd/vd_wire.cpp
	src/encoder/vt_encoder.mm
	src/pattern/test_pattern.mm)
target_include_directories(vrhost-core PUBLIC src include)
target_link_libraries(vrhost-core PUBLIC wivrn-common wivrn-pacer vd-lz4
	"-framework CoreFoundation" "-framework CoreMedia" "-framework CoreVideo" "-framework VideoToolbox"
	"-framework IOSurface" "-framework Metal" "-framework Foundation")
target_compile_options(vrhost-core PRIVATE -Wall -Wextra -Wno-unused-parameter)
set_source_files_properties(src/encoder/vt_encoder.mm src/pattern/test_pattern.mm PROPERTIES COMPILE_FLAGS -fobjc-arc)

# --- game frames (M1 compositor + VR link) and the pipeline into the session ---
include(compositor.cmake)
target_sources(vrhost-compositor PRIVATE src/pipeline/vr_pipeline.mm)
set_source_files_properties(src/pipeline/vr_pipeline.mm PROPERTIES COMPILE_FLAGS -fobjc-arc)
target_link_libraries(vrhost-compositor PUBLIC vrhost-core)

add_executable(steamac-vrhost src/main.cpp)
target_link_libraries(steamac-vrhost PRIVATE vrhost-core vrhost-compositor)
# Ad hoc signature with a stable identifier (macOS keys Local Network permission and TCC prompts on it).
add_custom_command(TARGET steamac-vrhost POST_BUILD
	COMMAND codesign --force --sign - --identifier com.steamac.vrhost $<TARGET_FILE:steamac-vrhost>
	VERBATIM)

# --- tests (ctest) ---
option(VRHOST_TESTS "Build the tests" ON)
if(VRHOST_TESTS)
enable_testing()
foreach(t protocol annexb pose_history encoder loopback pacer frames_in_flight adaptive_release adaptive_bitrate crypto audio control vd_wire vd_loopback vd_key vd_stream vd_games wivrn_shards)
	add_executable(test_${t} tests/test_${t}.cpp)
	target_link_libraries(test_${t} PRIVATE vrhost-core)
	add_test(NAME ${t} COMMAND test_${t})
endforeach()
target_sources(test_loopback PRIVATE tests/fake_headset.cpp)
target_sources(test_control PRIVATE tests/fake_headset.cpp tests/vt_decode.mm)
target_sources(test_encoder PRIVATE tests/vt_decode.mm)
target_sources(test_loopback PRIVATE tests/vt_decode.mm)
set_source_files_properties(tests/vt_decode.mm PROPERTIES COMPILE_FLAGS -fobjc-arc)
target_sources(test_vd_loopback PRIVATE tests/fake_vd_client.cpp tests/vt_decode.mm)
target_sources(test_vd_stream PRIVATE tests/fake_vd_client.cpp tests/vt_decode.mm)
target_sources(test_vd_games PRIVATE tests/fake_vd_client.cpp tests/vt_decode.mm)
set_tests_properties(encoder loopback control vd_wire vd_loopback vd_key vd_stream vd_games PROPERTIES TIMEOUT 60)
# per-frame cost of the WiVRn and VD senders on loopback (tests/bench_net.cpp); ctest only runs it briefly
add_executable(bench_net tests/bench_net.cpp)
target_link_libraries(bench_net PRIVATE vrhost-core)
add_test(NAME bench_net_smoke COMMAND bench_net --frames 5)
set_tests_properties(bench_net_smoke PROPERTIES TIMEOUT 60 LABELS bench)
# VD fixed foveated encoding: picture geometry as the Quest shows it (Metal compositor, no DXMT checkout needed)
add_executable(test_vd_foveation tests/test_vd_foveation.mm)
set_source_files_properties(tests/test_vd_foveation.mm PROPERTIES COMPILE_FLAGS -fobjc-arc)
target_link_libraries(test_vd_foveation PRIVATE vrhost-core vrhost-compositor "-framework Metal" "-framework IOSurface" "-framework Foundation")
add_test(NAME vd_foveation COMMAND test_vd_foveation)
set_tests_properties(vd_foveation PROPERTIES TIMEOUT 120)
# the encode thread of SessionEncoderSink: encode() does not wait for the session's submit; latest frame wins
add_executable(test_encoder_sink tests/test_encoder_sink.mm)
set_source_files_properties(tests/test_encoder_sink.mm PROPERTIES COMPILE_FLAGS -fobjc-arc)
target_link_libraries(test_encoder_sink PRIVATE vrhost-core vrhost-compositor "-framework Metal" "-framework IOSurface" "-framework Foundation")
add_test(NAME encoder_sink COMMAND test_encoder_sink)
set_tests_properties(encoder_sink PROPERTIES TIMEOUT 30)
# the compositor's eye-image texture cache drops a replaced swapchain's surfaces and stays bounded
add_executable(test_compositor_cache tests/test_compositor_cache.mm)
set_source_files_properties(tests/test_compositor_cache.mm PROPERTIES COMPILE_FLAGS -fobjc-arc)
target_link_libraries(test_compositor_cache PRIVATE vrhost-core vrhost-compositor "-framework Metal" "-framework IOSurface" "-framework Foundation")
add_test(NAME compositor_cache COMMAND test_compositor_cache)
set_tests_properties(compositor_cache PROPERTIES TIMEOUT 30)
# compositor benchmark (wall/GPU p50/p99 per stream configuration): not run by plain ctest, only with
# `ctest -C Bench -L bench` or directly; the smoke run (2 frames per workload) keeps it building and working
add_executable(bench_compositor tests/bench_compositor.mm)
set_source_files_properties(tests/bench_compositor.mm PROPERTIES COMPILE_FLAGS -fobjc-arc)
target_link_libraries(bench_compositor PRIVATE vrhost-core vrhost-compositor "-framework Metal" "-framework IOSurface" "-framework Foundation")
add_test(NAME bench_compositor COMMAND bench_compositor CONFIGURATIONS Bench)
set_tests_properties(bench_compositor PROPERTIES LABELS bench TIMEOUT 300 RUN_SERIAL TRUE)
add_test(NAME bench_compositor_smoke COMMAND bench_compositor --frames 2 --warmup 1 --interval-us 0)
set_tests_properties(bench_compositor_smoke PROPERTIES TIMEOUT 60)
# opt-in GPU-bound producer benchmark (Wave 2 eager compose vs sync / idle-gated / superseded-throttled)
option(VRHOST_BENCH "Register benchmark targets with ctest (LABEL bench)" OFF)
add_executable(bench_pacer_gpu tests/bench_pacer_gpu.mm)
set_source_files_properties(tests/bench_pacer_gpu.mm PROPERTIES COMPILE_FLAGS -fobjc-arc)
target_compile_options(bench_pacer_gpu PRIVATE -Wall -Wextra -Wno-unused-parameter)
target_link_libraries(bench_pacer_gpu PRIVATE vrhost-core vrhost-compositor "-framework Metal" "-framework IOSurface" "-framework CoreVideo" "-framework Foundation")
if(VRHOST_BENCH)
	add_test(NAME pacer_gpu_bench COMMAND bench_pacer_gpu)
	set_tests_properties(pacer_gpu_bench PROPERTIES LABELS bench TIMEOUT 300)
endif()
# synthetic Virtual Desktop headset (real-headset conditions) for a running steamac-vrhost --adapter vd
add_executable(vrhost-test-vd tests/test_vd_tool.mm tests/fake_vd_client.cpp tests/vt_decode.mm)
set_source_files_properties(tests/test_vd_tool.mm PROPERTIES COMPILE_FLAGS -fobjc-arc)
target_link_libraries(vrhost-test-vd PRIVATE vrhost-core "-framework Foundation")
add_executable(test_vrlink_validate tests/test_vrlink_validate.cpp src/compositor/foveation_params.cpp)
target_link_libraries(test_vrlink_validate PRIVATE vrhost-core)
add_test(NAME vrlink_validate COMMAND test_vrlink_validate)
add_executable(test_vrlink_send tests/test_vrlink_send.cpp)
target_link_libraries(test_vrlink_send PRIVATE vrhost-core vrhost-compositor "-framework Foundation")
add_test(NAME vrlink_send COMMAND test_vrlink_send)
set_tests_properties(vrlink_send PROPERTIES TIMEOUT 30)
# Annex-B and audio PCM benchmark (5 interleaved before/after rounds, p50/p99): excluded from default ctest
# (CONFIGURATIONS Bench, label bench); smoke check keeps it building and verified
add_executable(bench_annexb_audio tests/bench_annexb_audio.cpp)
target_link_libraries(bench_annexb_audio PRIVATE vrhost-core)
add_test(NAME bench_annexb_audio COMMAND bench_annexb_audio CONFIGURATIONS Bench)
set_tests_properties(bench_annexb_audio PROPERTIES LABELS bench TIMEOUT 60 RUN_SERIAL TRUE)
add_test(NAME bench_annexb_audio_smoke COMMAND bench_annexb_audio --rounds 1 --iters 5)
set_tests_properties(bench_annexb_audio_smoke PROPERTIES TIMEOUT 30)
# the test headset as a tool, for a running steamac-vrhost (docs/vr.md "Testing without a headset")
add_executable(vrhost-test-headset tests/test_headset_tool.mm tests/fake_headset.cpp tests/vt_decode.mm)
set_source_files_properties(tests/test_headset_tool.mm PROPERTIES COMPILE_FLAGS -fobjc-arc)
# --timeout is in seconds; values past the int range of milliseconds are refused instead of wrapping
add_test(NAME headset_tool_timeout_range COMMAND vrhost-test-headset --timeout 2400000)
set_tests_properties(headset_tool_timeout_range PROPERTIES PASS_REGULAR_EXPRESSION "--timeout 2400000: out of range")
# --tpose is an option (an unknown one would print the usage instead of reaching the --timeout check)
add_test(NAME headset_tool_tpose_option COMMAND vrhost-test-headset --tpose --timeout 0)
set_tests_properties(headset_tool_tpose_option PROPERTIES PASS_REGULAR_EXPRESSION "--timeout 0: out of range")
target_link_libraries(vrhost-test-headset PRIVATE vrhost-core "-framework ImageIO" "-framework CoreGraphics" "-framework Foundation")

# End-to-end game-frame test (wmtr exporter -> link -> compositor -> session -> test headset). The exporter
# (wmtr/src/wmtr_vr.m) needs the WMTVRSubmitInfo layout from a StonkGuy/dxmt vr-export checkout.
set(VRHOST_DXMT_DIR "" CACHE PATH "StonkGuy/dxmt vr-export checkout (enables the vr_e2e test)")
if(VRHOST_DXMT_DIR)
	enable_language(OBJC)
	set(wmtr_dir ${CMAKE_CURRENT_SOURCE_DIR}/../../wmtr)
	add_library(vrhost-test-exporter STATIC ${wmtr_dir}/src/wmtr_vr.m)
	target_include_directories(vrhost-test-exporter PRIVATE include ${wmtr_dir}/include ${CMAKE_CURRENT_SOURCE_DIR}/../../guest/vr/include ${VRHOST_DXMT_DIR}/src/winemetal)
	target_compile_options(vrhost-test-exporter PRIVATE -w)
	add_executable(test_vr_e2e tests/test_vr_e2e.mm tests/fake_headset.cpp tests/vt_decode.mm)
	target_include_directories(test_vr_e2e PRIVATE ${wmtr_dir}/include ${CMAKE_CURRENT_SOURCE_DIR}/../../guest/vr/include ${VRHOST_DXMT_DIR}/src/winemetal)
	set_source_files_properties(tests/test_vr_e2e.mm PROPERTIES COMPILE_FLAGS -fobjc-arc)
	target_link_libraries(test_vr_e2e PRIVATE vrhost-core vrhost-compositor vrhost-test-exporter "-framework Metal")
	add_test(NAME vr_e2e COMMAND test_vr_e2e)
	add_executable(test_foveation_geometry tests/test_foveation_geometry.mm)
	set_source_files_properties(tests/test_foveation_geometry.mm PROPERTIES COMPILE_FLAGS -fobjc-arc)
	target_link_libraries(test_foveation_geometry PRIVATE vrhost-core vrhost-compositor "-framework Metal" "-framework IOSurface")
	add_test(NAME foveation_geometry COMMAND test_foveation_geometry)
	# under Metal API validation: a command buffer that references a released texture fails (upscale with mixed eyes)
	add_test(NAME foveation_geometry_validation COMMAND test_foveation_geometry)
	set_tests_properties(foveation_geometry_validation PROPERTIES ENVIRONMENT MTL_DEBUG_LAYER=1)
	set_tests_properties(vr_e2e PROPERTIES TIMEOUT 90)
	# the frame clock's adaptive release in the full pipeline (the producer is not GPU-bound: no hold, nothing else changes)
	add_test(NAME vr_e2e_auto COMMAND test_vr_e2e)
	set_tests_properties(vr_e2e_auto PROPERTIES TIMEOUT 90 ENVIRONMENT VR_E2E_FRAMES_IN_FLIGHT=auto)
	# the same path with the eyes in one double-wide texture (OpenVR texture bounds) and in one two-slice array
	foreach(layout wide array)
		add_test(NAME vr_e2e_${layout} COMMAND test_vr_e2e)
		set_tests_properties(vr_e2e_${layout} PROPERTIES TIMEOUT 90 ENVIRONMENT VR_E2E_LAYOUT=${layout})
	endforeach()
	# Copy-done signal_event keeps a 3-slot producer safe even under GPU contention (no RESOURCE_LOCK)
	add_test(NAME vr_e2e_copy_done COMMAND test_vr_e2e)
	set_tests_properties(vr_e2e_copy_done PROPERTIES TIMEOUT 90 ENVIRONMENT VR_E2E_RING=3)
	# One at a time under ctest -j: the producer renders into a ring of 3 right away, and with several pipelines and
	# video encoders/decoders on the GPU at once the exporter's copy can run more than 3 frames late (the copy then
	# reads a newer frame: "carries frame N+3", wrong pose). One pipeline per machine is what the host runs.
	# frame release with a GPU-bound game: no limit, then auto switched on in the running pipeline
	add_executable(test_vr_release_e2e tests/test_vr_release_e2e.mm tests/fake_headset.cpp tests/vt_decode.mm)
	target_include_directories(test_vr_release_e2e PRIVATE ${wmtr_dir}/include ${CMAKE_CURRENT_SOURCE_DIR}/../../guest/vr/include ${VRHOST_DXMT_DIR}/src/winemetal)
	set_source_files_properties(tests/test_vr_release_e2e.mm PROPERTIES COMPILE_FLAGS -fobjc-arc)
	target_link_libraries(test_vr_release_e2e PRIVATE vrhost-core vrhost-compositor vrhost-test-exporter "-framework Metal")
	add_test(NAME vr_release_e2e COMMAND test_vr_release_e2e)
	set_tests_properties(vr_e2e vr_e2e_auto vr_e2e_wide vr_e2e_array vr_release_e2e PROPERTIES RESOURCE_LOCK vr_gpu_pipeline)
	set_tests_properties(vr_release_e2e PROPERTIES TIMEOUT 120)
else()
	message(STATUS "vr_e2e test off: set VRHOST_DXMT_DIR to a StonkGuy/dxmt vr-export checkout")
endif()
endif()

# --- fuzzing (libFuzzer; needs an LLVM clang, not Apple's); each target describes itself in its header ---
# cmake -DVRHOST_FUZZ=ON -DCMAKE_CXX_COMPILER=$(brew --prefix llvm)/bin/clang++ ... builds every library with
# ASan + UBSan and the targets fuzz_packets (headset message decoder), fuzz_session (TCP stream into a live session),
# fuzz_control (ControlServer parser/status), fuzz_vd_wire (VD wire/JSON/LZ4 decoders), fuzz_vrlink_validate
# (VR link geometry/pose checks) and fuzz_seeds (seed corpus writer).
option(VRHOST_FUZZ "Build the libFuzzer targets (instruments everything with ASan + UBSan)" OFF)
if(VRHOST_FUZZ)
	foreach(t fuzz_packets fuzz_session fuzz_control fuzz_vd_wire fuzz_vrlink_validate)
		add_executable(${t} tests/fuzz/${t}.cpp)
		target_link_libraries(${t} PRIVATE vrhost-core)
		target_link_options(${t} PRIVATE -fsanitize=fuzzer)
	endforeach()
	add_executable(fuzz_seeds tests/fuzz/fuzz_seeds.cpp)
	target_link_libraries(fuzz_seeds PRIVATE vrhost-core)
endif()

# --- packaging check: the executable must not load OpenSSL (or anything else) from Homebrew ---
if(VRHOST_TESTS AND NOT VRHOST_SYSTEM_OPENSSL)
	add_test(NAME self_contained COMMAND ${CMAKE_COMMAND} -DEXE=$<TARGET_FILE:steamac-vrhost>
		-P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/check_self_contained.cmake)
endif()
