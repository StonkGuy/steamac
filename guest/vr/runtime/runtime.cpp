// SPDX-License-Identifier: Apache-2.0
#include "runtime.h"

#include <errno.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <stdio.h>

#include <algorithm>
#include <cmath>
#include <utility>

#include "log.h"
#include "vrmath.h"

namespace svr {
int64_t now_ns() {
  timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}

// how often wait_frame asks again for a pacer frame that is due but not out yet (the host sends it at its wake-up;
// it reaches the exporter a few microseconds later)
static constexpr int64_t kPacerPollNs = 250000;
// the longest wait_frame waits for one pacer frame (a backstop: the exporter stops flagging PACER_LIVE first)
static constexpr int64_t kPacerWaitMaxNs = 200000000;

static void sleep_until(int64_t t) {
  if (t <= 0) return;
#ifdef __linux__
  timespec ts{(time_t)(t / 1000000000), (long)(t % 1000000000)};
  while (clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &ts, nullptr) == EINTR) {
  }
#else
  int64_t rem = t - now_ns();
  if (rem <= 0) return;
  timespec ts{(time_t)(rem / 1000000000), (long)(rem % 1000000000)};
  while (nanosleep(&ts, &ts) == -1 && errno == EINTR) {
  }
#endif
}

static float clamp_tracker_dt(int64_t dt_ns) {
  float dt = (float)dt_ns * 1e-9f;
  return dt < -0.1f ? -0.1f : dt > 0.1f ? 0.1f : dt;
}

static int device_to_svr(vr::TrackedDeviceIndex_t i) {
  return i == kHmd ? SVR_DEV_HEAD : i == kLeft ? SVR_DEV_LEFT_GRIP : i == kRight ? SVR_DEV_RIGHT_GRIP : -1;
}

Runtime &Runtime::get() {
  static Runtime *rt = new Runtime();  // never destroyed: the app may call into it from atexit handlers
  return *rt;
}

bool Runtime::ready() const {
  std::lock_guard<std::mutex> g(m_);
  return transport_ != nullptr;
}

vr::EVRInitError Runtime::finish_init_locked(std::shared_ptr<Transport> t, vr::EVRApplicationType type) {
  transport_ = std::move(t);
  svr_hello_req req{};
  req.h = {SVR_HELLO, sizeof(req)};
  req.version = SVR_VERSION;
  req.pid = (uint32_t)getpid();
  strncpy(req.app_key, app_key.c_str(), sizeof(req.app_key) - 1);
  svr_hello_rep rep{};
  int r = transport_->call(&req.h, &rep.h, sizeof(rep));
  if (r || rep.h.op != SVR_HELLO || rep.version != SVR_VERSION) {
    SVR_ERR("host hello failed (%d, version %u)", r, rep.version);
    transport_.reset();
    return vr::VRInitError_Init_HmdNotFound;
  }
  hello_ = rep;
  // hosts since vr-polish send a view also without a headset (the last one's, or a Quest 3's): use it at once
  hello_view_ = rep.eye_width && rep.fov[0][1] - rep.fov[0][0] > 0;
  frames_presented_.store(0, std::memory_order_relaxed);
  SVR_INFO("init app type %d over %s: %s %ux%u per eye %.0f Hz connected=%u", (int)type, transport_->name(),
           rep.name, rep.eye_width, rep.eye_height, rep.refresh_hz, rep.connected);
  if (!connected_[0]) {  // the HMD is present from VR_Init on (standby while no headset is connected)
    connected_[0] = true;
    vr::VREvent_t ev{};
    ev.eventType = vr::VREvent_TrackedDeviceActivated;
    ev.trackedDeviceIndex = 0;
    events_.push_back(ev);
  }
  return vr::VRInitError_None;
}

static bool is_registry_init_probe(const char *startup) {
  if (!startup) return false;
  const char *k = strstr(startup, "\"steamac_registry_init\"");
  if (!k) return false;
  k += sizeof("\"steamac_registry_init\"") - 1;
  while (*k == ' ' || *k == '\t' || *k == '\r' || *k == '\n') k++;
  if (*k != ':') return false;
  k++;
  while (*k == ' ' || *k == '\t' || *k == '\r' || *k == '\n') k++;
  if (strncmp(k, "true", 4) != 0) return false;
  char next = k[4];
  return !(next >= 'a' && next <= 'z') && !(next >= 'A' && next <= 'Z') && next != '_';
}

vr::EVRInitError Runtime::init(vr::EVRApplicationType type, const char *startup) {
  std::lock_guard<std::mutex> g(m_);
  if (transport_ || secondary_.load(std::memory_order_acquire)) return vr::VRInitError_None;
  if (type == vr::VRApplication_Utility && is_registry_init_probe(startup)) {
    probe_only_.store(true, std::memory_order_release);
    hello_ = svr_hello_rep{};
    hello_.h = {SVR_HELLO, sizeof(hello_)};
    hello_.version = SVR_VERSION;
    hello_.connected = 1;
    snprintf(hello_.name, sizeof(hello_.name), "steamac HMD");
    SVR_INFO("init registry probe (no host link)");
    return vr::VRInitError_None;
  }
  probe_only_.store(false, std::memory_order_release);
  // Only a scene app owns the host link. A companion (background, overlay, utility) that can reach it too, such as a
  // D3D11 program on the DXMT path, whose device loads wmtr, would otherwise take it from the game: it uses the scene
  // app's mirror instead. A background app does not start a VR session of its own, as on SteamVR.
  if (type != vr::VRApplication_Scene && init_secondary_locked()) return vr::VRInitError_None;
  if (type == vr::VRApplication_Background) {
    SVR_ERR("background app and no scene app running: not taking the host link");
    return vr::VRInitError_Init_NoServerForBackgroundApp;
  }
  std::shared_ptr<Transport> t = Transport::open_default();
  if (!t) {
    SVR_ERR("no host link (DXMT/wmtr not loaded in this process and STEAMAC_VR_SOCKET not set)");
    return vr::VRInitError_Init_HmdNotFound;
  }
  return finish_init_locked(std::move(t), type);
}

vr::EVRInitError Runtime::init_with_transport(std::unique_ptr<Transport> t, vr::EVRApplicationType type) {
  std::lock_guard<std::mutex> g(m_);
  if (transport_ || secondary_) return vr::VRInitError_None;
  if (!t) return vr::VRInitError_Init_HmdNotFound;
  return finish_init_locked(std::shared_ptr<Transport>(std::move(t)), type);
}

