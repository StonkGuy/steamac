// SPDX-License-Identifier: Apache-2.0
// IVRSystem: headset geometry, tracked devices and their properties, events, legacy controller state.
#include <stdio.h>
#include <string.h>

#include <cmath>

#include "interfaces.h"
#include "runtime.h"
#include "stubs.gen.h"
#include "vrmath.h"

namespace svr {
namespace {
uint32_t copy_string(const char *s, char *buf, uint32_t size, vr::ETrackedPropertyError *err) {
  uint32_t need = (uint32_t)strlen(s) + 1;
  if (buf && size >= need) {
    memcpy(buf, s, need);
    if (err) *err = vr::TrackedProp_Success;
  } else if (err) {
    *err = vr::TrackedProp_BufferTooSmall;
  }
  return need;
}

template <typename T>
T prop_result(vr::ETrackedPropertyError *err, vr::ETrackedPropertyError e, T v) {
  if (err) *err = e;
  return v;
}

// String properties of a tracked-device table device: the source's own values, else what SteamVR reports for a
// Vive Tracker 3.0 in that role (titles such as VRChat key FBT on the class; role-aware ones on the controller type).
uint32_t tracker_string(const svr_trk_device &d, vr::ETrackedDeviceProperty p, char *buf, uint32_t size,
                        vr::ETrackedPropertyError *e) {
  auto pick = [](const char *own, const char *def) { return own[0] ? own : def; };
  switch (p) {
    case vr::Prop_SerialNumber_String: return copy_string(d.serial, buf, size, e);
    case vr::Prop_TrackingSystemName_String: return copy_string(pick(d.tracking_system, "steamac"), buf, size, e);
    case vr::Prop_ModelNumber_String: return copy_string(pick(d.model, "steamac tracker"), buf, size, e);
    case vr::Prop_ManufacturerName_String: return copy_string(pick(d.manufacturer, "steamac"), buf, size, e);
    case vr::Prop_RenderModelName_String: return copy_string(pick(d.render_model, "{htc}vr_tracker_vive_3_0"), buf, size, e);
    case vr::Prop_ControllerType_String: {
      if (d.controller_type[0]) return copy_string(d.controller_type, buf, size, e);
      const char *role = tracker_role_name(d.role);
      if (!role[0]) return copy_string("vive_tracker", buf, size, e);
      char tmp[64];
      snprintf(tmp, sizeof(tmp), "vive_tracker_%s", role);
      return copy_string(tmp, buf, size, e);
    }
    case vr::Prop_InputProfilePath_String:
      return copy_string(pick(d.input_profile, "{htc}/input/vive_tracker_profile.json"), buf, size, e);
    case vr::Prop_RegisteredDeviceType_String: {
      char tmp[96];
      snprintf(tmp, sizeof(tmp), "%s/%s", pick(d.tracking_system, "steamac"), d.serial);
      return copy_string(tmp, buf, size, e);
    }
    default: return prop_result(e, vr::TrackedProp_UnknownProperty, 0u);
  }
}

class System : public StubIVRSystem {
 public:
  void GetRecommendedRenderTargetSize(uint32_t *w, uint32_t *h) override {
    svr_hello_rep hi = Runtime::get().hello();
    if (w) *w = hi.eye_width ? hi.eye_width : 1832;
    if (h) *h = hi.eye_height ? hi.eye_height : 1920;
  }

  void GetProjectionRaw(EVREye eye, float *l, float *r, float *t, float *b) override {
    svr_hello_rep hi = Runtime::get().hello();
    raw_tangents(hi.fov[eye == Eye_Right ? 1 : 0], l, r, t, b);
  }

  HmdMatrix44_t GetProjectionMatrix(EVREye eye, float zn, float zf) override {
    float l, r, t, b;
    GetProjectionRaw(eye, &l, &r, &t, &b);
    return projection(l, r, t, b, zn, zf);
  }

  bool ComputeDistortion(EVREye, float u, float v, DistortionCoordinates_t *d) override {
    // the headset's own runtime undistorts the rectilinear stream: identity here
    if (d)
      for (int i = 0; i < 2; i++) {
        d->rfRed[i] = d->rfGreen[i] = d->rfBlue[i] = i ? v : u;
      }
    return true;
  }

