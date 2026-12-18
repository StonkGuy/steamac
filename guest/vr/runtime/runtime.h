// SPDX-License-Identifier: Apache-2.0
// Process-wide runtime state behind the OpenVR interfaces: host link, frame clock, poses, events, submits.
#pragma once
#include <atomic>
#include <cstdint>
#include <deque>
#include <memory>
#include <mutex>
#include <string>

#include "log.h"
#include "openvr.h"
#include "steamac_vr_guest.h"
#include "trackers.h"
#include "transport.h"

namespace svr {
// OpenVR tracked device indices this runtime exposes
// (kDeviceCount built-in devices from the host link, then one index per tracked-device table slot)
enum : vr::TrackedDeviceIndex_t {
  kHmd = 0,
  kLeft = 1,
  kRight = 2,
  kDeviceCount = 3,
  kTrackerBase = kDeviceCount,
  kMaxDevices = kTrackerBase + SVR_TRK_MAX
};

int64_t now_ns();  // guest CLOCK_MONOTONIC

class Runtime {
 public:
  static Runtime &get();

  vr::EVRInitError init(vr::EVRApplicationType type, const char *startup = nullptr);
  void shutdown();
  bool ready() const;
  bool probe_only() const { return probe_only_.load(std::memory_order_acquire); }

  // headset description (from SVR_HELLO, refreshed by SVR_FRAME)
  svr_hello_rep hello() const;
  float refresh_hz() const;
  float ipd_m() const;
  void hmd_info(char *name, size_t cap, uint32_t *profile) const;

  // --- frame clock ---
  // WaitGetPoses: flush a pending submit, then block until the host's wake_up of the next frame and
  // fetch its predicted poses. Optionally populates render/game poses under the same lock. Returns false if the host is gone.
  bool wait_frame(vr::TrackedDevicePose_t *render = nullptr, uint32_t nrender = 0,
                  vr::TrackedDevicePose_t *game = nullptr, uint32_t ngame = 0, int64_t *frame_start = nullptr);
  // latest snapshot without waiting (GetDeviceToAbsoluteTrackingPose, input polls)
  bool poll();
  // poll only if no snapshot was fetched within max_age_ns (avoids redundant IPC right after WaitGetPoses)
  bool poll_recent(int64_t max_age_ns);
  // poses for the current frame (from the last wait_frame), and the frame's guest display time
  svr_pose frame_pose(int dev) const;
  int64_t frame_display_guest() const;
  uint64_t frame_id() const;
  void vsync_info(int64_t *last_vsync, uint64_t *frame_id) const;
  // pose of a device at guest time t (extrapolated from the latest snapshot)
  svr_pose pose_at(int dev, int64_t guest_t) const;
  // OpenVR device pose (device index) predicted `seconds_from_now`, or for the current frame
  vr::TrackedDevicePose_t device_pose(vr::TrackedDeviceIndex_t i, float seconds_from_now) const;
  vr::TrackedDevicePose_t device_frame_pose(vr::TrackedDeviceIndex_t i) const;
  bool device_connected(vr::TrackedDeviceIndex_t i) const;
  // OpenVR pose of any device at guest time t
  vr::TrackedDevicePose_t device_pose_at(vr::TrackedDeviceIndex_t i, int64_t guest_t) const;
  // batched pose queries (single lock acquisition)
  void last_poses(vr::TrackedDevicePose_t *render, uint32_t nrender, vr::TrackedDevicePose_t *game,
                  uint32_t ngame) const;
  void poses_at(float seconds_from_now, vr::TrackedDevicePose_t *out, uint32_t count) const;
  void pose_action_query(int svr_dev, int hand, bool next_frame, float seconds_from_now, bool *connected,
                         vr::TrackedDevicePose_t *pose) const;
  uint32_t sorted_devices_of_class(vr::ETrackedDeviceClass cls, vr::TrackedDeviceIndex_t *out, uint32_t size);
  // a tracked-device table device behind index i (kTrackerBase..), present (connected or not); false otherwise
  bool tracker(vr::TrackedDeviceIndex_t i, svr_trk_device *out) const;
  bool tracker_present(vr::TrackedDeviceIndex_t i) const;
  vr::ETrackedDeviceClass tracker_class(vr::TrackedDeviceIndex_t i) const;
  // no host link: poses come from the scene app's mirror in the tracked-device table (companion apps)
  bool secondary() const { return secondary_; }
  int64_t last_vsync_guest() const;
  uint32_t frames_presented() const { return frames_presented_.load(std::memory_order_relaxed); }

  // for unit tests: inject an in-memory transport directly
  vr::EVRInitError init_with_transport(std::unique_ptr<Transport> t,
                                       vr::EVRApplicationType type = vr::VRApplication_Scene);

  // Which pose APIs the app uses and what they answered, summarised in one info line every ~5 s (a live run shows
  // whether e.g. the head pose the app reads is valid and moving). Relaxed counters, skipped when info logging is off.
  struct StatCounter {
    std::atomic<uint32_t> v{0};
    void operator++(int) {
      if (log_enabled(1)) v.fetch_add(1, std::memory_order_relaxed);
    }
    uint32_t exchange(uint32_t nv) { return v.exchange(nv, std::memory_order_relaxed); }
  };
  struct PoseStats {
    StatCounter wait, wait_fail, last_poses, last_pose_index, abs_pose, abs_seated, pose_action, pose_action_inactive,
        connected_query, connected_false_hmd, tracker_class, tracker_props;
  };
  PoseStats &pose_stats() { return pose_stats_; }
  void note_render_head(const vr::TrackedDevicePose_t &p);