// A process without a host link (a companion app such as a full-body estimator, an overlay, a driver host) shares the
// scene app's view of the headset through the tracked-device table's mirror, if a scene app is running (its mirror
// sequence moves within 250 ms).
bool Runtime::init_secondary_locked() {
  if (!trk_.open(nullptr, false)) return false;
  svr_trk_mirror m{};
  bool live = false;
  for (int i = 0; i < 25 && !live; i++) {
    uint32_t s0 = trk_.read_mirror(&m);
    sleep_until(now_ns() + 10000000);
    live = s0 && trk_.read_mirror(&m) != s0;
  }
  if (!live) {
    trk_.close();
    return false;
  }
  for (int i = 0; i < 25 && !trk_view_.mirror_live(trk_, now_ns(), &m); i++) sleep_until(now_ns() + 10000000);
  secondary_.store(true, std::memory_order_release);
  hello_ = svr_hello_rep{};
  hello_.h = {SVR_HELLO, sizeof(hello_)};
  hello_.version = SVR_VERSION;
  hello_.connected = m.connected;
  hello_.eye_width = m.eye_width, hello_.eye_height = m.eye_height;
  hello_.refresh_hz = m.refresh_hz, hello_.ipd_m = m.ipd_m;
  memcpy(hello_.fov, m.fov, sizeof(hello_.fov));
  hello_.profile = m.profile;
  snprintf(hello_.name, sizeof(hello_.name), "steamac HMD");
  hello_view_ = true;
  frames_presented_.store(0, std::memory_order_relaxed);
  SVR_INFO("init without a host link: poses from the scene app's mirror in %s", TrackerTable::default_path().c_str());
  connected_[0] = true;
  vr::VREvent_t ev{};
  ev.eventType = vr::VREvent_TrackedDeviceActivated;
  events_.push_back(ev);
  return true;
}

void Runtime::shutdown() {
  svr_wmtvr_submit to_flush{};
  std::shared_ptr<Transport> t;
  PendingAction act = PendingAction::None;
  std::unique_lock<std::mutex> sg(submit_m_);
  {
    std::lock_guard<std::mutex> g(m_);
    act = take_pending_locked(&to_flush, &t);
    transport_.reset();
    trk_.close();
    trk_view_ = TrackerView{};
    secondary_.store(false, std::memory_order_release);
    probe_only_.store(false, std::memory_order_release);
    hello_ = {};
    hello_view_ = false;
    latest_ = {};
    frame_ = {};
    clock_offset_ = 0;
    last_vsync_ = 0;
    last_fetch_ns_ = 0;
    stats_logged_ = 0;
    stats_head_invalid_ = 0;
    for (int i = 0; i < 3; i++) stats_head_min_[i] = 1e9f, stats_head_max_[i] = -1e9f;
    memset(logged_geometry_, 0, sizeof(logged_geometry_));
    logged_head_flags_ = ~0u;
    pending_eye_[0] = pending_eye_[1] = false;
    pending_valid_ = false;
    trk_retry_ = 0;
    secondary_frame_ = 0;
    events_.clear();
    memset(connected_, 0, sizeof(connected_));
  }
  flush_pending_locked(act, to_flush, t);
}

svr_hello_rep Runtime::hello() const {
  std::lock_guard<std::mutex> g(m_);
  return hello_;
}

float Runtime::refresh_hz() const {
  std::lock_guard<std::mutex> g(m_);
  return latest_.refresh_hz > 0 ? latest_.refresh_hz : hello_.refresh_hz > 0 ? hello_.refresh_hz : 90.0f;
}

float Runtime::ipd_m() const {
  std::lock_guard<std::mutex> g(m_);
  return hello_.ipd_m > 0 ? hello_.ipd_m : 0.063f;
}

void Runtime::hmd_info(char *name, size_t cap, uint32_t *profile) const {
  std::lock_guard<std::mutex> g(m_);
  if (profile) *profile = latest_.profile ? latest_.profile : hello_.profile;
  if (name && cap) {
    const char *src = hello_.name[0] ? hello_.name : "steamac HMD";
    size_t n = strnlen(src, cap - 1);
    memcpy(name, src, n);
    name[n] = 0;
  }
}

// caller holds no lock
bool Runtime::fetch_frame_common(const std::shared_ptr<Transport> &t, const svr_hdr *req, bool *need_view,
                                 svr_frame_rep *rep, int64_t *now_out, int64_t *offset_out) {
  *rep = {};
  int r = t->call(req, &rep->h, sizeof(*rep));
  int64_t now = now_ns();
  if (r || rep->h.op != SVR_FRAME || rep->h.size != sizeof(*rep)) {
    SVR_ERR("frame request failed (%d)", r);
    return false;
  }
  if (rep->connected && *need_view) {
    // VR_Init ran before a headset connected: its hello had no eye size, FOV or IPD (GetProjectionRaw would be all
    // zero). Ask again now that the host has the headset's view.
    svr_hello_req hq{};
    hq.h = {SVR_HELLO, sizeof(hq)};
    hq.version = SVR_VERSION;
    hq.pid = (uint32_t)getpid();
    strncpy(hq.app_key, app_key.c_str(), sizeof(hq.app_key) - 1);
    svr_hello_rep hr{};
    if (t->call(&hq.h, &hr.h, sizeof(hr)) == 0 && hr.h.op == SVR_HELLO && hr.connected && hr.eye_width) {
      std::lock_guard<std::mutex> g(m_);
      if (transport_ != t) return false;
      hello_ = hr;
      hello_view_ = true;
      *need_view = false;
      SVR_INFO("headset view: %s %ux%u per eye %.0f Hz", hr.name, hr.eye_width, hr.eye_height, hr.refresh_hz);
    }
  }
  *now_out = now;
  *offset_out = now - rep->host_now;
  return true;
}

bool Runtime::fetch_rep(const std::shared_ptr<Transport> &t, uint64_t last_frame_id, bool *need_view,
                        svr_frame_rep *rep, int64_t *now_out, int64_t *offset_out) {
  svr_frame_req req{};
  req.h = {SVR_FRAME, sizeof(req)};
  req.last_frame_id = last_frame_id;
  return fetch_frame_common(t, &req.h, need_view, rep, now_out, offset_out);
}