  HmdMatrix34_t GetEyeToHeadTransform(EVREye eye) override {
    float ipd = Runtime::get().ipd_m();
    static const float q[4] = {0, 0, 0, 1};
    float p[3] = {(eye == Eye_Left ? -0.5f : 0.5f) * ipd, 0, 0};
    return to_matrix34(q, p);
  }

  bool GetTimeSinceLastVsync(float *seconds, uint64_t *frame) override {
    int64_t v = 0;
    uint64_t f = 0;
    Runtime::get().vsync_info(&v, &f);
    if (seconds) *seconds = v ? (float)((now_ns() - v) * 1e-9) : 0.0f;
    if (frame) *frame = f;
    return true;
  }

  int32_t GetD3D9AdapterIndex() override { return 0; }
  void GetDXGIOutputInfo(int32_t *adapter) override {
    if (adapter) *adapter = 0;  // Proton maps this to the adapter the game already uses
  }
  void GetOutputDevice(uint64_t *dev, ETextureType, VkInstance_T *) override {
    if (dev) *dev = 0;
  }
  bool IsDisplayOnDesktop() override { return false; }
  bool SetDisplayVisibility(bool) override { return false; }

  void GetDeviceToAbsoluteTrackingPose(ETrackingUniverseOrigin origin, float seconds, TrackedDevicePose_t *poses,
                                       uint32_t count) override {
    Runtime &rt = Runtime::get();
    rt.pose_stats().abs_pose++;
    if (origin == TrackingUniverseSeated) rt.pose_stats().abs_seated++;
    rt.poll_recent(1000000);
    rt.poses_at(seconds, poses, count);
  }

  HmdMatrix34_t GetSeatedZeroPoseToStandingAbsoluteTrackingPose() override { return identity34(); }
  HmdMatrix34_t GetRawZeroPoseToStandingAbsoluteTrackingPose() override { return identity34(); }

  uint32_t GetSortedTrackedDeviceIndicesOfClass(ETrackedDeviceClass cls, vr::TrackedDeviceIndex_t *out, uint32_t size,
                                                vr::TrackedDeviceIndex_t) override {
    return Runtime::get().sorted_devices_of_class(cls, out, size);
  }

  EDeviceActivityLevel GetTrackedDeviceActivityLevel(vr::TrackedDeviceIndex_t) override {
    return k_EDeviceActivityLevel_UserInteraction;
  }

  void ApplyTransform(TrackedDevicePose_t *out, const TrackedDevicePose_t *in, const HmdMatrix34_t *t) override {
    *out = *in;
    for (int r = 0; r < 3; r++)
      for (int c = 0; c < 4; c++) {
        float v = c == 3 ? t->m[r][3] : 0;
        for (int k = 0; k < 3; k++) v += t->m[r][k] * in->mDeviceToAbsoluteTracking.m[k][c];
        out->mDeviceToAbsoluteTracking.m[r][c] = v;
      }
  }

  vr::TrackedDeviceIndex_t GetTrackedDeviceIndexForControllerRole(vr::ETrackedControllerRole role) override {
    if (role == TrackedControllerRole_LeftHand) return kLeft;
    if (role == TrackedControllerRole_RightHand) return kRight;
    return k_unTrackedDeviceIndexInvalid;
  }
  vr::ETrackedControllerRole GetControllerRoleForTrackedDeviceIndex(vr::TrackedDeviceIndex_t i) override {
    return i == kLeft ? TrackedControllerRole_LeftHand : i == kRight ? TrackedControllerRole_RightHand
                                                                     : TrackedControllerRole_Invalid;
  }
  ETrackedDeviceClass GetTrackedDeviceClass(vr::TrackedDeviceIndex_t i) override {
    if (i >= kTrackerBase) {
      // a table device keeps its class while present (SteamVR keeps an index's class for the session)
      ETrackedDeviceClass c = Runtime::get().tracker_class(i);
      if (c == TrackedDeviceClass_Invalid) return TrackedDeviceClass_Invalid;
      Runtime::get().pose_stats().tracker_class++;  // shows in the 5 s pose line whether the title looks at trackers
      return c;
    }
    return i == kHmd ? TrackedDeviceClass_HMD : (i == kLeft || i == kRight) ? TrackedDeviceClass_Controller
                                                                            : TrackedDeviceClass_Invalid;
  }
  bool IsTrackedDeviceConnected(vr::TrackedDeviceIndex_t i) override {
    Runtime &rt = Runtime::get();
    bool c = rt.device_connected(i);
    rt.pose_stats().connected_query++;
    if (i == kHmd && !c) rt.pose_stats().connected_false_hmd++;
    return c;
  }

