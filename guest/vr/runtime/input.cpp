// SPDX-License-Identifier: Apache-2.0
// IVRInput: SteamVR Input action manifests, the app's default binding file for the headset's controller type,
// action state from the host's input snapshot, pose actions, haptic output, finger-curl summaries.
//
// Handles: every path an application names gets a handle, whether or not a manifest is loaded and whether or
// not the manifest lists it (applications fetch handles before the manifest is known, and the manifest may
// arrive in VR_Init's startup info instead of SetActionManifestPath). Reading an action the manifest does not
// have is not an error: it is inactive. Only k_ulInvalidActionHandle and values this runtime never handed out
// are VRInputError_InvalidHandle. Engines log every failed Get*ActionData call, hundreds per frame.
#include <math.h>
#include <string.h>

#include <algorithm>
#include <cstdio>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "input_bindings.h"
#include "interfaces.h"
#include "json.h"
#include "log.h"
#include "runtime.h"
#include "skeleton.h"
#include "stubs.gen.h"
#include "vrmath.h"

namespace svr {
namespace {
std::string lower(std::string s) {
  for (auto &c : s) c = (char)tolower((unsigned char)c);
  return s;
}

enum class ActionKind : uint8_t { None = 0, Boolean, Vector, Pose, Skeleton, Vibration, Unknown };

ActionKind parse_action_kind(const std::string &type) {
  if (type == "boolean") return ActionKind::Boolean;
  if (type == "vector1" || type == "vector2" || type == "vector3") return ActionKind::Vector;
  if (type == "pose") return ActionKind::Pose;
  if (type == "skeleton") return ActionKind::Skeleton;
  if (type == "vibration") return ActionKind::Vibration;
  return ActionKind::Unknown;
}

struct ActionState {
  bool digital = false, prev_digital = false, active = false;
  float v[3] = {}, prev_v[3] = {};
  uint64_t origin = 0;
  int64_t changed_at = 0;
};

// what a handle names: its path, the manifest action of that name if any, and that action's state for
// any device / the left hand / the right hand (ulRestrictToDevice)
struct Slot {
  std::string path;
  int action = -1;
  ActionKind kind = ActionKind::None;
  int8_t skel_hand = -1;
  int8_t pose_dev[3] = {-1, -1, -1};   // by restrict source: 0 any, 1 left, 2 right
  int8_t pose_hand[3] = {-1, -1, -1};
  uint8_t haptic_mask = 0;
  ActionState st[3];
};

struct CompiledBinding {
  const Binding *b;
  size_t set_slot;
  size_t out_slot;
};

struct CompiledChord {
  struct Input {
    int hand;
    InputComp comp_id;
    InputSlot sub_id;
  };
  size_t set_slot;
  size_t out_slot;
  uint8_t first_hand;
  std::vector<Input> inputs;
};

struct CompiledHead {
  size_t set_slot;
  size_t out_slot;
};
const char *const kHandPath[2] = {"/user/hand/left", "/user/hand/right"};

class Input : public StubIVRInput {
 public:
  Input() {
    for (int h = 0; h < 2; h++) hand_handle_[h] = handle(kHandPath[h]);
  }