bool Runtime::wait_frame_rep(const std::shared_ptr<Transport> &t, uint64_t last_frame_id, uint64_t timeout_ns,
                             bool *need_view, svr_frame_rep *rep, int64_t *now_out, int64_t *offset_out) {
  svr_wait_frame_req req{};
  req.h = {SVR_WAIT_FRAME, sizeof(req)};
  req.last_frame_id = last_frame_id;
  req.timeout_ns = timeout_ns;
  return fetch_frame_common(t, &req.h, need_view, rep, now_out, offset_out);
}

// caller holds no lock
bool Runtime::fetch(svr_frame_rep *out) {
  std::shared_ptr<Transport> t;
  uint64_t last_frame_id = 0;
  bool sec = false, need_view = false;
  {
    std::lock_guard<std::mutex> g(m_);
    sec = secondary_.load(std::memory_order_acquire);
    if (!sec) {
      if (!transport_) return false;
      t = transport_;
      last_frame_id = frame_.frame_id;
      need_view = !hello_view_;
    }
  }
  if (sec) return fetch_mirror(out);
  svr_frame_rep rep{};
  int64_t now = 0, offset = 0;
  if (!fetch_rep(t, last_frame_id, &need_view, &rep, &now, &offset)) return false;
  std::lock_guard<std::mutex> g(m_);
  if (transport_ != t) return false;
  clock_offset_ = offset;
  last_fetch_ns_ = now;
  update_latest_locked(rep);
  refresh_trackers_locked(now, &rep);
  if (out) *out = rep;
  return true;
}

// the scene app's snapshot from the mirror, as if it came from the host (guest clock: offset 0)
bool Runtime::fetch_mirror(svr_frame_rep *out) {
  int64_t now = now_ns();
  std::lock_guard<std::mutex> g(m_);
  if (!secondary_.load(std::memory_order_acquire)) return false;
  svr_trk_mirror m{};
  bool live = trk_view_.mirror_live(trk_, now, &m);
  svr_frame_rep rep{};
  rep.h = {SVR_FRAME, sizeof(rep)};
  rep.frame_id = ++secondary_frame_;
  rep.host_now = rep.wake_up = rep.predicted_display = now;
  rep.pose_time = trk_view_.mirror_seen;
  rep.refresh_hz = m.refresh_hz;
  rep.connected = live && m.connected;
  rep.profile = m.profile;
  rep.ipd_m = m.ipd_m;
  memcpy(rep.fov, m.fov, sizeof(rep.fov));
  memcpy(rep.pose, m.pose, sizeof(rep.pose));
  memcpy(rep.input, m.input, sizeof(rep.input));
  clock_offset_ = 0;
  last_fetch_ns_ = now;
  update_latest_locked(rep);
  refresh_trackers_locked(now, nullptr);
  if (out) *out = rep;
  return true;
}

void Runtime::update_latest_locked(const svr_frame_rep &rep) {
  latest_ = rep;
  hello_.connected = rep.connected;
  // device connection changes become OpenVR events. The HMD stays connected while the runtime is up, as SteamVR
  // keeps it in standby when the headset leaves: its pose turns invalid, the game keeps running and rendering.
  bool conn[kDeviceCount] = {true,
                             rep.connected && (rep.pose[SVR_DEV_LEFT_GRIP].flags & SVR_POSE_VALID),
                             rep.connected && (rep.pose[SVR_DEV_RIGHT_GRIP].flags & SVR_POSE_VALID)};
  for (uint32_t i = 0; i < kDeviceCount; i++) {
    if (conn[i] != connected_[i]) {
      connected_[i] = conn[i];
      vr::VREvent_t ev{};
      ev.eventType = conn[i] ? vr::VREvent_TrackedDeviceActivated : vr::VREvent_TrackedDeviceDeactivated;
      ev.trackedDeviceIndex = i;
      events_.push_back(ev);
    }
  }
}

// Opens the tracked-device table on first use (a scene app creates it so sources can join at any time; retried at
// most once a second while it cannot be opened), publishes the mirror (scene app: `rep`), and turns tracker
// connection changes into OpenVR events. Cost per call: one seqlocked copy per slot.
void Runtime::refresh_trackers_locked(int64_t now, const svr_frame_rep *rep) {
  if (!trk_.is_open()) {
    if (now < trk_retry_) return;
    trk_retry_ = now + 1000000000LL;
    if (!trk_.open(nullptr, rep != nullptr)) return;
    SVR_INFO("tracked-device table %s open", TrackerTable::default_path().c_str());
  }
  if (rep) {
    svr_trk_mirror m{};
    m.connected = rep->connected;
    m.profile = rep->profile ? rep->profile : hello_.profile;
    m.refresh_hz = rep->refresh_hz;
    m.ipd_m = rep->ipd_m;
    memcpy(m.fov, rep->fov, sizeof(m.fov));
    m.eye_width = hello_.eye_width, m.eye_height = hello_.eye_height;
    memcpy(m.pose, rep->pose, sizeof(m.pose));
    memcpy(m.input, rep->input, sizeof(m.input));
    trk_.write_mirror(m);
  }
  uint32_t changed = trk_view_.refresh(trk_, now);
  for (uint32_t i = 0; changed; i++, changed >>= 1) {
    if (!(changed & 1)) continue;
    const TrackerView::Dev &v = trk_view_.dev[i];
    connected_[kTrackerBase + i] = v.connected;
    vr::VREvent_t ev{};
    ev.eventType = v.connected ? vr::VREvent_TrackedDeviceActivated : vr::VREvent_TrackedDeviceDeactivated;
    ev.trackedDeviceIndex = kTrackerBase + i;
    events_.push_back(ev);
    SVR_INFO("tracker %u %s: serial %s class %u role %s", kTrackerBase + i, v.connected ? "connected" : "disconnected",
             v.d.serial, v.d.device_class, tracker_role_setting(v.d.role));
  }
}

bool Runtime::poll() { return fetch(nullptr); }

bool Runtime::poll_recent(int64_t max_age_ns) {
  int64_t now = now_ns();
  {
    std::lock_guard<std::mutex> g(m_);
    if (last_fetch_ns_ && (transport_ || secondary_.load(std::memory_order_acquire)) && now - last_fetch_ns_ < max_age_ns) return true;
  }
  return fetch(nullptr);
}