  bool GetBoolTrackedDeviceProperty(vr::TrackedDeviceIndex_t i, ETrackedDeviceProperty p,
                                    ETrackedPropertyError *e) override {
    if (i >= kTrackerBase && Runtime::get().tracker_present(i)) {
      switch (p) {
        case Prop_DeviceProvidesBatteryStatus_Bool: return prop_result(e, TrackedProp_Success, false);
        case Prop_DeviceIsWireless_Bool: return prop_result(e, TrackedProp_Success, true);
        case Prop_DeviceIsCharging_Bool: return prop_result(e, TrackedProp_Success, false);
        case Prop_HasDisplayComponent_Bool: return prop_result(e, TrackedProp_Success, false);
        case Prop_HasControllerComponent_Bool: return prop_result(e, TrackedProp_Success, false);
        case Prop_HasCameraComponent_Bool: return prop_result(e, TrackedProp_Success, false);
        case Prop_Identifiable_Bool: return prop_result(e, TrackedProp_Success, false);
        default: return prop_result(e, TrackedProp_UnknownProperty, false);
      }
    }
    if (i >= kDeviceCount) return prop_result(e, TrackedProp_InvalidDevice, false);
    switch (p) {
      case Prop_DeviceProvidesBatteryStatus_Bool: return prop_result(e, TrackedProp_Success, false);
      case Prop_DeviceIsWireless_Bool: return prop_result(e, TrackedProp_Success, true);
      case Prop_DeviceIsCharging_Bool: return prop_result(e, TrackedProp_Success, false);
      case Prop_HasDisplayComponent_Bool: return prop_result(e, TrackedProp_Success, i == kHmd);
      case Prop_HasControllerComponent_Bool: return prop_result(e, TrackedProp_Success, i != kHmd);
      case Prop_ContainsProximitySensor_Bool: return prop_result(e, TrackedProp_Success, i == kHmd);
      default: return prop_result(e, TrackedProp_UnknownProperty, false);
    }
  }

  float GetFloatTrackedDeviceProperty(vr::TrackedDeviceIndex_t i, ETrackedDeviceProperty p,
                                      ETrackedPropertyError *e) override {
    if (i >= kTrackerBase && Runtime::get().tracker_present(i))
      return p == Prop_DeviceBatteryPercentage_Float ? prop_result(e, TrackedProp_Success, 1.0f)
                                                     : prop_result(e, TrackedProp_UnknownProperty, 0.0f);
    if (i >= kDeviceCount) return prop_result(e, TrackedProp_InvalidDevice, 0.0f);
    switch (p) {
      case Prop_DisplayFrequency_Float:
        if (i == kHmd) return prop_result(e, TrackedProp_Success, Runtime::get().refresh_hz());
        break;
      case Prop_UserIpdMeters_Float:
        if (i == kHmd) return prop_result(e, TrackedProp_Success, Runtime::get().ipd_m());
        break;
      case Prop_SecondsFromVsyncToPhotons_Float:
        if (i == kHmd) return prop_result(e, TrackedProp_Success, 0.0f);
        break;
      case Prop_DeviceBatteryPercentage_Float: return prop_result(e, TrackedProp_Success, 1.0f);
      default: break;
    }
    return prop_result(e, TrackedProp_UnknownProperty, 0.0f);
  }