  EVRInputError SetActionManifestPath(const char *path) override {
    std::lock_guard<std::mutex> g(m_);
    if (path && !manifest_path_.empty() && manifest_path_ == path) return VRInputError_None;  // e.g. after startup info
    Manifest m;
    std::string err;
    if (!m.load(path ? path : "", controller_type(), &err)) {
      SVR_ERR("action manifest %s: %s", path ? path : "(null)", err.c_str());
      return VRInputError_InvalidParam;
    }
    if (!err.empty()) SVR_ERR("action manifest %s: %s (actions stay unbound)", path, err.c_str());
    clear_slots_locked();
    manifest_ = std::move(m);
    manifest_path_ = path ? path : "";
    for (size_t i = 0; i < manifest_.actions.size(); i++) {
      uint64_t h = handle(manifest_.actions[i].name);
      Slot &s = slots_[h - 1];
      bool first = s.action < 0;
      s.action = (int)i;
      s.kind = parse_action_kind(manifest_.actions[i].type);
      if (manifest_.actions[i].skeleton == "/skeleton/hand/left") s.skel_hand = 0;
      else if (manifest_.actions[i].skeleton == "/skeleton/hand/right") s.skel_hand = 1;
      if (first) action_slots_.push_back(h - 1);
    }
    for (const auto &sk : manifest_.skeletons) {
      auto it = handles_.find(sk.output);
      if (it == handles_.end()) continue;
      Slot &s = slots_[it->second - 1];
      if (s.action >= 0 && s.skel_hand < 0) s.skel_hand = (int8_t)sk.hand;
    }
    for (size_t idx : action_slots_) {
      Slot &s = slots_[idx];
      if (s.kind == ActionKind::Skeleton && s.skel_hand >= 0) {
        int8_t dev = s.skel_hand ? SVR_DEV_RIGHT_GRIP : SVR_DEV_LEFT_GRIP;
        s.pose_dev[0] = dev;
        s.pose_hand[0] = s.skel_hand;
        s.pose_dev[1 + s.skel_hand] = dev;
        s.pose_hand[1 + s.skel_hand] = s.skel_hand;
      }
    }
    for (const auto &p : manifest_.poses) {
      auto it = handles_.find(p.output);
      if (it == handles_.end()) continue;
      Slot &s = slots_[it->second - 1];
      if (s.action < 0 || s.kind != ActionKind::Pose) continue;
      int8_t dev = p.aim ? (p.hand ? SVR_DEV_RIGHT_AIM : SVR_DEV_LEFT_AIM)
                         : (p.hand ? SVR_DEV_RIGHT_GRIP : SVR_DEV_LEFT_GRIP);
      if (s.pose_dev[0] < 0) s.pose_dev[0] = dev, s.pose_hand[0] = (int8_t)p.hand;
      if (s.pose_dev[1 + p.hand] < 0) s.pose_dev[1 + p.hand] = dev, s.pose_hand[1 + p.hand] = (int8_t)p.hand;
    }
    for (const auto &hb : manifest_.haptics) {
      auto it = handles_.find(hb.output);
      if (it != handles_.end() && slots_[it->second - 1].action >= 0)
        slots_[it->second - 1].haptic_mask |= (uint8_t)(1u << hb.hand);
    }
    compiled_bindings_.reserve(manifest_.bindings.size());
    for (const Binding &b : manifest_.bindings) {
      auto it = handles_.find(b.output);
      if (it == handles_.end() || slots_[it->second - 1].action < 0) continue;
      size_t out_slot = (size_t)(it->second - 1);
      size_t set_slot = (size_t)(handle(b.set) - 1);
      compiled_bindings_.push_back({&b, set_slot, out_slot});
    }
    compiled_chords_.reserve(manifest_.chords.size());
    for (const ChordBinding &cb : manifest_.chords) {
      auto it = handles_.find(cb.output);
      if (it == handles_.end() || slots_[it->second - 1].action < 0 || cb.inputs.empty()) continue;
      CompiledChord cc;
      cc.out_slot = (size_t)(it->second - 1);
      cc.set_slot = (size_t)(handle(cb.set) - 1);
      cc.first_hand = (uint8_t)cb.inputs[0].hand;
      cc.inputs.reserve(cb.inputs.size());
      for (const auto &ci : cb.inputs) {
        InputComp comp = ci.comp_id != InputComp::Unset ? ci.comp_id : parse_input_comp(ci.component);
        InputSlot sub = (ci.slot_id != InputSlot::Unset ? ci.slot_id : parse_input_slot(ci.slot)) == InputSlot::Touch
                            ? InputSlot::Touch
                            : InputSlot::Click;
        cc.inputs.push_back({ci.hand, comp, sub});
      }
      compiled_chords_.push_back(std::move(cc));
    }
    for (const auto &hb : manifest_.head) {
      if (hb.component != "proximity") continue;
      auto it = handles_.find(hb.output);
      if (it == handles_.end() || slots_[it->second - 1].action < 0) continue;
      size_t out_slot = (size_t)(it->second - 1);
      size_t set_slot = (size_t)(handle(hb.set) - 1);
      compiled_head_.push_back({set_slot, out_slot});
    }
    active_set_hands_.assign(slots_.size(), 0);
    SVR_INFO("action manifest %s: %zu actions, %zu bindings for %s", path, manifest_.actions.size(),
             manifest_.bindings.size(), manifest_.binding_controller.c_str());
    return VRInputError_None;
  }