bool Runtime::wait_frame(vr::TrackedDevicePose_t *render, uint32_t nrender, vr::TrackedDevicePose_t *game,
                         uint32_t ngame, int64_t *frame_start) {
  svr_wmtvr_submit to_flush{};
  std::shared_ptr<Transport> flush_t, t;
  PendingAction flush_act = PendingAction::None;
  bool sec = false, need_view = false, wait_frame_cap = false;
  uint64_t last_fid = 0;
  float sec_hz = 90.0f;
  {
    std::lock_guard<std::mutex> sg(submit_m_);
    {
      std::lock_guard<std::mutex> g(m_);
      flush_act = take_pending_locked(&to_flush, &flush_t);
      sec = secondary_.load(std::memory_order_acquire);
      t = transport_;
      last_fid = frame_.frame_id;
      need_view = !hello_view_;
      wait_frame_cap = (hello_.flags & SVR_HELLO_CAP_WAIT_FRAME) != 0;
      sec_hz = latest_.refresh_hz > 0 ? latest_.refresh_hz : hello_.refresh_hz > 0 ? hello_.refresh_hz : 90.0f;
    }
    flush_pending_locked(flush_act, to_flush, flush_t);
  }
  svr_frame_rep rep{};
  if (sec) {
    sleep_until(now_ns() + (int64_t)(1e9f / sec_hz));  // no host frame clock: pace at refresh
    if (!fetch_mirror(&rep)) return false;
    std::lock_guard<std::mutex> g(m_);
    if (!secondary_.load(std::memory_order_acquire)) return false;
    int64_t now = last_fetch_ns_;
    if (frame_.frame_id) last_vsync_ = host_to_guest(frame_.predicted_display);
    frame_ = rep;
    fill_frame_poses_locked(render, nrender, game, ngame);
    if (render && nrender && log_enabled(1)) note_render_head_locked(render[kHmd], now);
    if (frame_start) *frame_start = now;
    return true;
  }
  if (!t) return false;
  int64_t now = 0, offset = 0;
  if (!fetch_rep(t, last_fid, &need_view, &rep, &now, &offset)) return false;
  int64_t wake = rep.wake_up + offset;
  if (wake > now) {
    sleep_until(wake);
    if (!fetch_rep(t, last_fid, &need_view, &rep, &now, &offset)) return false;  // fresher prediction for the same frame
  }
  // The host's pacer runs but its next frame is not out yet (spacewarp releases one every other display period; the
  // host holds one while the GPU is behind): wait for it instead of rendering a frame the headset never asked for,
  // which only queues GPU work ahead of the frames it does show. Bounded, so a pacer that stops (headset gone) leaves
  // the game on the local cadence; the bound is time, not display periods, since the host holds a timing for a whole
  // GPU frame of a GPU-bound game (exporter: PACER_LIVE ends WMTR_VR_PACER_LIVE_NS = 150 ms after the last timing).
  if ((rep.flags & SVR_FRAME_PACER_LIVE) && !(rep.flags & SVR_FRAME_FROM_PACER)) {
    int64_t period = (int64_t)(1e9f / (rep.refresh_hz > 0 ? rep.refresh_hz : 90.0f));
    int64_t cur = now;
    int64_t give_up = cur + std::max<int64_t>(4 * period, kPacerWaitMaxNs);
    if (wait_frame_cap) {
      while ((rep.flags & SVR_FRAME_PACER_LIVE) && !(rep.flags & SVR_FRAME_FROM_PACER) && rep.connected && cur < give_up) {
        int64_t prev_cur = cur;
        if (!wait_frame_rep(t, last_fid, static_cast<uint64_t>(give_up - cur), &need_view, &rep, &now, &offset))
          return false;
        cur = now;
        if (!(rep.flags & SVR_FRAME_FROM_PACER) && (rep.flags & SVR_FRAME_PACER_LIVE) && rep.connected &&
            cur - prev_cur < kPacerPollNs) {
          sleep_until(std::min(give_up, cur + kPacerPollNs));
          cur = now_ns();
        }
      }
    } else {
      while ((rep.flags & SVR_FRAME_PACER_LIVE) && !(rep.flags & SVR_FRAME_FROM_PACER) && cur < give_up) {
        sleep_until(std::max(rep.wake_up + offset, cur + kPacerPollNs));  // when it is due, then polls
        if (!fetch_rep(t, last_fid, &need_view, &rep, &now, &offset)) return false;
        cur = now;
      }
    }
  }
  std::lock_guard<std::mutex> g(m_);
  if (transport_ != t) return false;
  clock_offset_ = offset;
  last_fetch_ns_ = now;
  update_latest_locked(rep);
  refresh_trackers_locked(now, &rep);
  if (frame_.frame_id) last_vsync_ = host_to_guest(frame_.predicted_display);
  frame_ = rep;
  const svr_pose &head = rep.pose[SVR_DEV_HEAD];
  if (head.flags != logged_head_flags_) {
    // the render pose the game gets: invalid poses leave the scene head-locked in the headset
    logged_head_flags_ = head.flags;
    SVR_INFO("frame %llu head pose %s%s: orientation %.3f %.3f %.3f %.3f position %.3f %.3f %.3f",
             (unsigned long long)rep.frame_id, (head.flags & SVR_POSE_VALID) ? "valid" : "INVALID",
             (head.flags & SVR_POSE_TRACKED) ? ", tracked" : "", head.orientation[0], head.orientation[1],
             head.orientation[2], head.orientation[3], head.position[0], head.position[1], head.position[2]);
  }
  SVR_TRACE("frame %llu display in %.2f ms", (unsigned long long)rep.frame_id,
            (host_to_guest(rep.predicted_display) - now_ns()) / 1e6);
  fill_frame_poses_locked(render, nrender, game, ngame);
  if (render && nrender && log_enabled(1)) note_render_head_locked(render[kHmd], now);
  if (frame_start) *frame_start = now;
  return true;
}

void Runtime::note_render_head(const vr::TrackedDevicePose_t &p) {
  if (!log_enabled(1)) return;
  int64_t now = now_ns();
  std::lock_guard<std::mutex> g(m_);
  note_render_head_locked(p, now);
}