  int32_t GetInt32TrackedDeviceProperty(vr::TrackedDeviceIndex_t i, ETrackedDeviceProperty p,
                                        ETrackedPropertyError *e) override {
    if (i >= kTrackerBase) {
      if (p == Prop_DeviceClass_Int32) {
        ETrackedDeviceClass c = GetTrackedDeviceClass(i);
        if (c == TrackedDeviceClass_Invalid) return prop_result(e, TrackedProp_InvalidDevice, 0);
        return prop_result(e, TrackedProp_Success, (int32_t)c);
      }
      if (!Runtime::get().tracker_present(i)) return prop_result(e, TrackedProp_InvalidDevice, 0);
      // trackers stay out of the left/right hand assignment, as SteamVR's Vive Trackers do
      if (p == Prop_ControllerRoleHint_Int32)
        return prop_result(e, TrackedProp_Success, (int32_t)TrackedControllerRole_OptOut);
      return prop_result(e, TrackedProp_UnknownProperty, 0);
    }
    if (i >= kDeviceCount) return prop_result(e, TrackedProp_InvalidDevice, 0);
    switch (p) {
      case Prop_DeviceClass_Int32: return prop_result(e, TrackedProp_Success, (int32_t)GetTrackedDeviceClass(i));
      case Prop_ControllerRoleHint_Int32:
        if (i != kHmd)
          return prop_result(e, TrackedProp_Success, (int32_t)GetControllerRoleForTrackedDeviceIndex(i));
        break;
      case Prop_Axis0Type_Int32:
        if (i != kHmd) return prop_result(e, TrackedProp_Success, (int32_t)k_eControllerAxis_Joystick);
        break;
      case Prop_Axis1Type_Int32:
      case Prop_Axis2Type_Int32:
        if (i != kHmd) return prop_result(e, TrackedProp_Success, (int32_t)k_eControllerAxis_Trigger);
        break;
      default: break;
    }
    return prop_result(e, TrackedProp_UnknownProperty, 0);
  }

  uint64_t GetUint64TrackedDeviceProperty(vr::TrackedDeviceIndex_t i, ETrackedDeviceProperty p,
                                          ETrackedPropertyError *e) override {
    if (i >= kTrackerBase && Runtime::get().tracker_present(i)) {
      if (p == Prop_CurrentUniverseId_Uint64) return prop_result(e, TrackedProp_Success, (uint64_t)1);
      if (p == Prop_SupportedButtons_Uint64) return prop_result(e, TrackedProp_Success, (uint64_t)0);
      return prop_result(e, TrackedProp_UnknownProperty, (uint64_t)0);
    }
    if (i >= kDeviceCount) return prop_result(e, TrackedProp_InvalidDevice, (uint64_t)0);
    switch (p) {
      case Prop_CurrentUniverseId_Uint64: return prop_result(e, TrackedProp_Success, (uint64_t)1);
      case Prop_SupportedButtons_Uint64:
        if (i != kHmd)
          return prop_result(e, TrackedProp_Success,
                             ButtonMaskFromId(k_EButton_System) | ButtonMaskFromId(k_EButton_ApplicationMenu) |
                                 ButtonMaskFromId(k_EButton_Grip) | ButtonMaskFromId(k_EButton_A) |
                                 ButtonMaskFromId(k_EButton_Axis0) | ButtonMaskFromId(k_EButton_Axis1) |
                                 ButtonMaskFromId(k_EButton_Axis2));
        break;
      default: break;
    }
    return prop_result(e, TrackedProp_UnknownProperty, (uint64_t)0);
  }

  HmdMatrix34_t GetMatrix34TrackedDeviceProperty(vr::TrackedDeviceIndex_t, ETrackedDeviceProperty,
                                                 ETrackedPropertyError *e) override {
    return prop_result(e, TrackedProp_UnknownProperty, identity34());
  }

  uint32_t GetArrayTrackedDeviceProperty(vr::TrackedDeviceIndex_t, ETrackedDeviceProperty, PropertyTypeTag_t, void *,
                                         uint32_t, ETrackedPropertyError *e) override {
    return prop_result(e, TrackedProp_UnknownProperty, 0u);
  }