  // input snapshot (the frame's)
  float input(int hand, int id) const;
  void input_snapshot(float out[2][SVR_IN_COUNT], bool *hmd_connected) const;
  void hand_inputs(int hand, float out[SVR_IN_COUNT]) const;
  uint32_t profile() const;

  // --- submit ---
  // array_index: SubmitWithArrayIndex's explicit slice, or ~0u (Submit: use metadata slice for arrays).
  vr::EVRCompositorError submit(vr::EVREye eye, const vr::Texture_t *tex, const vr::VRTextureBounds_t *bounds,
                                vr::EVRSubmitFlags flags, uint32_t array_index = ~0u);
  void post_present_handoff();  // sends the pending frame now
  void clear_frame();

  // --- haptics ---
  void haptic(int hand, float duration_s, float frequency, float amplitude);

  // --- events ---
  void push_event(vr::EVREventType type, vr::TrackedDeviceIndex_t dev);
  bool pop_event(vr::VREvent_t *ev, uint32_t size);

  std::string app_key;

 private:
  Runtime() = default;
  vr::EVRInitError finish_init_locked(std::shared_ptr<Transport> t, vr::EVRApplicationType type);
  bool fetch_frame_common(const std::shared_ptr<Transport> &t, const svr_hdr *req, bool *need_view,
                          svr_frame_rep *rep, int64_t *now_out, int64_t *offset_out);
  bool fetch_rep(const std::shared_ptr<Transport> &t, uint64_t last_frame_id, bool *need_view, svr_frame_rep *rep,
                 int64_t *now_out, int64_t *offset_out);
  bool wait_frame_rep(const std::shared_ptr<Transport> &t, uint64_t last_frame_id, uint64_t timeout_ns,
                      bool *need_view, svr_frame_rep *rep, int64_t *now_out, int64_t *offset_out);
  bool fetch(svr_frame_rep *out);
  bool fetch_mirror(svr_frame_rep *out);
  bool init_secondary_locked();
  enum class PendingAction { None, Submit, SignalOnly };
  void update_latest_locked(const svr_frame_rep &rep);
  void refresh_trackers_locked(int64_t now, const svr_frame_rep *rep);
  PendingAction take_pending_locked(svr_wmtvr_submit *out, std::shared_ptr<Transport> *t);
  vr::EVRCompositorError flush_pending_locked(PendingAction act, const svr_wmtvr_submit &info,
                                              const std::shared_ptr<Transport> &t);
  void note_render_head_locked(const vr::TrackedDevicePose_t &p, int64_t now);
  vr::TrackedDevicePose_t device_pose_at_locked(vr::TrackedDeviceIndex_t i, int64_t guest_t) const;
  void fill_frame_poses_locked(vr::TrackedDevicePose_t *render, uint32_t nrender, vr::TrackedDevicePose_t *game,
                               uint32_t ngame) const;
  void fill_poses_at_locked(int64_t guest_t, vr::TrackedDevicePose_t *out, uint32_t n,
                            const vr::TrackedDevicePose_t &idle) const;
  int64_t host_to_guest(int64_t host_t) const { return host_t + clock_offset_; }

  mutable std::mutex m_;
  std::mutex submit_m_;
  std::shared_ptr<Transport> transport_;
  svr_hello_rep hello_{};
  bool hello_view_ = false;  // hello_ carries a connected headset's eye size / FOV / IPD
  svr_frame_rep latest_{};  // newest snapshot
  svr_frame_rep frame_{};   // snapshot of the frame being rendered
  int64_t clock_offset_ = 0;  // guest = host + offset
  int64_t last_vsync_ = 0;
  int64_t last_fetch_ns_ = 0;
  std::atomic<uint32_t> frames_presented_{0};
  PoseStats pose_stats_;
  int64_t stats_logged_ = 0;
  float stats_head_min_[3] = {1e9f, 1e9f, 1e9f}, stats_head_max_[3] = {-1e9f, -1e9f, -1e9f};
  uint32_t stats_head_invalid_ = 0;
  svr_wmtvr_submit pending_{};
  bool pending_eye_[2] = {};
  // diagnostics: the last logged submit geometry per eye and head pose flags (logged when they change)
  struct SubmitGeometry {
    uint32_t width, height, format, array_size, slice, x, y, w, h, flags;
  };
  SubmitGeometry logged_geometry_[2] = {};
  uint32_t logged_head_flags_ = ~0u;
  bool pending_valid_ = false;
  std::deque<vr::VREvent_t> events_;
  bool connected_[kMaxDevices] = {};
  // tracked-device table: opened (created by a scene app) lazily, retried at most once a second while absent
  TrackerTable trk_;
  TrackerView trk_view_;
  int64_t trk_retry_ = 0;
  std::atomic<bool> secondary_{false};
  std::atomic<bool> probe_only_{false};
  uint64_t secondary_frame_ = 0;
};
}  // namespace svr