void Runtime::note_render_head_locked(const vr::TrackedDevicePose_t &p, int64_t now) {
  if (!p.bPoseIsValid) stats_head_invalid_++;
  else
    for (int i = 0; i < 3; i++) {
      // head yaw/pitch proxies (forward vector) and height: their range over the window shows whether it moves
      float v = i == 0 ? -p.mDeviceToAbsoluteTracking.m[0][2] : i == 1 ? -p.mDeviceToAbsoluteTracking.m[1][2]
                                                                         : p.mDeviceToAbsoluteTracking.m[1][3];
      if (v < stats_head_min_[i]) stats_head_min_[i] = v;
      if (v > stats_head_max_[i]) stats_head_max_[i] = v;
    }
  if (!stats_logged_) stats_logged_ = now;
  if (now - stats_logged_ < 5000000000LL) return;
  stats_logged_ = now;
  PoseStats &s = pose_stats_;
  SVR_INFO("poses 5s: WaitGetPoses %u (failed %u), GetLastPoses %u, GetLastPoseForTrackedDeviceIndex %u, "
           "GetDeviceToAbsoluteTrackingPose %u (seated %u), pose actions %u (inactive %u), IsTrackedDeviceConnected %u "
           "(HMD false %u); tracker class queries %u, property queries %u; render head invalid %u, forward x %.2f..%.2f "
           "y %.2f..%.2f, height %.2f..%.2f m",
           s.wait.exchange(0), s.wait_fail.exchange(0), s.last_poses.exchange(0), s.last_pose_index.exchange(0),
           s.abs_pose.exchange(0), s.abs_seated.exchange(0), s.pose_action.exchange(0), s.pose_action_inactive.exchange(0),
           s.connected_query.exchange(0), s.connected_false_hmd.exchange(0), s.tracker_class.exchange(0),
           s.tracker_props.exchange(0), stats_head_invalid_, stats_head_min_[0],
           stats_head_max_[0], stats_head_min_[1], stats_head_max_[1], stats_head_min_[2], stats_head_max_[2]);
  stats_head_invalid_ = 0;
  for (int i = 0; i < 3; i++) stats_head_min_[i] = 1e9f, stats_head_max_[i] = -1e9f;
}

svr_pose Runtime::frame_pose(int dev) const {
  std::lock_guard<std::mutex> g(m_);
  return frame_.pose[dev];
}

int64_t Runtime::frame_display_guest() const {
  std::lock_guard<std::mutex> g(m_);
  return host_to_guest(frame_.predicted_display);
}

uint64_t Runtime::frame_id() const {
  std::lock_guard<std::mutex> g(m_);
  return frame_.frame_id;
}

void Runtime::vsync_info(int64_t *last_vsync, uint64_t *frame_id) const {
  std::lock_guard<std::mutex> g(m_);
  if (last_vsync) *last_vsync = last_vsync_;
  if (frame_id) *frame_id = frame_.frame_id;
}

svr_pose Runtime::pose_at(int dev, int64_t guest_t) const {
  std::lock_guard<std::mutex> g(m_);
  float dt = (float)(guest_t - host_to_guest(latest_.pose_time)) * 1e-9f;
  return extrapolate(latest_.pose[dev], dt);
}

bool Runtime::device_connected(vr::TrackedDeviceIndex_t i) const {
  std::lock_guard<std::mutex> g(m_);
  return i < kMaxDevices && connected_[i];
}

bool Runtime::tracker(vr::TrackedDeviceIndex_t i, svr_trk_device *out) const {
  if (i < kTrackerBase || i >= kMaxDevices) return false;
  std::lock_guard<std::mutex> g(m_);
  const TrackerView::Dev &v = trk_view_.dev[i - kTrackerBase];
  if (!v.present) return false;
  if (out) *out = v.d;
  return true;
}

bool Runtime::tracker_present(vr::TrackedDeviceIndex_t i) const {
  if (i < kTrackerBase || i >= kMaxDevices) return false;
  std::lock_guard<std::mutex> g(m_);
  return trk_view_.dev[i - kTrackerBase].present;
}

vr::ETrackedDeviceClass Runtime::tracker_class(vr::TrackedDeviceIndex_t i) const {
  if (i < kTrackerBase || i >= kMaxDevices) return vr::TrackedDeviceClass_Invalid;
  std::lock_guard<std::mutex> g(m_);
  const TrackerView::Dev &v = trk_view_.dev[i - kTrackerBase];
  return v.present ? (vr::ETrackedDeviceClass)v.d.device_class : vr::TrackedDeviceClass_Invalid;
}

vr::TrackedDevicePose_t Runtime::device_pose_at_locked(vr::TrackedDeviceIndex_t i, int64_t guest_t) const {
  if (i >= kTrackerBase && i < kMaxDevices) {
    const TrackerView::Dev &v = trk_view_.dev[i - kTrackerBase];
    if (!v.present) return to_openvr(svr_pose{}, false);
    return to_openvr(extrapolate(v.d.pose, clamp_tracker_dt(guest_t - v.seen)), connected_[i]);
  }
  int d = device_to_svr(i);
  if (d < 0) return to_openvr(svr_pose{}, false);
  float dt = (float)(guest_t - host_to_guest(latest_.pose_time)) * 1e-9f;
  return to_openvr(extrapolate(latest_.pose[d], dt), connected_[i]);
}

vr::TrackedDevicePose_t Runtime::device_pose_at(vr::TrackedDeviceIndex_t i, int64_t guest_t) const {
  if (i >= kMaxDevices) return to_openvr(svr_pose{}, false);
  std::lock_guard<std::mutex> g(m_);
  return device_pose_at_locked(i, guest_t);
}

vr::TrackedDevicePose_t Runtime::device_pose(vr::TrackedDeviceIndex_t i, float seconds_from_now) const {
  if (i >= kMaxDevices) return to_openvr(svr_pose{}, false);
  return device_pose_at(i, now_ns() + (int64_t)(seconds_from_now * 1e9f));
}