  EVRInputError GetActionSetHandle(const char *name, VRActionSetHandle_t *h) override {
    if (!name || !h) return VRInputError_InvalidParam;
    std::lock_guard<std::mutex> g(m_);
    *h = handle(name);
    return VRInputError_None;
  }
  EVRInputError GetActionHandle(const char *name, VRActionHandle_t *h) override {
    if (!name || !h) return VRInputError_InvalidParam;
    std::lock_guard<std::mutex> g(m_);
    *h = handle(name);
    return VRInputError_None;
  }
  EVRInputError GetInputSourceHandle(const char *path, VRInputValueHandle_t *h) override {
    if (!path || !h) return VRInputError_InvalidParam;
    std::lock_guard<std::mutex> g(m_);
    *h = handle(path);
    return VRInputError_None;
  }

  EVRInputError UpdateActionState(VRActiveActionSet_t *sets, uint32_t set_size, uint32_t count) override {
    if (set_size < offsetof(VRActiveActionSet_t, ulSecondaryActionSet) || (count && !sets))
      return VRInputError_InvalidParam;
    Runtime &rt = Runtime::get();
    rt.poll_recent(1000000);
    InputSnapshot snap;
    bool hmd_connected = false;
    rt.input_snapshot(snap.v, &hmd_connected);
    int64_t now = now_ns();
    std::lock_guard<std::mutex> g(m_);
    if (!active_set_hands_.empty()) memset(active_set_hands_.data(), 0, active_set_hands_.size());
    bool any_active = false;
    bool with_secondary = set_size >= offsetof(VRActiveActionSet_t, ulSecondaryActionSet) + sizeof(VRActionSetHandle_t);
    for (uint32_t i = 0; i < count; i++) {
      auto *s = (const VRActiveActionSet_t *)((const char *)sets + (size_t)i * set_size);
      // restricted to a device that is not a hand: no controller binding of the set applies
      int src = source(s->ulRestrictedToDevice);
      unsigned hands = src == 0 ? 3u : src > 0 ? 1u << (src - 1) : 0u;
      if (s->ulActionSet && s->ulActionSet <= slots_.size() && hands) {
        size_t idx = (size_t)(s->ulActionSet - 1);
        if (idx < active_set_hands_.size()) active_set_hands_[idx] |= (uint8_t)hands, any_active = true;
      }
      if (with_secondary && src > 0 && s->ulSecondaryActionSet && s->ulSecondaryActionSet <= slots_.size()) {
        size_t idx = (size_t)(s->ulSecondaryActionSet - 1);
        if (idx < active_set_hands_.size()) active_set_hands_[idx] |= (uint8_t)(3u & ~hands), any_active = true;
      }
    }
    for (size_t i : action_slots_)
      for (ActionState &st : slots_[i].st) {
        st.prev_digital = st.digital;
        memcpy(st.prev_v, st.v, sizeof(st.v));
        st.digital = false, st.active = false;
        memset(st.v, 0, sizeof(st.v));
        st.origin = 0;
      }
    if (any_active) {
      for (const CompiledBinding &cb : compiled_bindings_) {
        const Binding &b = *cb.b;
        if (!((active_set_hands_[cb.set_slot] >> b.hand) & 1u)) continue;
        ActionValue v;
        if (!eval_binding(b, snap, &v)) continue;
        Slot &slot = slots_[cb.out_slot];
        const uint64_t hh = hand_handle_[b.hand];
        for (int idx : {0, 1 + b.hand}) {
          ActionState &st = slot.st[idx];
          st.active = true;
          bool stronger = v.digital > st.digital || fabsf(v.v[0]) + fabsf(v.v[1]) > fabsf(st.v[0]) + fabsf(st.v[1]);
          if (!st.origin || stronger) st.origin = hh;
          st.digital = st.digital || v.digital;
          for (int k = 0; k < 3; k++)
            if (fabsf(v.v[k]) > fabsf(st.v[k])) st.v[k] = v.v[k];
        }
      }
      for (const CompiledChord &cc : compiled_chords_) {
        bool all = true, set_active = true;
        const uint8_t sh = active_set_hands_[cc.set_slot];
        for (const auto &ci : cc.inputs) {
          set_active = set_active && ((sh >> ci.hand) & 1u);
          all = all && read_raw_input(snap, ci.hand, ci.comp_id, ci.sub_id) > 0.5f;
        }
        if (!set_active) continue;
        Slot &slot = slots_[cc.out_slot];
        const uint64_t hh = hand_handle_[cc.first_hand];
        for (int idx : {0, 1 + (int)cc.first_hand}) {
          ActionState &st = slot.st[idx];
          st.active = true;
          bool stronger = all > st.digital;
          if (!st.origin || stronger) st.origin = hh;
          st.digital = st.digital || all;
          float fv = all ? 1.0f : 0.0f;
          if (fabsf(fv) > fabsf(st.v[0])) st.v[0] = fv;
        }
      }
      // headset bindings (VRChat's HeadsetOnHead = /user/head/proximity): a connected headset is worn
      for (const CompiledHead &ch : compiled_head_) {
        if (!active_set_hands_[ch.set_slot]) continue;
        ActionState &st = slots_[ch.out_slot].st[0];
        st.active = true;
        st.digital = st.digital || hmd_connected;
        if (st.digital) st.v[0] = 1;
      }
    }
    for (size_t i : action_slots_)
      for (ActionState &st : slots_[i].st)
        if (st.digital != st.prev_digital || memcmp(st.v, st.prev_v, sizeof(st.v))) st.changed_at = now;
    update_time_ = now;
    return VRInputError_None;
  }

