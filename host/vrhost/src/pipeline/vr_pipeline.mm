// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include "vr_pipeline.h"
#include "encoder/vt_encoder.h"
#include "session/clock.h"
#include "session/thread_qos.h"
#include "vrlink.h"
#include "wivrn/input_map.h"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <utility>
#include <pthread.h>

namespace vrhost
{
SessionEncoderSink::SessionEncoderSink(VrSession & session, uint32_t w, uint32_t h, Sent sent,
                                       std::atomic<uint64_t> * superseded_to, std::atomic<uint64_t> * stalls_to,
                                       std::atomic<int64_t> * encode_ns_to, bool sbs) :
        session(session),
        sent(std::move(sent)),
        superseded_to(superseded_to),
        stalls_to(stalls_to),
        encode_ns_to(encode_ns_to),
        sbs(sbs)
{
	NSDictionary * poolAttrs = @{
		(id)kCVPixelBufferPoolMinimumBufferCountKey: @(sbs ? 4 : 6),
		(id)kCVPixelBufferPoolMaximumBufferAgeKey: @(30.0),
	};
	NSDictionary * attrs = @{
		(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
		(id)kCVPixelBufferWidthKey: @(sbs ? w * 2 : w),
		(id)kCVPixelBufferHeightKey: @(h),
		(id)kCVPixelBufferIOSurfacePropertiesKey: @{},
		(id)kCVPixelBufferMetalCompatibilityKey: @YES,
	};
	if (CVPixelBufferPoolCreate(nullptr, (__bridge CFDictionaryRef)poolAttrs, (__bridge CFDictionaryRef)attrs, &pool) != kCVReturnSuccess)
		throw std::runtime_error("CVPixelBufferPoolCreate failed");
	worker = std::thread([this] { run(); });
}

SessionEncoderSink::~SessionEncoderSink()
{
	{
		std::lock_guard l(jm);
		stop = true;
	}
	jcv.notify_all();
	if (worker.joinable())
		worker.join();
	clear(building);
	clear(queued);
	CVPixelBufferPoolRelease(pool);
}

void SessionEncoderSink::clear(Job & j)
{
	for (auto & b: j.buf)
	{
		if (b)
			CVPixelBufferRelease(b);
		b = nullptr;
	}
}

CVPixelBufferRef SessionEncoderSink::acquire(int)
{
	CVPixelBufferRef b = nullptr;
	CVPixelBufferPoolCreatePixelBuffer(nullptr, pool, &b);
	return b;
}

bool SessionEncoderSink::encode_frame(CVPixelBufferRef buf[2], const LinkFrame & lf, const FoveationParams params[2])
{
	std::shared_ptr<const FoveationParams> shared[2] = {
		std::make_shared<const FoveationParams>(params[0]),
		std::make_shared<const FoveationParams>(params[1]),
	};
	return encode_frame(buf, lf, shared);
}

bool SessionEncoderSink::encode_frame(CVPixelBufferRef buf[2], const LinkFrame & lf,
                                      const std::shared_ptr<const FoveationParams> params[2])
{
	Job next;
	next.buf[0] = buf[0] ? CVPixelBufferRetain(buf[0]) : nullptr;
	next.buf[1] = buf[1] ? CVPixelBufferRetain(buf[1]) : nullptr;
	next.params[0] = params[0];
	next.params[1] = params[1];
	next.frame = lf;
	for (auto & e: next.frame.eye)
		e.surface = nullptr;
	bool sup = false;
	{
		std::lock_guard l(jm);
		if (has_job)
		{
			clear(queued);
			n_superseded++;
			if (superseded_to)
				(*superseded_to)++;
			sup = true;
		}
		queued = std::move(next);
		has_job = true;
	}
	jcv.notify_all();
	return sup;
}

void SessionEncoderSink::encode(int eye, CVPixelBufferRef buffer, const LinkFrame & lf, const FoveationParams & p)
{
	bool notify = false;
	{
		std::lock_guard l(jm);
		if (building.buf[eye])
			CVPixelBufferRelease(building.buf[eye]);
		building.buf[eye] = CVPixelBufferRetain(buffer);
		building.params[eye] = std::make_shared<const FoveationParams>(p);
		if ((sbs and eye == 0) or (eye == 1 and building.buf[0]))
		{
			building.frame = lf;
			for (auto & e: building.frame.eye)
				e.surface = nullptr; // the game's images: released when the compositor is done
			if (has_job)
			{
				clear(queued);
				n_superseded++;
				if (superseded_to)
					(*superseded_to)++;
			}
			queued = std::exchange(building, Job{});
			has_job = true;
			notify = true;
		}
	}
	if (notify)
		jcv.notify_all(); // drain() waits on the same condition variable
}

void SessionEncoderSink::drain()
{
	std::unique_lock l(jm);
	jcv.wait(l, [&] { return stop or (not has_job and not busy); });
}

void SessionEncoderSink::run()
{
	pthread_setname_np("vrhost-encode");
	set_encode_thread_qos();
	for (;;)
	{
		Job j;
		{
			std::unique_lock l(jm);
			jcv.wait(l, [&] { return stop or has_job; });
			if (stop)
				return;
			j = std::exchange(queued, Job{});
			has_job = false;
			busy = true;
		}
		@autoreleasepool // VideoToolbox / Metal objects autoreleased by the submit
		{
			const LinkFrame & lf = j.frame;
			Frame f;
			f.frame_id = lf.frame_id;
			f.display_time = lf.display_time;
			for (int e = 0; e < 2; ++e)
			{
				f.pose[e].orientation = {lf.pose[e][0], lf.pose[e][1], lf.pose[e][2], lf.pose[e][3]};
				f.pose[e].position = {lf.pose[e][4], lf.pose[e][5], lf.pose[e][6]};
				f.fov[e] = {lf.fov[e].left, lf.fov[e].right, lf.fov[e].up, lf.fov[e].down};
				f.eye[e].pixel_buffer = j.buf[e];
				f.eye[e].surface = j.buf[e] ? CVPixelBufferGetIOSurface(j.buf[e]) : nullptr;
				f.foveation_shared[e] = j.params[e];
			}
			try
			{
				int64_t t0 = now_ns();
				session.submit(f); // encoded and sent
				int64_t sent_t = now_ns();
				int64_t dt = std::max<int64_t>(0, sent_t - t0);
				last_submit_ns.store(dt, std::memory_order_relaxed);
				if (encode_ns_to)
					encode_ns_to->store(dt, std::memory_order_relaxed);
				if (sent)
					sent(lf, sent_t);
			}
			catch (const EncodeStalled &)
			{
				// the encoder replaced its session (logged there): only this frame is lost
				n_stalls++;
				if (stalls_to)
					(*stalls_to)++;
			}
			catch (const std::exception & e)
			{
				fprintf(stderr, "vrhost: frame %llu dropped: %s\n", (unsigned long long)lf.frame_id, e.what());
				has_failed = true;
			}
			catch (...)
			{
				fprintf(stderr, "vrhost: frame %llu dropped: unknown error\n", (unsigned long long)lf.frame_id);
				has_failed = true;
			}
		}
		clear(j);
		{
			std::lock_guard l(jm);
			busy = false;
		}
		jcv.notify_all();
	}
}

VrPipeline::VrPipeline(VrSession & session, int link_fd, const std::string & mach_name, CompositorOptions opt,
                       uint32_t frames_in_flight) :
        session(session), opt(opt), in_flight(frames_in_flight)
{
	server = std::make_unique<VrLinkServer>(
	        link_fd, mach_name, [this](const LinkFrame & f) { on_frame(f); },
	        [this](const void * m, size_t n) { on_message(m, n); }, [this] { on_frame_error(); },
	        true,
	        [this](std::span<const IOSurfaceID> sids) {
		        std::lock_guard lock(m);
		        if (bridge)
			        bridge->drop_surfaces(sids);
	        });
	clock = std::thread([this] { frame_clock(); });
}

const char * VrPipeline::upscaler() const
{
	return last_upscaler.load();
}

VrPipeline::~VrPipeline()
{
	quit = true;
	in_flight.shutdown();
	if (clock.joinable())
		clock.join();
	if (server)
		server->stop(); // joins the link thread while fd stays open for async releases
	if (bridge)
		bridge->wait_idle(); // joins all async GPU completion handlers before bridge/sink/server destroy
	server.reset();
	bridge.reset();
	sink.reset(); // joins the encode thread before the state on_sent uses goes away
}

// OpenXR grip pose -> SteamVR "raw" pose of an Oculus Touch controller. OpenVR titles bind /user/hand/*/pose/raw
// (VRChat's bindings_oculus_touch.json does); handing them the OpenXR grip pose puts the hands ~10 cm and ~20 deg off,
// and the avatar's IK bends the elbow to make up for it. Offset from xrizer (src/input/profiles/oculus_touch.rs,
// offset_grip_pose: the inverse of the controller's "openxr_grip" in SteamVR's render model): raw = grip * inverse(
// T(+-0.007, -0.00182941, 0.1019482) * Rx(20.6 deg)), applied like xrizer's raw space (grip action space with that pose).
static std::array<float, 4> qmul(const std::array<float, 4> & a, const std::array<float, 4> & b)
{
	return {a[3] * b[0] + a[0] * b[3] + a[1] * b[2] - a[2] * b[1], a[3] * b[1] - a[0] * b[2] + a[1] * b[3] + a[2] * b[0],
	        a[3] * b[2] + a[0] * b[1] - a[1] * b[0] + a[2] * b[3], a[3] * b[3] - a[0] * b[0] - a[1] * b[1] - a[2] * b[2]};
}

static std::array<float, 3> cross(const std::array<float, 3> & a, const std::array<float, 3> & b)
{
	return {a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]};
}

static std::array<float, 3> qrot(const std::array<float, 4> & q, const std::array<float, 3> & v)
{
	std::array<float, 3> u{q[0], q[1], q[2]}, t = cross(u, v);
	for (auto & x: t)
		x *= 2;
	auto c = cross(u, t);
	return {v[0] + q[3] * t[0] + c[0], v[1] + q[3] * t[1] + c[1], v[2] + q[3] * t[2] + c[2]};
}

static std::optional<TrackedPose> touch_grip_to_raw(std::optional<TrackedPose> t, int hand)
{
	if (not t)
		return t;
	const float half = 20.6f * float(M_PI) / 180.f / 2.f;
	const std::array<float, 4> q_off{-std::sin(half), 0, 0, std::cos(half)}; // inverse of Rx(20.6 deg)
	const std::array<float, 3> t_grip{hand ? -0.007f : 0.007f, -0.00182941f, 0.1019482f};
	auto r = qrot(q_off, t_grip);
	const std::array<float, 3> t_off{-r[0], -r[1], -r[2]};
	auto d = qrot(t->pose.orientation, t_off); // offset in the tracking space
	for (int i = 0; i < 3; i++)
		t->pose.position[i] += d[i];
	t->pose.orientation = qmul(t->pose.orientation, q_off);
	auto w = cross(t->angular_velocity, d); // the raw point moves with the controller's rotation too
	for (int i = 0; i < 3; i++)
		t->linear_velocity[i] += w[i];
	return t;
}

static vrl_pose to_vrl(const std::optional<TrackedPose> & t)
{
	vrl_pose p{};
	p.orientation[3] = 1;
	if (not t)
		return p;
	std::copy(t->pose.orientation.begin(), t->pose.orientation.end(), p.orientation);
	std::copy(t->pose.position.begin(), t->pose.position.end(), p.position);
	std::copy(t->linear_velocity.begin(), t->linear_velocity.end(), p.lin_vel);
	std::copy(t->angular_velocity.begin(), t->angular_velocity.end(), p.ang_vel);
	p.flags = (t->orientation_valid ? VRL_POSE_VALID : 0) | (t->position_valid ? VRL_POSE_TRACKED : 0) | VRL_POSE_VEL;
	return p;
}

vrl_state VrPipeline::default_view()
{
	// Meta Quest 3 under WiVRn v26.9 (live 2026-10-16/17/19): 1836x1924 per eye, 90 Hz, its asymmetric FOV as the
	// headset reports it (left eye -54/+40 deg horizontal, +44/-55 deg vertical; right eye mirrored). A game that
	// starts before the headset keeps this projection, so it has to be the real headset's.
	vrl_state s{};
	s.h = {VRL_STATE, sizeof s};
	s.eye_width = 1836;
	s.eye_height = 1924;
	s.refresh_hz = 90;
	s.ipd_m = 0.064f;
	const float fov[2][4] = {{-0.94f, 0.70f, 0.77f, -0.96f}, {-0.70f, 0.94f, 0.77f, -0.96f}};
	memcpy(s.fov, fov, sizeof fov);
	s.profile = VRL_PROFILE_TOUCH;
	snprintf(s.name, sizeof s.name, "Meta Quest 3");
	return s;
}

void VrPipeline::send_state(bool connected)
{
	vrl_state s{};
	s.h = {VRL_STATE, sizeof s};
	s.connected = connected;
	if (auto info = connected ? session.headset() : std::nullopt)
	{
		// Without host foveation the compositor only converts, so the guest renders at the stream size (A2).
		bool own_size = info->render_eye_width and info->foveation != FoveationModel::none;
		s.eye_width = own_size ? info->render_eye_width : info->eye_width;
		s.eye_height = own_size ? info->render_eye_height : info->eye_height;
		s.refresh_hz = refresh ? refresh.load() : info->preferred_refresh_rate;
		for (int e = 0; e < 2; e++)
		{
			s.fov[e][0] = info->fov[e].left;
			s.fov[e][1] = info->fov[e].right;
			s.fov[e][2] = info->fov[e].up;
			s.fov[e][3] = info->fov[e].down;
		}
		std::array<Pose, 2> eye;
		std::array<Fov, 2> fov;
		session.views_at(now_ns(), eye, fov);
		float d2 = 0;
		for (int i = 0; i < 3; i++)
			d2 += (eye[1].position[i] - eye[0].position[i]) * (eye[1].position[i] - eye[0].position[i]);
		s.ipd_m = d2 > 0 ? std::sqrt(d2) : 0.064f;
		s.profile = VRL_PROFILE_TOUCH; // WiVRn clients: Quest/Pico touch-style controllers
		snprintf(s.name, sizeof s.name, "%s", info->name.c_str());
		std::lock_guard vl(view_mutex);
		last_view = s;
	}
	else
	{
		// No headset (not yet, or it left): the game keeps an HMD with the last headset's view, or a Quest 3's before
		// the first one, as SteamVR keeps an HMD in standby. A game that starts now never sees a 0x0 / zero-FOV
		// headset, and one already running keeps its projection; only `connected` changes.
		std::lock_guard vl(view_mutex);
		s = last_view.eye_width ? last_view : default_view();
		s.connected = 0;
	}
	server->send(&s, sizeof s);
}

void VrPipeline::on_connected(const HeadsetInfo & h)
{
	in_flight.reset();
	refresh = h.preferred_refresh_rate;
	send_state(true);
}

void VrPipeline::on_disconnected()
{
	{
		std::lock_guard lock(m);
		if (bridge)
			bridge->wait_idle();
	}
	in_flight.reset();
	{
		std::lock_guard l(input_mutex);
		memset(input, 0, sizeof input);
		input_time = now_ns();
	}
	send_state(false);
	send_input();
}

void VrPipeline::on_refresh_rate(float hz)
{
	refresh = hz;
	send_state(true);
}

void VrPipeline::send_input()
{
	vrl_input m{};
	m.h = {VRL_INPUT, sizeof m};
	m.profile = VRL_PROFILE_TOUCH;
	{
		std::lock_guard l(input_mutex);
		m.time = input_time;
		memcpy(m.value, input, sizeof m.value);
	}
	server->send(&m, sizeof m);
}

void VrPipeline::on_input(std::span<const InputValue> values)
{
	vrl_input m{};
	{
		std::lock_guard l(input_mutex);
		bool changed = false;
		for (auto & v: values)
		{
			int hand, index;
			if (not wivrn_input_to_vrl(v.id, hand, index))
				continue;
			changed |= input[hand][index] != v.value;
			input[hand][index] = v.value;
			input_time = std::max<int64_t>(input_time, v.last_change);
		}
		if (not changed)
			return;
		m.h = {VRL_INPUT, sizeof m};
		m.time = input_time;
		m.profile = VRL_PROFILE_TOUCH;
		memcpy(m.value, input, sizeof m.value);
	}
	server->send(&m, sizeof m);
}

void VrPipeline::on_message(const void * msg, size_t n)
{
	auto h = static_cast<const vrl_header *>(msg);
	if (h->type == VRL_HELLO and n >= offsetof(vrl_hello, caps))
	{
		send_state(session.connected());
		send_input();
		return;
	}
	if (h->type == VRL_HAPTICS and n == sizeof(vrl_haptics))
	{
		auto hp = static_cast<const vrl_haptics *>(msg);
		session.haptics(hp->hand ? Device::right_grip : Device::left_grip, hp->duration_s, hp->frequency, hp->amplitude);
		haptics++;
	}
}

// The pacer's frame cadence, forwarded: the guest's WaitGetPoses returns on VRL_TIMING with the poses for its
// display time, and submits with that frame id (WiVRn matches the headset's feedback by it). The render divisor goes
// along, so that the guest waits for the pacer's next frame instead of rendering frames in between.
void VrPipeline::frame_clock()
{
	set_encode_thread_qos();
	uint64_t issued = 0; // the last frame id sent to the guest
	while (not quit and not server->peer_closed())
	{
		if (not session.connected())
		{
			std::this_thread::sleep_for(std::chrono::milliseconds(20));
			continue;
		}
		bool held = false;
		if (in_flight.enabled())
			in_flight.wait(issued, ns(1e9 / std::max(refresh.load(), 1.0f)), now_ns(), &held);
		FrameTiming t = session.next_frame_timing(held);
		issued = t.frame_id;
		vrl_timing tm{};
		tm.h = {VRL_TIMING, sizeof tm};
		tm.frame_id = t.frame_id;
		tm.wake_up = t.wake_up;
		tm.predicted_display = t.predicted_display;
		tm.refresh_hz = refresh;
		tm.render_divisor = t.render_divisor;
		vrl_poses ps{};
		ps.h = {VRL_POSES, sizeof ps};
		ps.time = t.predicted_display;
		for (int d = 0; d < VRL_DEV_COUNT; d++)
		{
			auto pose = session.pose_at(Device(d), t.predicted_display);
			if (Device(d) == Device::left_grip or Device(d) == Device::right_grip)
				pose = touch_grip_to_raw(pose, Device(d) == Device::right_grip);
			ps.pose[d] = to_vrl(pose);
		}
		// poses first: the guest's frame starts on the timing packet
		server->send(&ps, sizeof ps);
		if (server->send(&tm, sizeof tm))
		{
			timings++;
			in_flight.released(t.frame_id, now_ns());
		}
	}
}

bool VrPipeline::peer_closed() const
{
	return server->peer_closed();
}

void VrPipeline::on_frame_error()
{
	std::lock_guard lock(m);
	if (bridge)
		bridge->wait_idle();
	bridge.reset();
	sink.reset();
	w = h = up_w = up_h = 0;
	vd_fov = sbs_mode = false;
}

void VrPipeline::on_frame(const LinkFrame & f)
{
	st.received++;
	auto release_images = [&] {
		for (int e = 0; e < 2; e++)
			server->release(f.swapchain_id[e], f.image_index[e], f.frame_id);
	};
	auto info = session.connected() ? session.headset() : std::nullopt;
	if (not info or not info->eye_width)
	{
		st.no_headset++;
		release_images();
		in_flight.ready(f.frame_id, f.received_time, f.app_submit_time, f.ready_time ? f.ready_time : f.received_time);
		return;
	}
	std::lock_guard lock(m);
	CompositorOptions o = opt;
	o.vd_foveation = info->foveation == FoveationModel::vd;
	if (info->nominal_render_width > info->render_eye_width) // render scale < 1: upscale to the headset's size
	{
		o.upscale_w = info->nominal_render_width;
		o.upscale_h = info->nominal_render_height;
	}
	bool sbs = session.prefers_sbs();
	if (info->eye_width != w or info->eye_height != h or not bridge or o.upscale_w != up_w or o.upscale_h != up_h or
	    o.vd_foveation != vd_fov or sbs != sbs_mode or sink->failed())
	{
		if (bridge)
			bridge->wait_idle();
		bridge.reset();
		sink.reset();
		sink = std::make_unique<SessionEncoderSink>(session, info->eye_width, info->eye_height,
		                                            [this](const LinkFrame & lf, int64_t sent) { on_sent(lf, sent); },
		                                            &st.superseded, &st.encode_stalls, &last_encode_ns, sbs);
		bridge = std::make_unique<CompositorBridge>(info->eye_width, info->eye_height, *sink, o);
		up_w = o.upscale_w;
		up_h = o.upscale_h;
		vd_fov = o.vd_foveation;
		sbs_mode = sbs;
		w = info->eye_width;
		h = info->eye_height;
	}
	std::array<uint32_t, 6> geo{f.eye[0].w, f.eye[0].h, f.eye[1].w, f.eye[1].h, f.eye[0].pixel_format,
	                            uint32_t(f.eye[0].flip_y) | uint32_t(f.eye[0].srgb) << 1};
	if (geo != last_geometry)
	{
		last_geometry = geo;
		printf("[vrhost] game eye images: left %ux%u right %ux%u, format %u%s%s; headset eye %ux%u, render fov L %.2f/%.2f/%.2f/%.2f\n",
		       geo[0], geo[1], geo[2], geo[3], geo[4], f.eye[0].flip_y ? ", bottom-up" : "", f.eye[0].srgb ? ", sRGB" : "",
		       info->render_eye_width, info->render_eye_height, f.fov[0].left, f.fov[0].right, f.fov[0].up, f.fov[0].down);
		fflush(stdout);
	}
	const LinkFrame * frame = &f;
	LinkFrame fixed;
	if (f.fov[0].right - f.fov[0].left <= 0 or f.fov[1].right - f.fov[1].left <= 0)
	{
		fixed = f;
		for (int e = 0; e < 2; e++)
			fixed.fov[e] = {info->fov[e].left, info->fov[e].right, info->fov[e].up, info->fov[e].down};
		frame = &fixed;
	}
	auto cache0 = bridge->out_cache_stats();
	bridge->submit_async(
	        *frame,
	        +[](void * ctx, const LinkFrame & cf, bool, int64_t gpu_ns, bool superseded) {
		        static_cast<VrPipeline *>(ctx)->on_composed(cf, gpu_ns, superseded);
	        },
	        this);
	auto cache1 = bridge->out_cache_stats();
	st.out_cache_hits += cache1.hits - cache0.hits;
	st.out_cache_misses += cache1.misses - cache0.misses;
}

void VrPipeline::on_composed(const LinkFrame & cf, int64_t gpu_ns, bool superseded)
{
	server->release(cf.swapchain_id[0], cf.image_index[0], cf.frame_id);
	server->release(cf.swapchain_id[1], cf.image_index[1], cf.frame_id);
	int64_t now = now_ns();
	last_upscaler = bridge->last_upscaler();
	last_compose_gpu_ns = gpu_ns;
	int64_t copied = cf.ready_time ? cf.ready_time
	                               : std::max<int64_t>(cf.app_submit_time, now - std::max<int64_t>(gpu_ns, 0));
	in_flight.ready(cf.frame_id, cf.received_time ? cf.received_time : now, cf.app_submit_time, copied, superseded);
}

void VrPipeline::on_sent(const LinkFrame & f, int64_t sent)
{
	in_flight.encoded(sent, last_encode_ns.load(std::memory_order_relaxed));
	st.submitted++;
	int64_t gpu = last_compose_gpu_ns.load();
	st.last_compose_gpu_ns = gpu;
	st.last_latency_ns = sent - f.app_submit_time;
	std::lock_guard l(lat_mutex);
	if (lat.total.size() < 100'000)
	{
		int64_t ready = f.ready_time ? f.ready_time : f.app_submit_time;
		int64_t host_start = std::max(f.received_time, ready);
		lat.submit_to_copied.push_back((ready - f.app_submit_time) / 1e6);
		lat.copied_to_received.push_back(std::max<int64_t>(0, f.received_time - ready) / 1e6);
		lat.received_to_sent.push_back((sent - host_start) / 1e6);
		lat.total.push_back((sent - f.app_submit_time) / 1e6);
		lat.compose_gpu.push_back(gpu / 1e6);
	}
}

PipelineLatency VrPipeline::take_latency()
{
	std::lock_guard l(lat_mutex);
	return std::exchange(lat, {});
}
} // namespace vrhost
