// SPDX-License-Identifier: GPL-3.0-or-later
// Game path of steamac-vrhost (docs/vr-interfaces.md sections 2-4):
// * frames: VR link (VrLinkServer) -> CompositorBridge (foveation + '420f') -> SessionEncoderSink -> VrSession::submit
//   (WiVRn: VtEncoder per eye, shards, foveation parameters in view_info). Frames that arrive while no headset is
//   connected are released without work.
// * to the guest's OpenVR runtime: VRL_STATE on connect/disconnect/refresh change, VRL_TIMING (the pacer's next frame)
//   + VRL_POSES (predicted to its display time) once per frame from a frame-clock thread, VRL_INPUT on change;
//   VRL_HAPTICS from the guest -> VrSession::haptics. The pipeline is the session's listener: construct it before
//   VrSession::start(&pipeline).
// * frames in flight (opt-in, session/frames_in_flight.h): the clock holds the next VRL_TIMING until at most N-1 issued
//   frames still wait for their copy, so a GPU-bound game cannot queue frames ahead of the GPU; or (auto,
//   session/adaptive_release.h) until the game's CPU work will end as the GPU finishes the frame before.
#pragma once
#include "compositor/vrlink_server.h"
#include "vrlink.h"
#include "session/frames_in_flight.h"
#include "session/vr_session.h"

#include <array>
#include <functional>

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <memory>
#include <mutex>
#include <span>
#include <string>
#include <thread>
#include <vector>

namespace vrhost
{
// EyeEncoderSink over a VrSession: buffers come from a '420f' IOSurface pool of the stream size; when both eyes are
// composed the frame is submitted with the link frame's id, display time, poses, FOVs and the foveation parameters.
// The submit (encode + send) runs on the sink's own thread: the composed buffers are the sink's, so the link thread
// returns (and releases the game's swapchain images) as soon as the compositor is done, and composes the next frame
// while this one encodes. One frame waits at most; a newer composed frame replaces it (latest wins, counted).
class SessionEncoderSink final : public EyeEncoderSink
{
public:
	// sent: on the sink's thread after each submit (the frame and the host ns it was handed to the session's sender)
	using Sent = std::function<void(const LinkFrame &, int64_t sent)>;
	// superseded_to, stalls_to, encode_ns_to: also recorded there (the pipeline's live stats)
	SessionEncoderSink(VrSession & session, uint32_t w, uint32_t h, Sent sent = {},
	                   std::atomic<uint64_t> * superseded_to = nullptr, std::atomic<uint64_t> * stalls_to = nullptr,
	                   std::atomic<int64_t> * encode_ns_to = nullptr, bool sbs = false);
	~SessionEncoderSink() override;
	bool is_sbs() const override { return sbs; }
	CVPixelBufferRef acquire(int eye) override;
	void encode(int eye, CVPixelBufferRef buffer, const LinkFrame & frame, const FoveationParams & params) override;
	bool encode_frame(CVPixelBufferRef buf[2], const LinkFrame & frame, const FoveationParams params[2]) override;
	bool encode_frame(CVPixelBufferRef buf[2], const LinkFrame & frame,
	                  const std::shared_ptr<const FoveationParams> params[2]) override;
	// blocks until no frame waits or encodes (tests, shutdown)
	void drain();
	uint64_t superseded() const { return n_superseded; }
	// frames the encoder's watchdog gave up (EncodeStalled: dropped, the encoder recovered, not a failure)
	uint64_t stalls() const { return n_stalls; }
	int64_t last_encode_ns() const { return last_submit_ns.load(std::memory_order_relaxed); }
	bool failed() const { return has_failed; }

private:
	struct Job
	{
		CVPixelBufferRef buf[2] = {};
		std::shared_ptr<const FoveationParams> params[2];
		LinkFrame frame{};
	};
	static void clear(Job & j);
	void run();
	VrSession & session;
	Sent sent;
	std::atomic<uint64_t> * superseded_to;
	std::atomic<uint64_t> * stalls_to;
	std::atomic<int64_t> * encode_ns_to;
	CVPixelBufferPoolRef pool = nullptr;
	bool sbs = false;
	Job building;
	std::mutex jm;
	std::condition_variable jcv;
	Job queued;
	bool has_job = false, busy = false, stop = false;
	std::atomic<uint64_t> n_superseded{0}, n_stalls{0};
	std::atomic<int64_t> last_submit_ns{0};
	std::atomic<bool> has_failed{false};
	std::thread worker;
};

struct PipelineStats
{
	std::atomic<uint64_t> received{0}, submitted{0}, no_headset{0};
	std::atomic<uint64_t> superseded{0}; // composed, then replaced by a newer frame before its encode started
	std::atomic<uint64_t> encode_stalls{0}; // given up by the encoder's watchdog (VtEncoder, EncodeStalled)
	// the compositor's output texture cache: buffers the sink's pool handed back (hit) vs. mapped anew (miss)
	std::atomic<uint64_t> out_cache_hits{0}, out_cache_misses{0};
	std::atomic<int64_t> last_compose_gpu_ns{0}, last_latency_ns{0}; // app submit -> encoded + sent
};

// Per-frame latencies (ms, host clock) of the frames since the last take(): WMTVRSubmit (call 146 on the executor) ->
// copy complete -> received by the host -> composed, encoded and sent.
struct PipelineLatency
{
	std::vector<double> submit_to_copied, copied_to_received, received_to_sent, total, compose_gpu;
};

class VrPipeline final : public SessionListener
{
public:
	// link_fd: AF_UNIX SOCK_DGRAM end (owned); mach_name: bootstrap name for the swapchain ports.
	// opt: Settings > VR quality options; the upscale size is taken from each connection's nominal render size.
	// frames_in_flight: 0 = the clock runs on the session's pacer alone; N = also wait until the frames issued before
	// the next one are copied except N-1 of them (2: the game's CPU work overlaps the GPU work of one frame);
	// FramesInFlight::adaptive = auto.
	VrPipeline(VrSession & session, int link_fd, const std::string & mach_name, CompositorOptions opt = {},
	           uint32_t frames_in_flight = 0);
	~VrPipeline() override;
	bool peer_closed() const;
	const PipelineStats & stats() const { return st; }
	PipelineLatency take_latency();