  EVRInputError GetDigitalActionData(VRActionHandle_t a, InputDigitalActionData_t *d, uint32_t size,
                                     VRInputValueHandle_t restrict_to) override {
    if (!d || size < sizeof(*d)) return VRInputError_InvalidParam;
    std::lock_guard<std::mutex> g(m_);
    if (!valid(a)) return VRInputError_InvalidHandle;
    memset(d, 0, sizeof(*d));
    const Slot &s = slots_[a - 1];
    if (s.action < 0) return VRInputError_None;  // not in the manifest: inactive
    if (s.kind != ActionKind::Boolean) return VRInputError_WrongType;
    const ActionState *st = restricted(a, restrict_to);
    if (!st || !st->active) return VRInputError_None;
    d->bActive = true;
    d->activeOrigin = st->origin;
    d->bState = st->digital;
    d->bChanged = st->digital != st->prev_digital;
    d->fUpdateTime = (float)((st->changed_at - update_time_) * 1e-9);  // relative to now, negative = past
    return VRInputError_None;
  }

  EVRInputError GetAnalogActionData(VRActionHandle_t a, InputAnalogActionData_t *d, uint32_t size,
                                    VRInputValueHandle_t restrict_to) override {
    if (!d || size < sizeof(*d)) return VRInputError_InvalidParam;
    std::lock_guard<std::mutex> g(m_);
    if (!valid(a)) return VRInputError_InvalidHandle;
    memset(d, 0, sizeof(*d));
    const Slot &s = slots_[a - 1];
    if (s.action < 0) return VRInputError_None;  // not in the manifest: inactive
    if (s.kind != ActionKind::Vector) return VRInputError_WrongType;
    const ActionState *st = restricted(a, restrict_to);
    if (!st || !st->active) return VRInputError_None;
    d->bActive = true;
    d->activeOrigin = st->origin;
    d->x = st->v[0], d->y = st->v[1], d->z = st->v[2];
    d->deltaX = st->v[0] - st->prev_v[0], d->deltaY = st->v[1] - st->prev_v[1], d->deltaZ = st->v[2] - st->prev_v[2];
    d->fUpdateTime = (float)((st->changed_at - update_time_) * 1e-9);
    return VRInputError_None;
  }

  EVRInputError GetPoseActionDataRelativeToNow(VRActionHandle_t a, ETrackingUniverseOrigin, float seconds,
                                               InputPoseActionData_t *d, uint32_t size,
                                               VRInputValueHandle_t restrict_to) override {
    return pose_data(a, false, seconds, d, size, restrict_to);
  }
  EVRInputError GetPoseActionDataForNextFrame(VRActionHandle_t a, ETrackingUniverseOrigin, InputPoseActionData_t *d,
                                              uint32_t size, VRInputValueHandle_t restrict_to) override {
    return pose_data(a, true, 0.0f, d, size, restrict_to);
  }

  EVRInputError GetSkeletalActionData(VRActionHandle_t a, InputSkeletalActionData_t *d, uint32_t size) override {
    if (!d || size < sizeof(*d)) return VRInputError_InvalidParam;
    int hand = -1;
    uint64_t origin = 0;
    {
      std::lock_guard<std::mutex> g(m_);
      hand = skeleton_hand(a);
      if (hand < -1) return VRInputError_InvalidHandle;
      if (hand >= 0) origin = hand_handle_[hand];
    }
    memset(d, 0, sizeof(*d));
    d->bActive = hand >= 0 && Runtime::get().device_connected(hand ? kRight : kLeft);
    d->activeOrigin = origin;
    return VRInputError_None;
  }