vr::TrackedDevicePose_t Runtime::device_frame_pose(vr::TrackedDeviceIndex_t i) const {
  if (i >= kMaxDevices) return to_openvr(svr_pose{}, false);
  std::lock_guard<std::mutex> g(m_);
  if (i >= kTrackerBase) {
    const TrackerView::Dev &v = trk_view_.dev[i - kTrackerBase];
    if (!v.present) return to_openvr(svr_pose{}, false);
    int64_t disp = host_to_guest(frame_.predicted_display);
    return to_openvr(extrapolate(v.d.pose, clamp_tracker_dt(disp - v.seen)), connected_[i]);
  }
  int d = device_to_svr(i);
  return d < 0 ? to_openvr(svr_pose{}, false) : to_openvr(frame_.pose[d], connected_[i]);
}

void Runtime::fill_poses_at_locked(int64_t guest_t, vr::TrackedDevicePose_t *out, uint32_t n,
                                    const vr::TrackedDevicePose_t &idle) const {
  uint32_t limit = n < kMaxDevices ? n : kMaxDevices;
  float dt_latest = (float)(guest_t - host_to_guest(latest_.pose_time)) * 1e-9f;
  for (uint32_t i = 0; i < limit; i++) {
    if (i < kDeviceCount) {
      out[i] = to_openvr(extrapolate(latest_.pose[device_to_svr(i)], dt_latest), connected_[i]);
    } else {
      const TrackerView::Dev &v = trk_view_.dev[i - kTrackerBase];
      out[i] = v.present ? to_openvr(extrapolate(v.d.pose, clamp_tracker_dt(guest_t - v.seen)), connected_[i]) : idle;
    }
  }
  for (uint32_t i = limit; i < n; i++) out[i] = idle;
}

void Runtime::fill_frame_poses_locked(vr::TrackedDevicePose_t *render, uint32_t nrender,
                                      vr::TrackedDevicePose_t *game, uint32_t ngame) const {
  const vr::TrackedDevicePose_t idle = to_openvr(svr_pose{}, false);
  int64_t disp = host_to_guest(frame_.predicted_display);
  if (render && nrender) {
    uint32_t limit = nrender < kMaxDevices ? nrender : kMaxDevices;
    for (uint32_t i = 0; i < limit; i++) {
      if (i < kDeviceCount) {
        render[i] = to_openvr(frame_.pose[device_to_svr(i)], connected_[i]);
      } else {
        const TrackerView::Dev &v = trk_view_.dev[i - kTrackerBase];
        render[i] = v.present ? to_openvr(extrapolate(v.d.pose, clamp_tracker_dt(disp - v.seen)), connected_[i]) : idle;
      }
    }
    for (uint32_t i = limit; i < nrender; i++) render[i] = idle;
  }
  if (game && ngame) {
    float hz = latest_.refresh_hz > 0 ? latest_.refresh_hz : hello_.refresh_hz > 0 ? hello_.refresh_hz : 90.0f;
    int64_t t = disp + (int64_t)(1e9f / hz);
    fill_poses_at_locked(t, game, ngame, idle);
  }
}

void Runtime::last_poses(vr::TrackedDevicePose_t *render, uint32_t nrender, vr::TrackedDevicePose_t *game,
                         uint32_t ngame) const {
  std::lock_guard<std::mutex> g(m_);
  fill_frame_poses_locked(render, nrender, game, ngame);
}

void Runtime::poses_at(float seconds_from_now, vr::TrackedDevicePose_t *out, uint32_t count) const {
  if (!out || !count) return;
  int64_t guest_t = now_ns() + (int64_t)(seconds_from_now * 1e9f);
  const vr::TrackedDevicePose_t idle = to_openvr(svr_pose{}, false);
  std::lock_guard<std::mutex> g(m_);
  fill_poses_at_locked(guest_t, out, count, idle);
}

void Runtime::pose_action_query(int svr_dev, int hand, bool next_frame, float seconds_from_now, bool *connected,
                                vr::TrackedDevicePose_t *pose) const {
  int64_t guest_t = next_frame ? 0 : now_ns() + (int64_t)(seconds_from_now * 1e9f);
  std::lock_guard<std::mutex> g(m_);
  bool conn = connected_[hand ? kRight : kLeft];
  *connected = conn;
  if (!conn) {
    *pose = to_openvr(svr_pose{}, false);
    return;
  }
  if (next_frame) guest_t = host_to_guest(frame_.predicted_display);
  float dt = (float)(guest_t - host_to_guest(latest_.pose_time)) * 1e-9f;
  *pose = to_openvr(extrapolate(latest_.pose[svr_dev], dt), true);
}

uint32_t Runtime::sorted_devices_of_class(vr::ETrackedDeviceClass cls, vr::TrackedDeviceIndex_t *out, uint32_t size) {
  std::lock_guard<std::mutex> g(m_);
  uint32_t n = 0;
  for (vr::TrackedDeviceIndex_t i = 0; i < kMaxDevices; i++) {
    vr::ETrackedDeviceClass c;
    if (i < kDeviceCount) {
      c = i == kHmd ? vr::TrackedDeviceClass_HMD : vr::TrackedDeviceClass_Controller;
    } else {
      const TrackerView::Dev &v = trk_view_.dev[i - kTrackerBase];
      if (!v.present) continue;
      pose_stats_.tracker_class++;
      c = (vr::ETrackedDeviceClass)v.d.device_class;
    }
    if (c != cls) continue;
    pose_stats_.connected_query++;
    bool conn = connected_[i];
    if (i == kHmd && !conn) pose_stats_.connected_false_hmd++;
    if (!conn) continue;
    if (out && n < size) out[n] = i;
    n++;
  }
  return n;
}

int64_t Runtime::last_vsync_guest() const {
  std::lock_guard<std::mutex> g(m_);
  return last_vsync_;
}

float Runtime::input(int hand, int id) const {
  std::lock_guard<std::mutex> g(m_);
  return latest_.input[hand][id];
}

void Runtime::input_snapshot(float out[2][SVR_IN_COUNT], bool *hmd_connected) const {
  std::lock_guard<std::mutex> g(m_);
  memcpy(out, latest_.input, sizeof(latest_.input));
  if (hmd_connected) *hmd_connected = connected_[kHmd];
}

void Runtime::hand_inputs(int hand, float out[SVR_IN_COUNT]) const {
  std::lock_guard<std::mutex> g(m_);
  memcpy(out, latest_.input[hand ? 1 : 0], sizeof(float) * SVR_IN_COUNT);
}

uint32_t Runtime::profile() const {
  std::lock_guard<std::mutex> g(m_);
  return latest_.profile ? latest_.profile : hello_.profile;
}