	// SessionListener
	void on_connected(const HeadsetInfo &) override;
	void on_disconnected() override;
	void on_input(std::span<const InputValue>) override;
	void on_refresh_rate(float hz) override;

	uint64_t timings_sent() const { return timings; }
	void set_frames_in_flight(uint32_t n) { in_flight.set(n); }
	uint32_t frames_in_flight() const { return in_flight.limit(); }
	bool release_adaptive() const { return in_flight.is_adaptive(); }
	FramesInFlight::Estimate release_estimate() { return in_flight.estimate(); }
	const char * upscaler() const; // of the last composed frame ("" = none)
	uint64_t haptics_routed() const { return haptics; }

private:
	void on_frame(const LinkFrame &);
	void on_composed(const LinkFrame &, int64_t gpu_ns, bool superseded);
	void on_sent(const LinkFrame &, int64_t sent); // the sink's thread
	void on_frame_error();
	void on_message(const void *, size_t);
	void send_state(bool connected);
	static vrl_state default_view(); // the view a game gets before any headset connected
	std::mutex view_mutex;
	vrl_state last_view{};           // the last connected headset's view (send_state)
	void send_input();
	void frame_clock();
	VrSession & session;
	std::mutex m;
	uint32_t w = 0, h = 0, up_w = 0, up_h = 0;
	bool vd_fov = false, sbs_mode = false;
	std::array<uint32_t, 6> last_geometry{}; // eye image sizes, format, flags of the last frame (logged on change)
	CompositorOptions opt;
	std::atomic<const char *> last_upscaler{""};
	std::atomic<int64_t> last_compose_gpu_ns{0}, last_encode_ns{0};
	PipelineStats st;
	std::mutex lat_mutex;
	PipelineLatency lat;
	std::mutex input_mutex;
	float input[2][21] = {}; // VRL_INPUT_COUNT
	int64_t input_time = 0;
	std::atomic<bool> quit{false};
	std::atomic<uint64_t> timings{0}, haptics{0};
	std::atomic<float> refresh{0};
	FramesInFlight in_flight;
	std::unique_ptr<SessionEncoderSink> sink;
	std::unique_ptr<CompositorBridge> bridge;
	std::unique_ptr<VrLinkServer> server; // after the state its threads use
	std::thread clock;                     // last: started when everything else exists
};
} // namespace vrhost