  EVRInputError GetBoneCount(VRActionHandle_t a, uint32_t *count) override {
    if (!count) return VRInputError_InvalidParam;
    std::lock_guard<std::mutex> g(m_);
    if (skeleton_hand(a) < -1) return VRInputError_InvalidHandle;
    *count = kHandBoneCount;
    return VRInputError_None;
  }
  EVRInputError GetBoneHierarchy(VRActionHandle_t a, BoneIndex_t *parents, uint32_t count) override {
    if (!parents || count < (uint32_t)kHandBoneCount) return VRInputError_InvalidParam;
    std::lock_guard<std::mutex> g(m_);
    if (skeleton_hand(a) < -1) return VRInputError_InvalidHandle;
    for (int i = 0; i < kHandBoneCount; i++) parents[i] = hand_bone_parent(i);
    return VRInputError_None;
  }
  EVRInputError GetBoneName(VRActionHandle_t a, BoneIndex_t bone, char *name, uint32_t len) override {
    std::lock_guard<std::mutex> g(m_);
    int hand = skeleton_hand(a);
    if (hand < -1) return VRInputError_InvalidHandle;
    const char *n = hand_bone_name(hand > 0, bone);
    if (!n) return VRInputError_InvalidBoneIndex;
    size_t nlen = strlen(n);
    if (!name || len <= nlen) return VRInputError_BufferTooSmall;
    memcpy(name, n, nlen + 1);
    return VRInputError_None;
  }
  EVRInputError GetSkeletalReferenceTransforms(VRActionHandle_t a, EVRSkeletalTransformSpace space,
                                               EVRSkeletalReferencePose pose, VRBoneTransform_t *out,
                                               uint32_t count) override {
    if (!out || count < (uint32_t)kHandBoneCount) return VRInputError_InvalidParam;
    std::lock_guard<std::mutex> g(m_);
    int hand = skeleton_hand(a);
    if (hand < -1) return VRInputError_InvalidHandle;
    hand_reference_pose(hand > 0, pose, out);
    if (space == VRSkeletalTransformSpace_Model) hand_to_model_space(out, out);
    return VRInputError_None;
  }
  EVRInputError GetSkeletalTrackingLevel(VRActionHandle_t a, EVRSkeletalTrackingLevel *level) override {
    if (!level) return VRInputError_InvalidParam;
    std::lock_guard<std::mutex> g(m_);
    if (skeleton_hand(a) < -1) return VRInputError_InvalidHandle;
    *level = VRSkeletalTracking_Estimated;  // fingers follow buttons, triggers and touch sensors
    return VRInputError_None;
  }
  EVRInputError GetSkeletalBoneData(VRActionHandle_t a, EVRSkeletalTransformSpace space, EVRSkeletalMotionRange range,
                                    VRBoneTransform_t *out, uint32_t count) override {
    if (!out || count < (uint32_t)kHandBoneCount) return VRInputError_InvalidParam;
    int hand = -1;
    {
      std::lock_guard<std::mutex> g(m_);
      hand = skeleton_hand(a);
      if (hand < -1) return VRInputError_InvalidHandle;
      if (hand < 0) return VRInputError_NoData;
    }
    bones(hand, range, out);
    if (space == VRSkeletalTransformSpace_Model) hand_to_model_space(out, out);
    return VRInputError_None;
  }
  EVRInputError GetSkeletalSummaryData(VRActionHandle_t a, EVRSummaryType, VRSkeletalSummaryData_t *s) override {
    if (!s) return VRInputError_InvalidParam;
    int hand = -1;
    {
      std::lock_guard<std::mutex> g(m_);
      hand = skeleton_hand(a);
      if (hand < -1) return VRInputError_InvalidHandle;
      if (hand < 0) return VRInputError_NoData;
    }
    float vals[SVR_IN_COUNT];
    Runtime::get().hand_inputs(hand, vals);
    finger_curls(hand, vals, s->flFingerCurl);
    for (float &f : s->flFingerSplay) f = 0.2f;
    return VRInputError_None;
  }
  // "Compressed" bone data is only ever handed back to DecompressSkeletalBoneData of the same runtime: a tag and
  // the parent-space transforms.
  EVRInputError GetSkeletalBoneDataCompressed(VRActionHandle_t a, EVRSkeletalMotionRange range, void *out, uint32_t size,
                                              uint32_t *required) override {
    if (required) *required = sizeof(PackedBones);
    if (!out || size < sizeof(PackedBones)) return VRInputError_BufferTooSmall;
    PackedBones p;
    p.tag = kPackedTag;
    EVRInputError e = GetSkeletalBoneData(a, VRSkeletalTransformSpace_Parent, range, p.bones, kHandBoneCount);
    if (e != VRInputError_None) return e;
    memcpy(out, &p, sizeof(p));
    return VRInputError_None;
  }
  EVRInputError DecompressSkeletalBoneData(const void *in, uint32_t size, EVRSkeletalTransformSpace space,
                                           VRBoneTransform_t *out, uint32_t count) override {
    PackedBones p;
    if (!in || !out || size < sizeof(p) || count < (uint32_t)kHandBoneCount) return VRInputError_InvalidParam;
    memcpy(&p, in, sizeof(p));
    if (p.tag != kPackedTag) return VRInputError_InvalidCompressedData;
    if (space == VRSkeletalTransformSpace_Model) hand_to_model_space(p.bones, p.bones);
    memcpy(out, p.bones, sizeof(p.bones));
    return VRInputError_None;
  }

