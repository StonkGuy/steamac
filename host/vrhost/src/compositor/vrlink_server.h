// SPDX-License-Identifier: GPL-3.0-or-later
// steamac-vrhost end of the VR link (include/vrlink.h, docs/vr-interfaces.md section 3): receives swapchain
// IOSurfaces over Mach and frame submits over the link socket, hands each frame to a sink, and
// returns the images with VRL_RELEASE when done.
#pragma once
#include "eye_compositor.h"
#include <array>
#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <span>
#include <string>
#include <thread>

namespace vrhost
{
struct LinkFrame
{
	uint64_t frame_id;
	int64_t display_time, app_submit_time, ready_time, received_time; // host ns
	EyeSource eye[2];
	EyeFov fov[2];
	float pose[2][7]; // orientation xyzw, position xyz
	uint32_t swapchain_id[2]{};
	uint32_t image_index[2]{};
	void * wait_event = nullptr;   // id<MTLSharedEvent>
	uint64_t wait_value = 0;
	void * signal_event[2]{};      // id<MTLSharedEvent>
	uint64_t signal_value[2]{};
};

class VrLinkServer
{
public:
	// Registers `mach_name` (bootstrap) and serves `link_fd` (AF_UNIX SOCK_DGRAM socketpair end, owned).
	using Sink = std::function<void(const LinkFrame &)>;
	using SinkError = std::function<void()>;
	// Other vm -> host packets (VRL_HAPTICS, ...): the whole datagram (struct vrl_header first), on the server thread.
	using MessageHandler = std::function<void(const void *, size_t)>;
	using DropSurfaces = std::function<void(std::span<const IOSurfaceID>)>;
	VrLinkServer(int link_fd, const std::string & mach_name, Sink sink, MessageHandler other = {},
	             SinkError on_sink_error = {}, bool async_release = false, DropSurfaces on_drop_surfaces = {});
	~VrLinkServer();
	VrLinkServer(const VrLinkServer &) = delete;
	VrLinkServer & operator=(const VrLinkServer &) = delete;

	// Joins the server thread while keeping the socket open so in-flight async releases can finish.
	void stop();

	// Listener for wmtr_vr_connect at `path` (tests/manual runs): returns the link fd, or -1 on timeout.
	static int accept_one(const std::string & path, int timeout_ms);

	// host -> vm packet (one struct per datagram); any thread. False when the peer is gone or the socket is full.
	bool send(const void * msg, size_t size);
	void release(uint32_t chain, uint32_t image, uint64_t frame);

	uint64_t frames() const;
	bool peer_closed() const;
	uint64_t release_queued() const;
	uint64_t release_dropped() const;
	size_t pending_sends() const;

private:
	struct impl;
	std::unique_ptr<impl> p;
};

// Bridge from link frames to the encoder: compose both eyes (EyeCompositor) into encoder buffers and hand
// them over. The encoder side is an interface so the VtEncoder sink and a test stub both fit.
class EyeEncoderSink
{
public:
	virtual ~EyeEncoderSink() = default;
	virtual bool is_sbs() const { return false; }
	// an output buffer for eye `eye` ('420f', IOSurface-backed, out_w x out_h or 2*out_w x out_h for SBS); retained, released by the bridge
	virtual CVPixelBufferRef acquire(int eye) = 0;
	virtual void encode(int eye, CVPixelBufferRef buffer, const LinkFrame & frame, const FoveationParams & params) = 0;
	// Combined stereo completion entry point used by async pipeline (returns true if queued frame superseded an older one).
	virtual bool encode_frame(CVPixelBufferRef buf[2], const LinkFrame & frame, const FoveationParams params[2])
	{
		encode(0, buf[0], frame, params[0]);
		if (!is_sbs())
			encode(1, buf[1], frame, params[1]);
		return false;
	}
	virtual bool encode_frame(CVPixelBufferRef buf[2], const LinkFrame & frame,
	                          const std::shared_ptr<const FoveationParams> params[2])
	{
		FoveationParams copy[2] = {
			params[0] ? *params[0] : FoveationParams{},
			params[1] ? *params[1] : FoveationParams{},
		};
		return encode_frame(buf, frame, copy);
	}
};

class CompositorBridge
{
public:
	using AsyncDoneFn = void (*)(void * ctx, const LinkFrame & frame, bool ok, int64_t gpu_ns, bool superseded);
	CompositorBridge(uint32_t out_w, uint32_t out_h, EyeEncoderSink & encoder, CompositorOptions = {});
	~CompositorBridge();
	const char * last_upscaler() const { return compositor.last_upscaler(); }
	EyeCompositor::OutCacheStats out_cache_stats() const { return compositor.out_cache_stats(); }
	void operator()(const LinkFrame & frame);
	void submit_async(const LinkFrame & frame, std::function<void(bool ok, int64_t gpu_ns, bool superseded)> on_done);
	void submit_async(const LinkFrame & frame, AsyncDoneFn on_done, void * ctx);
	void drop_surfaces(std::span<const IOSurfaceID> sids) { compositor.drop_surfaces(sids); }
	void wait_idle() { compositor.wait_idle(); }
	// timings of the last frame (host ns)
	struct Timing
	{
		int64_t compose_ns, compose_gpu_ns, encode_ns;
	};
	Timing last_timing() const;
	// each eye's x offset from the head centre in head space (WiVRn foveation eye_x): -/+ half the eye distance
	static void eye_offsets(const LinkFrame & frame, float eye_x[2]);

private:
	struct InflightSubmit
	{
		CompositorBridge * bridge = nullptr;
		int slot = -1;
		CVPixelBufferRef out[2]{};
		std::array<std::shared_ptr<const FoveationParams>, 2> params{};
		LinkFrame frame{};
		int64_t t0 = 0;
		std::function<void(bool ok, int64_t gpu_ns, bool superseded)> on_done_std;
		AsyncDoneFn on_done_fn = nullptr;
		void * on_done_ctx = nullptr;
	};
	static constexpr size_t kSubmitPool = 8;
	std::mutex submit_mutex;
	std::condition_variable submit_cv;
	std::array<InflightSubmit, kSubmitPool> submit_pool{};
	uint8_t submit_in_use = 0;
	EyeCompositor compositor;
	EyeEncoderSink & encoder;
	mutable std::mutex timing_mutex;
	Timing timing{};
	InflightSubmit * acquire_submit();
	void release_submit(InflightSubmit * s);
	void submit_async_impl(const LinkFrame & frame,
	                       std::function<void(bool ok, int64_t gpu_ns, bool superseded)> on_done_std,
	                       AsyncDoneFn on_done_fn, void * on_done_ctx);
	static void on_compose_done(void * ctx, bool ok, int64_t gpu_ns);
};
} // namespace vrhost