// 8-bit UNORM formats hold gamma-encoded data unless the app says the colour space is linear
static bool is_unorm8(uint32_t dxgi) {
  return dxgi == 28 /* R8G8B8A8_UNORM */ || dxgi == 87 /* B8G8R8A8_UNORM */ || dxgi == 88 /* B8G8R8X8_UNORM */;
}

vr::EVRCompositorError Runtime::submit(vr::EVREye eye, const vr::Texture_t *tex, const vr::VRTextureBounds_t *bounds,
                                       vr::EVRSubmitFlags flags, uint32_t array_index) {
  if (eye != vr::Eye_Left && eye != vr::Eye_Right) return vr::VRCompositorError_IndexOutOfRange;
  if (!tex || !tex->handle) return vr::VRCompositorError_InvalidTexture;
  if (tex->eType != vr::TextureType_Metal) {
    SVR_ERR("unsupported texture type %d (only DXMT textures via TextureType_Metal)", (int)tex->eType);
    return vr::VRCompositorError_TextureUsesUnsupportedFormat;
  }
  auto *mt = (const svr_metal_texture *)tex->handle;
  static_assert(offsetof(svr_metal_texture, signal_event) == SVR_METAL_TEXTURE_V1_SIZE,
                "svr_metal_texture v1 prefix size mismatch");
  if (mt->magic != SVR_METAL_TEXTURE_MAGIC || mt->size < SVR_METAL_TEXTURE_V1_SIZE || !mt->handle || !mt->width ||
      !mt->height) {
    SVR_ERR("TextureType_Metal handle is not a steamac DXMT texture description");
    return vr::VRCompositorError_InvalidTexture;
  }
  if (mt->sample_count > 1) return vr::VRCompositorError_TextureUsesUnsupportedFormat;  // must be resolved
  float u0 = 0, v0 = 0, u1 = 1, v1 = 1;
  if (bounds) u0 = bounds->uMin, v0 = bounds->vMin, u1 = bounds->uMax, v1 = bounds->vMax;
  bool flip = v0 > v1;
  if (flip) std::swap(v0, v1);
  if (!(u0 <= u1) || !(v0 <= v1)) return vr::VRCompositorError_InvalidBounds;
  u0 = std::clamp(u0, 0.0f, 1.0f);
  u1 = std::clamp(u1, 0.0f, 1.0f);
  v0 = std::clamp(v0, 0.0f, 1.0f);
  v1 = std::clamp(v1, 0.0f, 1.0f);
  if (!(u0 < u1 && v0 < v1)) return vr::VRCompositorError_InvalidBounds;
  uint32_t x0 = (uint32_t)lroundf(u0 * mt->width), x1 = (uint32_t)lroundf(u1 * mt->width);
  uint32_t y0 = (uint32_t)lroundf(v0 * mt->height), y1 = (uint32_t)lroundf(v1 * mt->height);
  if (x1 <= x0 || y1 <= y0 || x1 > mt->width || y1 > mt->height) return vr::VRCompositorError_InvalidBounds;
  svr_wmtvr_submit to_flush{}, to_send{};
  std::shared_ptr<Transport> flush_t, send_t;
  PendingAction do_flush = PendingAction::None, do_send = PendingAction::None;
  std::unique_lock<std::mutex> sg(submit_m_);
  {
    std::lock_guard<std::mutex> g(m_);
    if (!transport_) return vr::VRCompositorError_DoNotHaveFocus;
    if (pending_valid_ && (pending_.frame_id != frame_.frame_id || pending_eye_[eye]))
      do_flush = take_pending_locked(&to_flush, &flush_t);
    if (!pending_valid_) {
      memset(&pending_, 0, sizeof(pending_));
      pending_eye_[0] = pending_eye_[1] = false;
      pending_.frame_id = frame_.frame_id;
      pending_.display_time = (uint64_t)frame_.predicted_display;
      // per-eye render poses: the frame's head pose moved by half the IPD along the head's x axis. FOV and IPD are
      // the ones the game rendered with (GetProjectionRaw, GetEyeToHeadTransform: the hello's view), not the frame's:
      // a game that started on the standby view keeps that projection when the headset connects with its own, and
      // the headset reprojects the image with the FOV sent here (a mismatch stretches the picture).
      const svr_pose &head = frame_.pose[SVR_DEV_HEAD];
      float ipd = hello_.ipd_m > 0 ? hello_.ipd_m : 0.063f;
      Quat q{head.orientation[0], head.orientation[1], head.orientation[2], head.orientation[3]};
      float half_off[3] = {0.5f * ipd, 0, 0}, w[3];
      qrot(q, half_off, w);
      for (int e = 0; e < 2; e++) {
        float sign = e ? 1.0f : -1.0f;
        memcpy(pending_.pose[e], head.orientation, 4 * sizeof(float));
        for (int i = 0; i < 3; i++) pending_.pose[e][4 + i] = head.position[i] + sign * w[i];
        memcpy(pending_.fov[e], hello_.fov[e], sizeof(pending_.fov[e]));
      }
      pending_valid_ = true;
    }
    svr_wmtvr_eye &e = pending_.eye[eye];
    e.texture = mt->handle;
    e.x = x0, e.y = y0;
    e.w = x1 - x0, e.h = y1 - y0;
    if (e.x == 0 && e.y == 0 && e.w == mt->width && e.h == mt->height) e.w = e.h = 0;  // whole texture
    e.flags = (flip ? SVR_EYE_FLIP_Y : 0) |
              (is_unorm8(mt->dxgi_format) && tex->eColorSpace != vr::ColorSpace_Linear ? SVR_EYE_SRGB : 0);
    // Single-pass stereo uses an array texture with one eye per slice. Proton stores an explicit slice in the
    // description for SubmitWithArrayIndex; otherwise array textures default to one slice per eye.
    e.slice = array_index != ~0u ? array_index : mt->array_size > 1 ? mt->array_index : 0;
    SubmitGeometry geo{mt->width, mt->height, mt->dxgi_format, mt->array_size, e.slice, e.x, e.y, e.w, e.h, e.flags};
    if (memcmp(&geo, &logged_geometry_[eye], sizeof geo)) {
      // what the game submits, once per change: whole texture, a bounds rect (double-wide) or an array slice
      logged_geometry_[eye] = geo;
      SVR_INFO("submit %s eye: texture %ux%u dxgi %u array %u slice %u, bounds u %.3f..%.3f v %.3f..%.3f -> rect %u,%u %ux%u%s, "
               "flags %#x%s%s",
               eye == vr::Eye_Left ? "left" : "right", mt->width, mt->height, mt->dxgi_format, mt->array_size, e.slice,
               bounds ? bounds->uMin : 0.f, bounds ? bounds->uMax : 1.f, bounds ? bounds->vMin : 0.f,
               bounds ? bounds->vMax : 1.f, e.x, e.y, e.w ? e.w : mt->width, e.w ? e.h : mt->height,
               e.w ? "" : " (whole)", (unsigned)flags, flip ? ", bottom-up" : "", (e.flags & SVR_EYE_SRGB) ? ", sRGB" : "");
    }
    if (mt->event_handle && mt->event_value >= pending_.wait_value) {
      pending_.wait_event = mt->event_handle;
      pending_.wait_value = mt->event_value;
    }
    bool has_sig = mt->size >= offsetof(svr_metal_texture, signal_value) + sizeof(mt->signal_value);
    pending_.signal_event[eye] = has_sig ? mt->signal_event : 0;
    pending_.signal_value[eye] = has_sig ? mt->signal_value : 0;
    pending_eye_[eye] = true;
    if (pending_eye_[0] && pending_eye_[1]) do_send = take_pending_locked(&to_send, &send_t);
  }
  flush_pending_locked(do_flush, to_flush, flush_t);
  return flush_pending_locked(do_send, to_send, send_t);
}