  EVRInputError TriggerHapticVibrationAction(VRActionHandle_t a, float start, float duration, float frequency,
                                             float amplitude, VRInputValueHandle_t restrict_to) override {
    uint8_t mask = 0;
    {
      std::lock_guard<std::mutex> g(m_);
      if (!valid(a)) return VRInputError_InvalidHandle;
      const Slot &s = slots_[a - 1];
      if (s.action < 0) return VRInputError_None;
      if (s.kind != ActionKind::Vibration) return VRInputError_WrongType;
      int src = source(restrict_to);
      uint8_t allow = src == 0 ? 3u : src > 0 ? (uint8_t)(1u << (src - 1)) : 0u;
      mask = s.haptic_mask & allow;
    }
    (void)start;  // the host schedules at receipt; start offsets are below one frame in practice
    for (int h = 0; h < 2; h++)
      if (mask & (1u << h)) Runtime::get().haptic(h, duration, frequency, amplitude);
    return VRInputError_None;
  }

  EVRInputError GetActionOrigins(VRActionSetHandle_t, VRActionHandle_t a, VRInputValueHandle_t *out,
                                 uint32_t n) override {
    std::lock_guard<std::mutex> g(m_);
    if (!valid(a)) return VRInputError_InvalidHandle;
    if (!out && n) return VRInputError_InvalidParam;
    const Action *act = action(a);
    std::vector<VRInputValueHandle_t> o;
    if (act)
      for (int h : bound_hands(act->name)) o.push_back(hand_handle_[h]);
    for (uint32_t i = 0; i < n; i++) out[i] = i < o.size() ? o[i] : k_ulInvalidInputValueHandle;
    return VRInputError_None;
  }

  EVRInputError GetOriginLocalizedName(VRInputValueHandle_t origin, char *buf, uint32_t size, int32_t) override {
    std::lock_guard<std::mutex> g(m_);
    if (!valid(origin) || !buf || !size) return VRInputError_InvalidHandle;
    const std::string &p = slots_[origin - 1].path;
    std::string name = p == "/user/hand/left" ? "Left Hand" : p == "/user/hand/right" ? "Right Hand" : p;
    snprintf(buf, size, "%s", name.c_str());
    return VRInputError_None;
  }

  EVRInputError GetOriginTrackedDeviceInfo(VRInputValueHandle_t origin, InputOriginInfo_t *info, uint32_t size) override {
    if (!info || size < sizeof(*info)) return VRInputError_InvalidParam;
    std::lock_guard<std::mutex> g(m_);
    if (!valid(origin)) return VRInputError_InvalidHandle;
    const std::string &p = slots_[origin - 1].path;
    memset(info, 0, sizeof(*info));
    info->devicePath = origin;
    info->trackedDeviceIndex = p == "/user/hand/left" ? kLeft : p == "/user/hand/right" ? kRight
                               : p == "/user/head" ? kHmd : k_unTrackedDeviceIndexInvalid;
    return VRInputError_None;
  }