  uint32_t GetStringTrackedDeviceProperty(vr::TrackedDeviceIndex_t i, ETrackedDeviceProperty p, char *buf,
                                          uint32_t size, ETrackedPropertyError *e) override {
    if (i >= kTrackerBase) {
      svr_trk_device d;
      if (!Runtime::get().tracker(i, &d)) return prop_result(e, TrackedProp_InvalidDevice, 0u);
      Runtime::get().pose_stats().tracker_props++;
      return tracker_string(d, p, buf, size, e);
    }
    if (i >= kDeviceCount) return prop_result(e, TrackedProp_InvalidDevice, 0u);
    if (i == kHmd) {
      char model[64];
      uint32_t prof = SVR_PROFILE_TOUCH;
      Runtime::get().hmd_info(model, sizeof(model), &prof);
      // The headset presents itself as SteamVR presents that family's HMD (OpenComposite XrHMD/XrTrackedDevice, values
      // validated against SteamVR): titles key on these. VRChat ignores an HMD without Prop_ControllerType_String
      // entirely (no head tracking: picture glued to the face, camera at floor height).
      bool index = prof == SVR_PROFILE_INDEX;
      switch (p) {
        case Prop_TrackingSystemName_String: return copy_string(index ? "lighthouse" : "oculus", buf, size, e);
        case Prop_ModelNumber_String: return copy_string(model, buf, size, e);
        case Prop_ManufacturerName_String: return copy_string(index ? "Valve" : "Oculus", buf, size, e);
        case Prop_SerialNumber_String: return copy_string("steamac-hmd", buf, size, e);
        case Prop_RenderModelName_String: return copy_string("generic_hmd", buf, size, e);
        case Prop_ControllerType_String: return copy_string(index ? "indexhmd" : "oculus", buf, size, e);
        case Prop_RegisteredDeviceType_String: return copy_string(index ? "valve/steamac-hmd" : "oculus/steamac-hmd", buf, size, e);
        default: return prop_result(e, TrackedProp_UnknownProperty, 0u);
      }
    }
    ControllerInfo ci = controller_info(i == kLeft ? 0 : 1);
    switch (p) {
      case Prop_TrackingSystemName_String: return copy_string(ci.tracking_system, buf, size, e);
      case Prop_ModelNumber_String: return copy_string(ci.model, buf, size, e);
      case Prop_ManufacturerName_String: return copy_string(ci.manufacturer, buf, size, e);
      case Prop_SerialNumber_String: return copy_string(i == kLeft ? "steamac-left" : "steamac-right", buf, size, e);
      case Prop_RenderModelName_String: return copy_string(ci.render_model, buf, size, e);
      case Prop_ControllerType_String: return copy_string(ci.controller_type, buf, size, e);
      case Prop_InputProfilePath_String: return copy_string(ci.input_profile, buf, size, e);
      default: return prop_result(e, TrackedProp_UnknownProperty, 0u);
    }
  }

  const char *GetPropErrorNameFromEnum(ETrackedPropertyError err) override {
    switch (err) {
      case TrackedProp_Success: return "TrackedProp_Success";
      case TrackedProp_UnknownProperty: return "TrackedProp_UnknownProperty";
      case TrackedProp_InvalidDevice: return "TrackedProp_InvalidDevice";
      case TrackedProp_BufferTooSmall: return "TrackedProp_BufferTooSmall";
      default: return "TrackedProp_Error";
    }
  }

  bool PollNextEvent(VREvent_t *ev, uint32_t size) override { return Runtime::get().pop_event(ev, size); }
  bool PollNextEventWithPose(ETrackingUniverseOrigin o, VREvent_t *ev, uint32_t size, TrackedDevicePose_t *pose) override {
    if (!Runtime::get().pop_event(ev, size)) return false;
    if (pose) *pose = Runtime::get().device_pose(ev->trackedDeviceIndex, 0);
    (void)o;
    return true;
  }
  bool PollNextEventWithPoseAndOverlays(ETrackingUniverseOrigin o, VREvent_t *ev, uint32_t size,
                                        TrackedDevicePose_t *pose, VROverlayHandle_t *overlay) override {
    if (overlay) *overlay = k_ulOverlayHandleInvalid;
    return PollNextEventWithPose(o, ev, size, pose);
  }

  HiddenAreaMesh_t GetHiddenAreaMesh(EVREye, EHiddenAreaMeshType) override { return HiddenAreaMesh_t{nullptr, 0}; }

  bool GetControllerState(vr::TrackedDeviceIndex_t i, vr::VRControllerState_t *st, uint32_t size) override {
    if ((i != kLeft && i != kRight) || !st || size < sizeof(vr::VRControllerState001_t)) return false;
    Runtime::get().poll_recent(1000000);
    return legacy_controller_state(i == kLeft ? 0 : 1, st);
  }
  bool GetControllerStateWithPose(ETrackingUniverseOrigin, vr::TrackedDeviceIndex_t i, vr::VRControllerState_t *st,
                                  uint32_t size, TrackedDevicePose_t *pose) override {
    if ((i != kLeft && i != kRight) || !st || size < sizeof(vr::VRControllerState001_t)) return false;
    Runtime &rt = Runtime::get();
    rt.poll_recent(1000000);
    if (pose) *pose = rt.device_pose(i, 0);
    return legacy_controller_state(i == kLeft ? 0 : 1, st);
  }
  void TriggerHapticPulse(vr::TrackedDeviceIndex_t i, uint32_t, unsigned short us) override {
    if (i == kLeft || i == kRight) Runtime::get().haptic(i == kLeft ? 0 : 1, us * 1e-6f, 0, 1.0f);
  }