Runtime::PendingAction Runtime::take_pending_locked(svr_wmtvr_submit *out, std::shared_ptr<Transport> *t) {
  if (!pending_valid_) return PendingAction::None;
  pending_valid_ = false;
  if (!pending_eye_[0] || !pending_eye_[1]) {
    SVR_TRACE("frame %llu dropped: only one eye submitted", (unsigned long long)pending_.frame_id);
    bool has_signal = (pending_.signal_event[0] && pending_.signal_value[0]) ||
                      (pending_.signal_event[1] && pending_.signal_value[1]);
    if (!has_signal) return PendingAction::None;
    *out = {};
    out->frame_id = pending_.frame_id;
    out->signal_event[0] = pending_.signal_event[0];
    out->signal_event[1] = pending_.signal_event[1];
    out->signal_value[0] = pending_.signal_value[0];
    out->signal_value[1] = pending_.signal_value[1];
    out->flags = SVR_SUBMIT_SIGNAL_ONLY;
    *t = transport_;
    return PendingAction::SignalOnly;
  }
  *out = pending_;
  *t = transport_;
  return PendingAction::Submit;
}

vr::EVRCompositorError Runtime::flush_pending_locked(PendingAction act, const svr_wmtvr_submit &info,
                                                     const std::shared_ptr<Transport> &t) {
  if (act == PendingAction::Submit) {
    int r = t ? t->submit(info) : -ENOTCONN;
    if (!r) {
      frames_presented_.fetch_add(1, std::memory_order_relaxed);
      return vr::VRCompositorError_None;
    }
    SVR_ERR("submit of frame %llu failed (%d)", (unsigned long long)info.frame_id, r);
    if (t && ((info.signal_event[0] && info.signal_value[0]) || (info.signal_event[1] && info.signal_value[1]))) {
      svr_wmtvr_submit sig{};
      sig.frame_id = info.frame_id;
      sig.signal_event[0] = info.signal_event[0];
      sig.signal_event[1] = info.signal_event[1];
      sig.signal_value[0] = info.signal_value[0];
      sig.signal_value[1] = info.signal_value[1];
      sig.flags = SVR_SUBMIT_SIGNAL_ONLY;
      (void)t->signal_only(sig);
    }
    return r == -ENOTCONN ? vr::VRCompositorError_DoNotHaveFocus : vr::VRCompositorError_RequestFailed;
  }
  if (act == PendingAction::SignalOnly) {
    int r = t ? t->signal_only(info) : -ENOTCONN;
    if (r) SVR_ERR("signal_only of frame %llu failed (%d)", (unsigned long long)info.frame_id, r);
  }
  return vr::VRCompositorError_None;
}

void Runtime::post_present_handoff() {
  svr_wmtvr_submit info{};
  std::shared_ptr<Transport> t;
  PendingAction act = PendingAction::None;
  std::lock_guard<std::mutex> sg(submit_m_);
  {
    std::lock_guard<std::mutex> g(m_);
    act = take_pending_locked(&info, &t);
  }
  flush_pending_locked(act, info, t);
}

void Runtime::clear_frame() {
  svr_wmtvr_submit info{};
  std::shared_ptr<Transport> t;
  PendingAction act = PendingAction::None;
  std::lock_guard<std::mutex> sg(submit_m_);
  {
    std::lock_guard<std::mutex> g(m_);
    act = take_pending_locked(&info, &t);
  }
  flush_pending_locked(act, info, t);
}

void Runtime::haptic(int hand, float duration_s, float frequency, float amplitude) {
  svr_haptic_req req{};
  req.h = {SVR_HAPTIC, sizeof(req)};
  req.hand = (uint32_t)hand;
  req.duration_s = duration_s, req.frequency = frequency, req.amplitude = amplitude;
  svr_ack ack{};
  std::shared_ptr<Transport> t;
  {
    std::lock_guard<std::mutex> g(m_);
    t = transport_;
  }
  if (t) t->call(&req.h, &ack.h, sizeof(ack));
}

void Runtime::push_event(vr::EVREventType type, vr::TrackedDeviceIndex_t dev) {
  std::lock_guard<std::mutex> g(m_);
  vr::VREvent_t ev{};
  ev.eventType = type;
  ev.trackedDeviceIndex = dev;
  events_.push_back(ev);
}

bool Runtime::pop_event(vr::VREvent_t *ev, uint32_t size) {
  std::lock_guard<std::mutex> g(m_);
  if (events_.empty()) return false;
  vr::VREvent_t e = events_.front();
  events_.pop_front();
  if (ev) {
    e.eventAgeSeconds = 0;
    memcpy(ev, &e, size < sizeof(e) ? size : sizeof(e));
  }
  return true;
}
}  // namespace svr