  EVRInputError GetActionBindingInfo(VRActionHandle_t a, InputBindingInfo_t *info, uint32_t size, uint32_t count,
                                     uint32_t *returned) override {
    std::lock_guard<std::mutex> g(m_);
    if (!valid(a)) return VRInputError_InvalidHandle;
    uint32_t n = 0;
    for (auto &b : manifest_.bindings) {
      if (b.output != slots_[a - 1].path) continue;
      if (info && n < count && size) {
        InputBindingInfo_t bi;  // older versions of the struct are a prefix of it: the caller's size decides
        memset(&bi, 0, sizeof(bi));
        snprintf(bi.rchDevicePathName, sizeof(bi.rchDevicePathName), "%s", b.hand ? "/user/hand/right" : "/user/hand/left");
        snprintf(bi.rchInputPathName, sizeof(bi.rchInputPathName), "%s", b.input_path.c_str());
        snprintf(bi.rchModeName, sizeof(bi.rchModeName), "%s", b.mode.c_str());
        snprintf(bi.rchSlotName, sizeof(bi.rchSlotName), "%s", b.slot.c_str());
        snprintf(bi.rchInputSourceType, sizeof(bi.rchInputSourceType), "%s", "controller");
        memcpy((char *)info + (size_t)n * size, &bi, std::min((size_t)size, sizeof(bi)));
      }
      n++;
    }
    if (returned) *returned = std::min(n, count);
    return info && n > count ? VRInputError_BufferTooSmall : VRInputError_None;
  }

  EVRInputError GetDominantHand(ETrackedControllerRole *r) override {
    if (r) *r = TrackedControllerRole_RightHand;
    return VRInputError_None;
  }
  EVRInputError SetDominantHand(ETrackedControllerRole) override { return VRInputError_None; }
  EVRInputError ShowActionOrigins(VRActionSetHandle_t, VRActionHandle_t) override { return VRInputError_None; }
  EVRInputError ShowBindingsForActionSet(VRActiveActionSet_t *, uint32_t, uint32_t, VRInputValueHandle_t) override {
    return VRInputError_None;
  }
  bool IsUsingLegacyInput() override { return false; }
  EVRInputError OpenBindingUI(const char *, VRActionSetHandle_t, VRInputValueHandle_t, bool) override {
    return VRInputError_None;
  }
  EVRInputError GetBindingVariant(vr::VRInputValueHandle_t, char *buf, uint32_t size) override {
    if (buf && size) buf[0] = 0;
    return VRInputError_None;
  }

  // handles stay valid for the life of the process: an application may keep them across VR_Shutdown/VR_Init
  void reset() {
    std::lock_guard<std::mutex> g(m_);
    manifest_ = Manifest{};
    manifest_path_.clear();
    clear_slots_locked();
    active_set_hands_.clear();
  }

 private:
  static std::string controller_type() { return controller_info(0).controller_type; }

  void clear_slots_locked() {
    action_slots_.clear();
    compiled_bindings_.clear();
    compiled_chords_.clear();
    compiled_head_.clear();
    for (Slot &s : slots_) {
      s.action = -1;
      s.kind = ActionKind::None;
      s.skel_hand = -1;
      s.pose_dev[0] = s.pose_dev[1] = s.pose_dev[2] = -1;
      s.pose_hand[0] = s.pose_hand[1] = s.pose_hand[2] = -1;
      s.haptic_mask = 0;
      s.st[0] = s.st[1] = s.st[2] = ActionState{};
    }
  }