  bool IsInputAvailable() override { return true; }
  bool IsSteamVRDrawingControllers() override { return false; }
  bool ShouldApplicationPause() override { return false; }
  bool ShouldApplicationReduceRenderingWork() override { return false; }
  void AcknowledgeQuit_Exiting() override {}
  const char *GetRuntimeVersion() override { return "steamac-vr 0.1"; }
  vr::EVRInitError SetSDKVersion(uint32_t, uint32_t, uint32_t) override { return VRInitError_None; }
};
}  // namespace

void *system_iface() {
  static System s;
  return static_cast<vr::IVRSystem *>(&s);
}

ControllerInfo controller_info(int hand) {
  bool index = Runtime::get().profile() == SVR_PROFILE_INDEX;
  if (index)
    return {"knuckles",
            hand ? "Knuckles Right" : "Knuckles Left",
            hand ? "{indexcontroller}valve_controller_knu_1_0_right" : "{indexcontroller}valve_controller_knu_1_0_left",
            "lighthouse",
            "Valve",
            "{indexcontroller}/input/index_controller_profile.json"};
  return {"oculus_touch",
          hand ? "Oculus Quest2 (Right Controller)" : "Oculus Quest2 (Left Controller)",
          hand ? "oculus_quest2_controller_right" : "oculus_quest2_controller_left",
          "oculus",
          "Oculus",
          "{oculus}/input/touch_profile.json"};
}

bool legacy_controller_state(int hand, vr::VRControllerState_t *st) {
  Runtime &rt = Runtime::get();
  memset(st, 0, sizeof(vr::VRControllerState001_t));
  float vals[SVR_IN_COUNT];
  rt.hand_inputs(hand, vals);
  auto in = [&](int id) { return vals[id]; };
  uint64_t fid = 0;
  rt.vsync_info(nullptr, &fid);
  st->unPacketNum = (uint32_t)fid;
  auto press = [&](vr::EVRButtonId b, bool on) {
    if (on) st->ulButtonPressed |= vr::ButtonMaskFromId(b);
  };
  auto touch = [&](vr::EVRButtonId b, bool on) {
    if (on) st->ulButtonTouched |= vr::ButtonMaskFromId(b);
  };
  press(vr::k_EButton_ApplicationMenu, in(SVR_IN_B_CLICK) > 0.5f || in(SVR_IN_MENU_CLICK) > 0.5f);
  touch(vr::k_EButton_ApplicationMenu, in(SVR_IN_B_TOUCH) > 0.5f);
  press(vr::k_EButton_A, in(SVR_IN_A_CLICK) > 0.5f);
  touch(vr::k_EButton_A, in(SVR_IN_A_TOUCH) > 0.5f);
  press(vr::k_EButton_Grip, in(SVR_IN_SQUEEZE_CLICK) > 0.5f || in(SVR_IN_SQUEEZE_VALUE) > 0.7f);
  press(vr::k_EButton_Axis0, in(SVR_IN_THUMBSTICK_CLICK) > 0.5f);
  touch(vr::k_EButton_Axis0, in(SVR_IN_THUMBSTICK_TOUCH) > 0.5f);
  press(vr::k_EButton_Axis1, in(SVR_IN_TRIGGER_CLICK) > 0.5f);
  touch(vr::k_EButton_Axis1, in(SVR_IN_TRIGGER_TOUCH) > 0.5f);
  st->rAxis[0].x = in(SVR_IN_THUMBSTICK_X);
  st->rAxis[0].y = in(SVR_IN_THUMBSTICK_Y);
  st->rAxis[1].x = in(SVR_IN_TRIGGER_VALUE);
  st->rAxis[2].x = in(SVR_IN_SQUEEZE_VALUE);
  return rt.device_connected(hand ? kRight : kLeft);
}
}  // namespace svr