  // path handles are 1-based indices into slots_ (OpenVR paths are case-insensitive)
  uint64_t handle(const std::string &path) {
    std::string p = lower(path);
    auto [it, inserted] = handles_.emplace(std::move(p), slots_.size() + 1);
    if (inserted) {
      slots_.emplace_back();
      slots_.back().path = it->first;
    }
    return it->second;
  }
  bool valid(uint64_t h) const { return h && h <= slots_.size(); }
  const Action *action(VRActionHandle_t h) const {
    return valid(h) && slots_[h - 1].action >= 0 ? &manifest_.actions[slots_[h - 1].action] : nullptr;
  }
  // 0 any device, 1 left hand, 2 right hand, -1 another device (nothing of ours is bound there)
  int source(VRInputValueHandle_t h) const {
    return h == k_ulInvalidInputValueHandle ? 0 : h == hand_handle_[0] ? 1 : h == hand_handle_[1] ? 2 : -1;
  }
  const ActionState *restricted(VRActionHandle_t a, VRInputValueHandle_t restrict_to) const {
    int src = source(restrict_to);
    return src < 0 ? nullptr : &slots_[a - 1].st[src];
  }
  std::vector<int> bound_hands(const std::string &action) const {
    std::vector<int> hands;
    auto add = [&](int h) {
      if (std::find(hands.begin(), hands.end(), h) == hands.end()) hands.push_back(h);
    };
    std::string name = lower(action);
    for (auto &b : manifest_.bindings)
      if (b.output == name) add(b.hand);
    for (auto &p : manifest_.poses)
      if (p.output == name) add(p.hand);
    for (auto &p : manifest_.haptics)
      if (p.output == name) add(p.hand);
    return hands;
  }
  static const uint32_t kPackedTag = 0x314b5353;  // "SSK1"
  struct PackedBones {
    uint32_t tag;
    VRBoneTransform_t bones[kHandBoneCount];
  };
  void bones(int hand, EVRSkeletalMotionRange range, VRBoneTransform_t *out) {
    float raw[5], curl[5], vals[SVR_IN_COUNT];
    const float splay[5] = {0, 0, 0, 0, 0};
    Runtime::get().hand_inputs(hand, vals);
    finger_curls(hand, vals, raw);
    hand_limit_curls(range, raw, curl);
    hand_pose(hand, curl, splay, out);
  }
  // -2 invalid handle, -1 not bound (or not a manifest action), else hand
  int skeleton_hand(VRActionHandle_t a) const {
    if (!valid(a)) return -2;
    return slots_[a - 1].action < 0 ? -1 : (int)slots_[a - 1].skel_hand;
  }
  EVRInputError pose_data(VRActionHandle_t a, bool next_frame, float seconds, InputPoseActionData_t *d, uint32_t size,
                          VRInputValueHandle_t restrict_to) {
    if (!d || size < sizeof(*d)) return VRInputError_InvalidParam;
    Runtime &rt = Runtime::get();
    rt.pose_stats().pose_action++;
    int dev = -1, hand = -1;
    uint64_t origin = 0;
    {
      std::lock_guard<std::mutex> g(m_);
      if (!valid(a)) return VRInputError_InvalidHandle;
      memset(d, 0, sizeof(*d));
      const Slot &s = slots_[a - 1];
      if (s.action < 0) {
        rt.pose_stats().pose_action_inactive++;
        return VRInputError_None;
      }
      if (s.kind != ActionKind::Pose && s.kind != ActionKind::Skeleton) return VRInputError_WrongType;
      int want = source(restrict_to);
      if (want < 0 || s.pose_dev[want] < 0) {
        rt.pose_stats().pose_action_inactive++;
        return VRInputError_None;
      }
      dev = s.pose_dev[want];
      hand = s.pose_hand[want];
      origin = hand_handle_[hand];
    }
    bool conn = false;
    rt.pose_action_query(dev, hand, next_frame, seconds, &conn, &d->pose);
    if (conn) {
      d->bActive = true;
      d->activeOrigin = origin;
    } else {
      rt.pose_stats().pose_action_inactive++;
    }
    return VRInputError_None;
  }

  std::mutex m_;
  Manifest manifest_;
  std::string manifest_path_;
  std::vector<Slot> slots_;           // handle - 1 → path, action, state
  std::vector<size_t> action_slots_;  // the slots of the manifest's actions
  std::vector<CompiledBinding> compiled_bindings_;
  std::vector<CompiledChord> compiled_chords_;
  std::vector<CompiledHead> compiled_head_;
  std::vector<uint8_t> active_set_hands_;
  std::unordered_map<std::string, uint64_t> handles_;
  uint64_t hand_handle_[2] = {};
  int64_t update_time_ = 0;
};

Input &instance() {
  static Input i;
  return i;
}
}  // namespace

void *input_iface() { return static_cast<vr::IVRInput *>(&instance()); }
void input_reset() { instance().reset(); }

// VR_Init's startup info: {"action_manifest_path": "..."} is how Unity's OpenVR XR plugin names the manifest
// (the SteamVR Unity plugin then never calls SetActionManifestPath)
void input_startup_info(const char *startup) {
  Json root;
  std::string err;
  if (!startup || !*startup || !Json::parse(startup, &root, &err) || !root.is_obj()) return;
  std::string path = root.get_str("action_manifest_path");
  if (!path.empty()) instance().SetActionManifestPath(path.c_str());
}
}  // namespace svr
