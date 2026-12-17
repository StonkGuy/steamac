// SPDX-License-Identifier: Apache-2.0
// Unit tests for the runtime's pure parts: JSON, binding parsing and evaluation, pose math, the hand skeleton
// and the overlay state.
#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>

#include <atomic>
#include <cmath>
#include <condition_variable>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "input_bindings.h"
#include "interfaces.h"
#include "json.h"
#include "runtime.h"
#include "skeleton.h"
#include "trackers.h"
#include "transport.h"
#include "vrmath.h"

using namespace svr;

static int failures, checks;
#define CHECK(c)                                               \
  do {                                                         \
    checks++;                                                  \
    if (!(c)) failures++, printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #c); \
  } while (0)

static bool near(float a, float b, float e = 1e-5f) { return fabsf(a - b) <= e; }

static void test_json() {
  Json j;
  std::string err;
  CHECK(Json::parse("{\"a\": [1, 2.5, -3e2], \"b\": \"x\\u00e9\\n\", \"c\": true, \"d\": null,}", &j, &err));
  CHECK(j.get("a")->arr.size() == 3 && near((float)j.get("a")->arr[2].num, -300));
  CHECK(j.get_str("b") == "x\xc3\xa9\n");
  CHECK(j.get("c")->b && j.get("d")->type == Json::Null);
  CHECK(!Json::parse("{\"a\": }", &j, &err) && !err.empty());
  CHECK(!Json::parse("[1] x", &j, &err));
  CHECK(Json::parse("\xef\xbb\xbf// comment\n{\"k\":\"\\ud83d\\ude00\"}", &j, &err) && j.get_str("k") == "\xf0\x9f\x98\x80");
}

static const char *kBindings = R"({"bindings": {"/actions/Main": {
  "sources": [
    {"path": "/user/hand/right/input/a", "mode": "toggle_button", "inputs": {"click": {"output": "/actions/main/in/Toggle"}}},
    {"path": "/user/hand/left/input/grip", "mode": "grab", "inputs": {"grab": {"output": "/actions/main/in/Grab"}}},
    {"path": "/user/hand/left/input/joystick", "mode": "dpad", "parameters": {"sub_mode": "touch"},
     "inputs": {"north": {"output": "/actions/main/in/Up"}, "east": {"output": "/actions/main/in/Right"}}},
    {"path": "/user/hand/right/input/trigger", "mode": "trigger", "parameters": {"click_activate_threshold": 0.6},
     "inputs": {"pull": {"output": "/actions/main/in/Fire"}, "touch": {"output": "/actions/main/in/FireTouch"}}},
    {"path": "/user/head/proximity", "mode": "button", "inputs": {"click": {"output": "/actions/main/in/Ignored"}}}
  ],
  "poses": [{"output": "/actions/main/in/Aim", "path": "/user/hand/right/pose/tip"}],
  "haptics": [{"output": "/actions/main/out/Buzz", "path": "/user/hand/left/output/haptic"}]
}, "/actions/other": {"sources": [
    {"path": "/user/hand/right/input/b", "mode": "button", "inputs": {"click": {"output": "/actions/other/in/B"}}}]}}})";

struct Collected {
  std::map<std::string, ActionValue> v;
};

static Collected run(const Manifest &m, const InputSnapshot &in, std::vector<std::string> sets = {"/actions/main"}) {
  Collected c;
  evaluate(m, sets, in, 0, [&](const std::string &a, int, const ActionValue &v) {
    ActionValue &o = c.v[a];
    o.digital = o.digital || v.digital;
    for (int i = 0; i < 3; i++)
      if (fabsf(v.v[i]) > fabsf(o.v[i])) o.v[i] = v.v[i];
  });
  return c;
}

static void test_bindings() {
  Manifest m;
  std::string err;
  CHECK(m.load_bindings_text(kBindings, &err));
  CHECK(m.bindings.size() == 7);  // head source skipped; dpad and trigger give two each
  CHECK(m.poses.size() == 1 && m.poses[0].aim && m.poses[0].hand == 1);
  CHECK(m.haptics.size() == 1 && m.haptics[0].hand == 0);

  InputSnapshot in;
  // toggle: flips on each rising edge
  in.v[1][SVR_IN_A_CLICK] = 1;
  CHECK(run(m, in).v["/actions/main/in/Toggle"].digital);
  CHECK(run(m, in).v["/actions/main/in/Toggle"].digital);  // still held: no flip
  in.v[1][SVR_IN_A_CLICK] = 0;
  CHECK(run(m, in).v["/actions/main/in/Toggle"].digital);
  in.v[1][SVR_IN_A_CLICK] = 1;
  CHECK(!run(m, in).v["/actions/main/in/Toggle"].digital);

  // grab: 0.7 to engage, holds above 0.6
  in.v[0][SVR_IN_SQUEEZE_VALUE] = 0.65f;
  CHECK(!run(m, in).v["/actions/main/in/Grab"].digital);
  in.v[0][SVR_IN_SQUEEZE_VALUE] = 0.75f;
  CHECK(run(m, in).v["/actions/main/in/Grab"].digital);
  in.v[0][SVR_IN_SQUEEZE_VALUE] = 0.65f;
  CHECK(run(m, in).v["/actions/main/in/Grab"].digital);
  in.v[0][SVR_IN_SQUEEZE_VALUE] = 0.5f;
  CHECK(!run(m, in).v["/actions/main/in/Grab"].digital);

  // dpad with sub_mode touch
  in.v[0][SVR_IN_THUMBSTICK_Y] = 0.9f;
  CHECK(!run(m, in).v["/actions/main/in/Up"].digital);  // not touched
  in.v[0][SVR_IN_THUMBSTICK_TOUCH] = 1;
  Collected c = run(m, in);
  CHECK(c.v["/actions/main/in/Up"].digital && !c.v["/actions/main/in/Right"].digital);

  // trigger: analog pull, click threshold from parameters, hysteresis to 0.85 default deactivate... below
  in.v[1][SVR_IN_TRIGGER_VALUE] = 0.65f;
  c = run(m, in);
  CHECK(near(c.v["/actions/main/in/Fire"].v[0], 0.65f) && c.v["/actions/main/in/Fire"].digital);
  CHECK(c.v["/actions/main/in/FireTouch"].digital);  // touch derived from value when the device has no sensor

  // inactive set is not evaluated
  in.v[1][SVR_IN_B_CLICK] = 1;
  CHECK(!run(m, in).v.count("/actions/other/in/B"));
  CHECK(run(m, in, {"/actions/main", "/actions/other"}).v["/actions/other/in/B"].digital);
}

// A Unity SteamVR plugin title's files (tests/data/vrchat: the shape of VRChat's manifest and Touch bindings):
// clicks placed on the analog travel with string thresholds, the same action on both hands, chords, action
// sets restricted to one hand.
static void test_title_bindings(const std::string &dir) {
  struct Hit {
    bool seen = false, digital = false;
    float v[2] = {};
  };
  typedef std::map<std::string, Hit> Hits;  // "<action>@<hand>"
  auto run_sets = [](const Manifest &m, const InputSnapshot &in, const std::vector<ActiveSet> &sets) {
    Hits c;
    evaluate(m, sets, in, 0, [&](const std::string &a, int hand, const ActionValue &v) {
      Hit &h = c[a + (hand ? "@R" : "@L")];
      h.seen = true, h.digital = h.digital || v.digital;
      for (int i = 0; i < 2; i++)
        if (fabsf(v.v[i]) > fabsf(h.v[i])) h.v[i] = v.v[i];
    });
    return c;
  };
  const std::string G = "/actions/global/in/", O = "/actions/one_hand/in/";
  const std::vector<ActiveSet> global = {{"/actions/global", 3}};

  Manifest m;
  std::string err;
  CHECK(m.load(dir + "/actions.json", "oculus_touch", &err) && err.empty());
  CHECK(m.binding_controller == "oculus_touch" && m.actions.size() == 20);
  CHECK(m.actions[0].name == "/actions/Global/in/Pose");  // names keep the manifest's case
  CHECK(m.poses.size() == 2 && m.haptics.size() == 2 && m.skeletons.size() == 2 && m.chords.size() == 1);
  CHECK(m.chords[0].inputs.size() == 4 && m.chords[0].output == G + "safe_mode");
  for (auto &b : m.bindings) CHECK(b.output.find_first_of("ABCDEFGHIJKLMNOPQRSTUVWXYZ") == std::string::npos);

  InputSnapshot in;
  Hits c = run_sets(m, in, global);
  // bound and in an active set: reported (so the action is active) with a zero value, per hand
  CHECK(c[G + "interact@L"].seen && c[G + "interact@R"].seen && !c[G + "interact@R"].digital);
  CHECK(c[G + "safe_mode@L"].seen && !c[G + "safe_mode@L"].digital);
  CHECK(!c.count(O + "use@R"));  // its set is not active
  CHECK(run_sets(m, in, {}).empty());  // no active set: nothing

  // Interact: button mode on the trigger, click at 0.7, release below 0.55 (thresholds are JSON strings)
  in.v[1][SVR_IN_TRIGGER_VALUE] = 0.6f;
  CHECK(!run_sets(m, in, global)[G + "interact@R"].digital);
  in.v[1][SVR_IN_TRIGGER_VALUE] = 0.75f;
  c = run_sets(m, in, global);
  CHECK(c[G + "interact@R"].digital && !c[G + "interact@L"].digital);
  CHECK(near(c[G + "trigger_axis@R"].v[0], 0.75f) && c[G + "trigger_axis@L"].v[0] == 0);
  in.v[1][SVR_IN_TRIGGER_VALUE] = 0.6f;
  CHECK(run_sets(m, in, global)[G + "interact@R"].digital);  // held by the hysteresis
  in.v[1][SVR_IN_TRIGGER_VALUE] = 0.5f;
  CHECK(!run_sets(m, in, global)[G + "interact@R"].digital);
  // Grab on Touch: button mode on the grip value, 0.7
  in.v[0][SVR_IN_SQUEEZE_VALUE] = 0.8f;
  c = run_sets(m, in, global);
  CHECK(c[G + "grab@L"].digital && !c[G + "grab@R"].digital && near(c[G + "grip_axis@L"].v[0], 0.8f));
  // a click without thresholds keeps the switch (or full travel)
  in.v[0][SVR_IN_TRIGGER_VALUE] = 0.8f;
  CHECK(!run_sets(m, in, {{"/actions/menu", 3}})["/actions/menu/in/select@L"].digital);
  in.v[0][SVR_IN_TRIGGER_CLICK] = 1;
  CHECK(run_sets(m, in, {{"/actions/menu", 3}})["/actions/menu/in/select@L"].digital);
  in.v[0][SVR_IN_TRIGGER_CLICK] = 0, in.v[0][SVR_IN_TRIGGER_VALUE] = 0;

  // a set restricted to the right hand: only that hand's sources; the other set covers the left
  in.v[0][SVR_IN_TRIGGER_VALUE] = 0.3f, in.v[1][SVR_IN_TRIGGER_VALUE] = 0.3f;
  c = run_sets(m, in, {{"/actions/one_hand", 2}, {"/actions/global", 1}});
  CHECK(c[O + "use@R"].digital && !c.count(O + "use@L"));  // 0.25 threshold
  CHECK(c.count(G + "interact@L") && !c.count(G + "interact@R"));
  CHECK(near(c[O + "aim_axis@R"].v[0], 0.3f));

  // sticks, face buttons (left Y / right B share an action), touch sensors
  in = InputSnapshot{};
  in.v[0][SVR_IN_THUMBSTICK_X] = 0.5f, in.v[0][SVR_IN_THUMBSTICK_Y] = -0.5f, in.v[1][SVR_IN_THUMBSTICK_X] = -1;
  in.v[1][SVR_IN_A_CLICK] = 1, in.v[0][SVR_IN_B_TOUCH] = 1, in.v[1][SVR_IN_THUMBSTICK_CLICK] = 1;
  c = run_sets(m, in, global);
  CHECK(near(c[G + "move@L"].v[0], 0.5f) && near(c[G + "move@L"].v[1], -0.5f) && near(c[G + "rotate@R"].v[0], -1));
  CHECK(c[G + "jump@R"].digital && !c[G + "menu@L"].digital && !c[G + "menu@R"].digital);
  CHECK(c[G + "gesture_activator_thumb@L"].digital && !c[G + "gesture_activator_thumb@R"].digital);
  CHECK(c[G + "stick_click@R"].digital && !c[G + "stick_click@L"].digital);

  // chord: both triggers and both upper face buttons
  in = InputSnapshot{};
  in.v[0][SVR_IN_TRIGGER_VALUE] = in.v[1][SVR_IN_TRIGGER_VALUE] = 1;
  in.v[0][SVR_IN_B_CLICK] = 1;
  CHECK(!run_sets(m, in, global)[G + "safe_mode@L"].digital);
  in.v[1][SVR_IN_B_CLICK] = 1;
  CHECK(run_sets(m, in, global)[G + "safe_mode@L"].digital);
  CHECK(!run_sets(m, in, {{"/actions/global", 1}}).count(G + "safe_mode@L"));  // needs its set on both hands

  // Index: the same manifest picks the knuckles file; Grab is the grab mode there
  Manifest k;
  CHECK(k.load(dir + "/actions.json", "knuckles", &err) && k.binding_controller == "knuckles");
  in = InputSnapshot{};
  in.v[1][SVR_IN_SQUEEZE_FORCE] = 0.8f, in.v[0][SVR_IN_THUMBSTICK_X] = 0.25f;
  c = run_sets(k, in, global);
  CHECK(c[G + "grab@R"].digital && !c[G + "grab@L"].digital && near(c[G + "move@L"].v[0], 0.25f));
  // a controller type without a file of its own falls back to Touch; a listed file that is missing leaves the
  // actions unbound but the manifest loaded
  Manifest f;
  CHECK(f.load(dir + "/actions.json", "some_new_controller", &err) && f.binding_controller == "oculus_touch");
  CHECK(f.load(dir + "/actions.json", "vive_controller", &err) && f.actions.size() == 20 && f.bindings.empty() && !err.empty());
}

static void test_math() {
  svr_pose p{};
  p.orientation[3] = 1;
  p.ang_vel[1] = 1.0f;  // 1 rad/s about +y
  p.lin_vel[0] = 2.0f;
  p.flags = SVR_POSE_VALID | SVR_POSE_VEL;
  svr_pose q = extrapolate(p, 0.5f);
  CHECK(near(q.position[0], 1.0f));
  CHECK(near(q.orientation[1], sinf(0.25f)) && near(q.orientation[3], cosf(0.25f)));
  vr::HmdMatrix34_t m = to_matrix34(q.orientation, q.position);
  CHECK(near(atan2f(m.m[0][2], m.m[2][2]), 0.5f));
  svr_pose back = extrapolate(p, -0.5f);  // into the past: rotates the other way
  CHECK(near(back.position[0], -1.0f) && near(back.orientation[1], -sinf(0.25f)));
  svr_pose still = p;
  still.flags = SVR_POSE_VALID;
  CHECK(near(extrapolate(still, 1.0f).position[0], 0));  // no velocity flag: no motion
  // rotation of a vector: 90 degrees about y maps +x to -z
  Quat r{0, sinf((float)M_PI / 4), 0, cosf((float)M_PI / 4)};
  float v[3] = {1, 0, 0}, o[3];
  qrot(r, v, o);
  CHECK(near(o[0], 0) && near(o[2], -1));
  vr::HmdMatrix44_t pm = projection(-1, 1, -1, 1, 0.1f, 100);
  CHECK(near(pm.m[0][0], 1) && near(pm.m[1][1], 1) && near(pm.m[3][2], -1));
  // GetProjectionRaw -> GetProjectionMatrix with a Quest 3-like asymmetric FOV (up 0.87, down -0.91 rad): the FOV's
  // edges must land on the NDC edges, or the game renders a frustum that is not the one the headset displays
  const float fov[4] = {-0.96f, 0.79f, 0.87f, -0.91f};
  float l, r2, t, b;
  raw_tangents(fov, &l, &r2, &t, &b);
  CHECK(t < 0 && b > 0 && l < 0 && r2 > 0);  // SteamVR's signs: top and left negative
  vr::HmdMatrix44_t qm = projection(l, r2, t, b, 0.1f, 100);
  auto ndc = [&](float x, float y, int row) {  // view-space point at z = -1 (y up, -z forward)
    float v[4] = {x, y, -1, 1}, c[4] = {};
    for (int i = 0; i < 4; i++)
      for (int k = 0; k < 4; k++) c[i] += qm.m[i][k] * v[k];
    return c[row] / c[3];
  };
  CHECK(near(ndc(0, tanf(fov[2]), 1), 1));    // up edge -> top of the image
  CHECK(near(ndc(0, tanf(fov[3]), 1), -1));   // down edge -> bottom
  CHECK(near(ndc(tanf(fov[0]), 0, 0), -1));   // left edge
  CHECK(near(ndc(tanf(fov[1]), 0, 0), 1));    // right edge
  float d = 0;
  for (int i = 0; i < 4; i++) d += qm.m[2][i] * (i == 2 ? -0.1f : i == 3 ? 1.f : 0.f);
  CHECK(near(d / 0.1f, 0));  // D3D depth: near plane -> 0
}

static float dist(const vr::VRBoneTransform_t &a, const vr::VRBoneTransform_t &b) {
  float d = 0;
  for (int i = 0; i < 3; i++) d += (a.position.v[i] - b.position.v[i]) * (a.position.v[i] - b.position.v[i]);
  return sqrtf(d);
}

static void test_skeleton() {
  // hierarchy: 31 bones, one root, parents first, the documented order
  int roots = 0;
  for (int i = 0; i < kHandBoneCount; i++) {
    roots += hand_bone_parent(i) < 0;
    CHECK(hand_bone_parent(i) < i);
    CHECK(hand_bone_name(0, i) && hand_bone_name(1, i));
  }
  CHECK(kHandBoneCount == 31 && roots == 1 && hand_bone_parent(kBoneWrist) == kBoneRoot);
  CHECK(hand_bone_parent(kBoneIndex0) == kBoneWrist && hand_bone_parent(kBoneIndex4) == kBoneIndex3);
  CHECK(hand_bone_parent(kBoneAuxPinky) == kBoneRoot && kBoneAuxThumb == 26 && kBonePinky0 == 21);
  CHECK(!strcmp(hand_bone_name(0, kBoneWrist), "wrist_l") && !strcmp(hand_bone_name(1, kBoneIndex4), "finger_index_r_end"));
  CHECK(!hand_bone_name(0, kHandBoneCount) && hand_bone_parent(99) == -1);

  const float open[5] = {0, 0, 0, 0, 0}, fist[5] = {1, 1, 1, 1, 1}, splay0[5] = {0, 0, 0, 0, 0};
  for (int hand = 0; hand < 2; hand++) {
    vr::VRBoneTransform_t o[kHandBoneCount], f[kHandBoneCount], om[kHandBoneCount], fm[kHandBoneCount];
    hand_pose(hand, open, splay0, o);
    hand_pose(hand, fist, splay0, f);
    hand_to_model_space(o, om);
    hand_to_model_space(f, fm);
    for (int i = 0; i < kHandBoneCount; i++) {
      const vr::HmdQuaternionf_t &q = f[i].orientation;
      CHECK(near(q.w * q.w + q.x * q.x + q.y * q.y + q.z * q.z, 1, 1e-4f));
      CHECK(near(f[i].position.v[3], 1));
      // bones do not stretch: the parent-space offset has the same length open and closed
      if (i < kBoneAuxThumb) CHECK(near(dist(o[i], o[kBoneRoot]), dist(f[i], f[kBoneRoot]), 1e-5f));
    }
    CHECK(near(o[kBoneRoot].orientation.w, 1) && near(dist(o[kBoneRoot], om[kBoneRoot]), 0));
    CHECK(near(dist(om[kBoneWrist], om[kBoneRoot]), 0.1721f, 1e-3f));  // wrist sits behind the controller origin
    // proximal bone lengths of the model (index 73 mm, middle 91 mm)
    CHECK(near(dist(om[kBoneIndex1], om[kBoneIndex2]), 0.045f, 1e-4f) && near(dist(om[kBoneMiddle0], om[kBoneMiddle1]), 0.091f, 1e-4f));
    for (int d = 0; d < 5; d++) {
      int tip = d == 0 ? kBoneThumb3 : kBoneIndex4 + (d - 1) * 5;
      int knuckle = d == 0 ? kBoneThumb2 : kBoneIndex3 + (d - 1) * 5;
      // closing the hand brings every fingertip towards the wrist; an open finger is nearly straight
      CHECK(dist(fm[tip], fm[kBoneWrist]) < dist(om[tip], om[kBoneWrist]) - 0.02f);
      if (d) CHECK(dist(om[tip], om[kBoneWrist]) > 0.15f && dist(fm[tip], fm[kBoneWrist]) < 0.11f);
      // aux bone = the last knuckle in root space, in both spaces
      CHECK(near(dist(f[kBoneAuxThumb + d], fm[knuckle]), 0) && near(dist(fm[kBoneAuxThumb + d], fm[knuckle]), 0));
      CHECK(near(f[kBoneAuxThumb + d].orientation.w, fm[knuckle].orientation.w));
    }
    // fingers fan out in order: index tip next to middle, pinky furthest from index
    CHECK(dist(om[kBoneIndex4], om[kBoneMiddle4]) < dist(om[kBoneIndex4], om[kBoneRing4]) &&
          dist(om[kBoneIndex4], om[kBoneRing4]) < dist(om[kBoneIndex4], om[kBonePinky4]));
    // curl is monotonic
    float prev = 1e9f;
    for (int step = 0; step <= 10; step++) {
      float c[5] = {0, step / 10.0f, 0, 0, 0};
      vr::VRBoneTransform_t t[kHandBoneCount];
      hand_pose(hand, c, splay0, t);
      hand_to_model_space(t, t);
      float d = dist(t[kBoneIndex4], t[kBoneWrist]);
      CHECK(d < prev);
      prev = d;
      CHECK(near(dist(t[kBoneMiddle4], om[kBoneMiddle4]), 0, 1e-6f));  // other fingers stay
    }
    // splay moves the index tip sideways without changing its distance to its knuckle
    float sp[5] = {0, 1, 0, 0, 0};
    vr::VRBoneTransform_t s[kHandBoneCount];
    hand_pose(hand, open, sp, s);
    hand_to_model_space(s, s);
    CHECK(dist(s[kBoneIndex4], om[kBoneIndex4]) > 0.02f && near(dist(s[kBoneIndex4], s[kBoneIndex1]), dist(om[kBoneIndex4], om[kBoneIndex1]), 1e-5f));

    // motion ranges and reference poses
    float lim[5], full[5];
    hand_limit_curls(vr::VRSkeletalMotionRange_WithController, fist, lim);
    hand_limit_curls(vr::VRSkeletalMotionRange_WithoutController, fist, full);
    CHECK(lim[1] < full[1] && near(full[1], 1) && lim[1] > 0.5f);
    const float wild[5] = {-1, 2, 0.5f, 0, 1};
    hand_limit_curls(vr::VRSkeletalMotionRange_WithoutController, wild, full);
    CHECK(near(full[0], 0) && near(full[1], 1) && near(full[2], 0.5f));
    vr::VRBoneTransform_t ref[kHandBoneCount], grip[kHandBoneCount];
    hand_reference_pose(hand, vr::VRSkeletalReferencePose_Fist, ref);
    CHECK(near(dist(ref[kBoneAuxIndex], f[kBoneAuxIndex]), 0));
    hand_reference_pose(hand, vr::VRSkeletalReferencePose_OpenHand, ref);
    CHECK(near(dist(ref[kBoneAuxIndex], o[kBoneAuxIndex]), 0));
    hand_reference_pose(hand, vr::VRSkeletalReferencePose_GripLimit, grip);
    hand_to_model_space(grip, grip);
    float dg = dist(grip[kBoneIndex4], grip[kBoneWrist]);
    CHECK(dg < dist(om[kBoneIndex4], om[kBoneWrist]) && dg > dist(fm[kBoneIndex4], fm[kBoneWrist]));
  }
  // the right hand is the mirror image of the left (x -> -x in model space)
  vr::VRBoneTransform_t l[kHandBoneCount], r[kHandBoneCount];
  const float some[5] = {0.3f, 0.8f, 0.5f, 0.2f, 1.0f}, sp[5] = {0.5f, -0.5f, 0, 0.3f, 1};
  hand_pose(0, some, sp, l);
  hand_pose(1, some, sp, r);
  hand_to_model_space(l, l);
  hand_to_model_space(r, r);
  for (int i = 0; i < kHandBoneCount; i++)
    CHECK(near(l[i].position.v[0], -r[i].position.v[0], 1e-5f) && near(l[i].position.v[1], r[i].position.v[1], 1e-5f) &&
          near(l[i].position.v[2], r[i].position.v[2], 1e-5f));
}

static void test_overlay() {
  vr::IVROverlay *ov = (vr::IVROverlay *)overlay_iface();
  vr::VROverlayHandle_t h = 0, h2 = 0, thumb = 0, found = 0;
  CHECK(ov->FindOverlay("test.a", &found) == vr::VROverlayError_UnknownOverlay && found == vr::k_ulOverlayHandleInvalid);
  CHECK(ov->CreateOverlay("test.a", "Overlay A", &h) == vr::VROverlayError_None && h != vr::k_ulOverlayHandleInvalid);
  CHECK(ov->CreateOverlay("test.a", "again", &h2) == vr::VROverlayError_KeyInUse && h2 == vr::k_ulOverlayHandleInvalid);
  CHECK(ov->CreateOverlay(std::string(200, 'k').c_str(), "x", &h2) == vr::VROverlayError_KeyTooLong);
  CHECK(ov->CreateOverlay("test.n", std::string(200, 'n').c_str(), &h2) == vr::VROverlayError_NameTooLong);
  CHECK(ov->CreateOverlay(nullptr, "x", &h2) == vr::VROverlayError_InvalidParameter);
  CHECK(ov->FindOverlay("test.a", &found) == vr::VROverlayError_None && found == h);
  char buf[vr::k_unVROverlayMaxKeyLength];
  vr::EVROverlayError e = vr::VROverlayError_RequestFailed;
  CHECK(ov->GetOverlayKey(h, buf, sizeof(buf), &e) == 7 && e == vr::VROverlayError_None && !strcmp(buf, "test.a"));
  CHECK(ov->GetOverlayName(h, buf, 4, &e) == 10 && e == vr::VROverlayError_ArrayTooSmall);
  CHECK(ov->SetOverlayName(h, "Renamed") == vr::VROverlayError_None);
  CHECK(ov->GetOverlayName(h, buf, sizeof(buf), &e) == 8 && !strcmp(buf, "Renamed"));
  CHECK(ov->GetOverlayKey(h + 100, buf, sizeof(buf), &e) == 0 && e == vr::VROverlayError_InvalidHandle);

  // SteamVR's defaults, then every property reads back
  float f = 0, r = 0, g = 0, b = 0;
  bool flag = true;
  uint32_t u = 99;
  CHECK(ov->GetOverlayWidthInMeters(h, &f) == vr::VROverlayError_None && near(f, 1));
  CHECK(ov->GetOverlayAlpha(h, &f) == vr::VROverlayError_None && near(f, 1));
  CHECK(ov->GetOverlayColor(h, &r, &g, &b) == vr::VROverlayError_None && near(r, 1) && near(g, 1) && near(b, 1));
  CHECK(!ov->IsOverlayVisible(h) && ov->GetOverlayFlags(h, &u) == vr::VROverlayError_None && u == 0);
  CHECK(ov->SetOverlayWidthInMeters(h, 2.5f) == vr::VROverlayError_None && ov->GetOverlayWidthInMeters(h, &f) == vr::VROverlayError_None && near(f, 2.5f));
  CHECK(ov->SetOverlayAlpha(h, 0.5f) == vr::VROverlayError_None && ov->GetOverlayAlpha(h, &f) == vr::VROverlayError_None && near(f, 0.5f));
  CHECK(ov->SetOverlayColor(h, 0.1f, 0.2f, 0.3f) == vr::VROverlayError_None && ov->GetOverlayColor(h, &r, &g, &b) == vr::VROverlayError_None && near(g, 0.2f));
  CHECK(ov->SetOverlaySortOrder(h, 7) == vr::VROverlayError_None && ov->GetOverlaySortOrder(h, &u) == vr::VROverlayError_None && u == 7);
  CHECK(ov->SetOverlayCurvature(h, 0.25f) == vr::VROverlayError_None && ov->GetOverlayCurvature(h, &f) == vr::VROverlayError_None && near(f, 0.25f));
  CHECK(ov->SetOverlayTexelAspect(h, 2) == vr::VROverlayError_None && ov->GetOverlayTexelAspect(h, &f) == vr::VROverlayError_None && near(f, 2));
  CHECK(ov->SetOverlayFlag(h, vr::VROverlayFlags_SortWithNonSceneOverlays, true) == vr::VROverlayError_None);
  CHECK(ov->SetOverlayFlag(h, vr::VROverlayFlags_NoDashboardTab, true) == vr::VROverlayError_None);
  CHECK(ov->SetOverlayFlag(h, vr::VROverlayFlags_NoDashboardTab, false) == vr::VROverlayError_None);
  CHECK(ov->GetOverlayFlag(h, vr::VROverlayFlags_SortWithNonSceneOverlays, &flag) == vr::VROverlayError_None && flag);
  CHECK(ov->GetOverlayFlag(h, vr::VROverlayFlags_NoDashboardTab, &flag) == vr::VROverlayError_None && !flag);
  CHECK(ov->GetOverlayFlags(h, &u) == vr::VROverlayError_None && u == vr::VROverlayFlags_SortWithNonSceneOverlays);
  vr::VRTextureBounds_t tb{0.1f, 0.2f, 0.9f, 0.8f}, tb2{};
  CHECK(ov->SetOverlayTextureBounds(h, &tb) == vr::VROverlayError_None && ov->GetOverlayTextureBounds(h, &tb2) == vr::VROverlayError_None && near(tb2.vMax, 0.8f));
  vr::EColorSpace cs = vr::ColorSpace_Auto;
  CHECK(ov->SetOverlayTextureColorSpace(h, vr::ColorSpace_Linear) == vr::VROverlayError_None && ov->GetOverlayTextureColorSpace(h, &cs) == vr::VROverlayError_None && cs == vr::ColorSpace_Linear);
  vr::VROverlayInputMethod im = vr::VROverlayInputMethod_Mouse;
  CHECK(ov->GetOverlayInputMethod(h, &im) == vr::VROverlayError_None && im == vr::VROverlayInputMethod_None);
  vr::HmdVector2_t ms{{640, 480}}, ms2{};
  CHECK(ov->SetOverlayMouseScale(h, &ms) == vr::VROverlayError_None && ov->GetOverlayMouseScale(h, &ms2) == vr::VROverlayError_None && near(ms2.v[1], 480));
  CHECK(ov->SetOverlayAlpha(h + 100, 1) == vr::VROverlayError_InvalidHandle && ov->GetOverlayAlpha(h, nullptr) == vr::VROverlayError_InvalidParameter);

  // transforms: the type follows the last setter, getters of another type refuse
  vr::VROverlayTransformType tt = vr::VROverlayTransform_Invalid;
  vr::ETrackingUniverseOrigin org = vr::TrackingUniverseSeated;
  vr::HmdMatrix34_t m = identity34(), m2{};
  m.m[0][3] = 1, m.m[1][3] = 2, m.m[2][3] = -3;
  CHECK(ov->GetOverlayTransformType(h, &tt) == vr::VROverlayError_None && tt == vr::VROverlayTransform_Absolute);
  CHECK(ov->SetOverlayTransformAbsolute(h, vr::TrackingUniverseStanding, &m) == vr::VROverlayError_None);
  CHECK(ov->GetOverlayTransformAbsolute(h, &org, &m2) == vr::VROverlayError_None && org == vr::TrackingUniverseStanding && near(m2.m[2][3], -3));
  vr::TrackedDeviceIndex_t dev = 0;
  CHECK(ov->GetOverlayTransformTrackedDeviceRelative(h, &dev, &m2) == vr::VROverlayError_WrongTransformType);
  CHECK(ov->SetOverlayTransformTrackedDeviceRelative(h, 1, &m) == vr::VROverlayError_None);
  CHECK(ov->SetOverlayTransformTrackedDeviceRelative(h, 1000, &m) == vr::VROverlayError_InvalidTrackedDevice);
  CHECK(ov->GetOverlayTransformTrackedDeviceRelative(h, &dev, &m2) == vr::VROverlayError_None && dev == 1 && near(m2.m[1][3], 2));
  CHECK(ov->GetOverlayTransformType(h, &tt) == vr::VROverlayError_None && tt == vr::VROverlayTransform_TrackedDeviceRelative);
  CHECK(ov->GetOverlayTransformAbsolute(h, &org, &m2) == vr::VROverlayError_WrongTransformType);
  CHECK(ov->SetOverlayTransformTrackedDeviceComponent(h, 2, "tip") == vr::VROverlayError_None);
  CHECK(ov->GetOverlayTransformTrackedDeviceComponent(h, &dev, buf, 2) == vr::VROverlayError_ArrayTooSmall);
  CHECK(ov->GetOverlayTransformTrackedDeviceComponent(h, &dev, buf, sizeof(buf)) == vr::VROverlayError_None && dev == 2 && !strcmp(buf, "tip"));

  // visibility and image: accepted, size remembered, nothing is composited
  CHECK(ov->ShowOverlay(h) == vr::VROverlayError_None && ov->IsOverlayVisible(h));
  CHECK(ov->HideOverlay(h) == vr::VROverlayError_None && !ov->IsOverlayVisible(h));
  CHECK(ov->ShowOverlay(h + 100) == vr::VROverlayError_InvalidHandle && !ov->IsOverlayVisible(h + 100));
  uint32_t pixels[4 * 2] = {}, w = 0, ht = 0;
  CHECK(ov->SetOverlayRaw(h, pixels, 4, 2, 4) == vr::VROverlayError_None);
  CHECK(ov->GetOverlayTextureSize(h, &w, &ht) == vr::VROverlayError_None && w == 4 && ht == 2);
  CHECK(ov->SetOverlayRaw(h, pixels, 4, 2, 3) == vr::VROverlayError_InvalidParameter);
  int fake_texture = 0;
  vr::Texture_t tex{&fake_texture, vr::TextureType_DirectX, vr::ColorSpace_Auto}, none{nullptr, vr::TextureType_DirectX, vr::ColorSpace_Auto};
  CHECK(ov->SetOverlayTexture(h, &tex) == vr::VROverlayError_None && ov->SetOverlayTexture(h, &none) == vr::VROverlayError_InvalidTexture);
  CHECK(ov->SetOverlayFromFile(h, "/nonexistent/overlay.png") == vr::VROverlayError_UnableToLoadFile);
  CHECK(ov->ClearOverlayTexture(h) == vr::VROverlayError_None && ov->GetOverlayTextureSize(h, &w, &ht) == vr::VROverlayError_None && w == 0);
  // coordinates on a 2 m wide quad with a 200x100 image: the right edge centre is 1 m along the quad's x axis
  CHECK(ov->SetOverlayTransformAbsolute(h, vr::TrackingUniverseStanding, &m) == vr::VROverlayError_None);
  CHECK(ov->SetOverlayWidthInMeters(h, 2) == vr::VROverlayError_None && ov->SetOverlayTexelAspect(h, 1) == vr::VROverlayError_None);
  CHECK(ov->SetOverlayRaw(h, pixels, 200, 100, 4) == vr::VROverlayError_None);
  CHECK(ov->GetTransformForOverlayCoordinates(h, vr::TrackingUniverseStanding, vr::HmdVector2_t{{200, 50}}, &m2) == vr::VROverlayError_None &&
        near(m2.m[0][3], 2) && near(m2.m[1][3], 2) && near(m2.m[2][3], -3));
  CHECK(ov->GetTransformForOverlayCoordinates(h, vr::TrackingUniverseStanding, vr::HmdVector2_t{{100, 100}}, &m2) == vr::VROverlayError_None &&
        near(m2.m[0][3], 1) && near(m2.m[1][3], 2.5f));

  // no dashboard, no input, no keyboard
  vr::VREvent_t ev;
  CHECK(!ov->PollNextOverlayEvent(h, &ev, sizeof(ev)) && !ov->IsDashboardVisible() && !ov->IsHoverTargetOverlay(h));
  CHECK(ov->ShowKeyboard(vr::k_EGamepadTextInputModeNormal, vr::k_EGamepadTextInputLineModeSingleLine, 0, "d", 16, "", 0) == vr::VROverlayError_RequestFailed);
  CHECK(ov->GetPrimaryDashboardDevice() == vr::k_unTrackedDeviceIndexInvalid && ov->WaitFrameSync(10) == vr::VROverlayError_None);
  CHECK(!strcmp(ov->GetOverlayErrorNameFromEnum(vr::VROverlayError_KeyInUse), "VROverlayError_KeyInUse"));

  // dashboard overlay: main + thumbnail; the thumbnail goes with its overlay and cannot be destroyed alone
  CHECK(ov->CreateDashboardOverlay("test.dash", "Dash", &h2, &thumb) == vr::VROverlayError_None && h2 != thumb && thumb != vr::k_ulOverlayHandleInvalid);
  CHECK(ov->GetOverlayTransformType(h2, &tt) == vr::VROverlayError_None && tt == vr::VROverlayTransform_DashboardTab);
  CHECK(ov->GetOverlayTransformType(thumb, &tt) == vr::VROverlayError_None && tt == vr::VROverlayTransform_DashboardThumb);
  CHECK(ov->ShowOverlay(h2) == vr::VROverlayError_None && !ov->IsOverlayVisible(h2) && !ov->IsActiveDashboardOverlay(h2));
  CHECK(ov->SetDashboardOverlaySceneProcess(h2, 42) == vr::VROverlayError_None && ov->GetDashboardOverlaySceneProcess(h2, &u) == vr::VROverlayError_None && u == 42);
  CHECK(ov->DestroyOverlay(thumb) == vr::VROverlayError_ThumbnailCantBeDestroyed);
  CHECK(ov->DestroyOverlay(h2) == vr::VROverlayError_None && ov->GetOverlayAlpha(thumb, &f) == vr::VROverlayError_InvalidHandle);
  CHECK(ov->DestroyOverlay(h) == vr::VROverlayError_None && ov->DestroyOverlay(h) == vr::VROverlayError_InvalidHandle);
  CHECK(ov->FindOverlay("test.a", &found) == vr::VROverlayError_UnknownOverlay);
  CHECK(ov->CreateOverlay("test.a", "back", &h) == vr::VROverlayError_None && ov->DestroyOverlay(h) == vr::VROverlayError_None);
}

// the tracked-device table: roles, slot claim/takeover/release, seqlocked reads, the reader's clock-free view
static void test_trackers() {
  CHECK(tracker_role_from_name("waist") == SVR_TRK_ROLE_WAIST);
  CHECK(tracker_role_from_name("TrackerRole_LeftFoot") == SVR_TRK_ROLE_LEFT_FOOT);
  CHECK(tracker_role_from_name("vive_tracker_right_elbow") == SVR_TRK_ROLE_RIGHT_ELBOW);
  CHECK(tracker_role_from_name("trackerrole_chest") == SVR_TRK_ROLE_CHEST);
  CHECK(tracker_role_from_name("vive_tracker") == SVR_TRK_ROLE_NONE && tracker_role_from_name(nullptr) == 0);
  for (uint32_t r = 1; r < SVR_TRK_ROLE_COUNT; r++) {
    CHECK(tracker_role_from_name(tracker_role_name(r)) == r);
    CHECK(tracker_role_from_name(tracker_role_setting(r)) == r);
  }
  char path[] = "/tmp/svr-trk-unitXXXXXX";
  int fd = mkstemp(path);
  CHECK(fd >= 0);
  close(fd);  // an empty file: the first opener initialises it
  TrackerTable w, r;
  CHECK(w.open(path, true) && r.open(path, false));
  if (!w.is_open() || !r.is_open()) return;
  CHECK(w.raw()->magic == SVR_TRK_MAGIC && r.raw()->size == sizeof(svr_trk_table));
  TrackerView v;
  int64_t t = 1000000000000LL;
  CHECK(v.refresh(r, t) == 0);

  svr_trk_device d{};
  strcpy(d.serial, "unit-a");
  d.role = SVR_TRK_ROLE_WAIST;
  int a = w.claim(d);
  CHECK(a == 0);
  svr_trk_device got;
  CHECK(r.read_device(a, &got) && !strcmp(got.serial, "unit-a") && got.device_class == 3 && got.role == SVR_TRK_ROLE_WAIST);
  // first sight is not a connection (a crashed source's slot never moves); the next write connects it
  CHECK(v.refresh(r, t) == 0 && v.dev[0].present && !v.dev[0].connected);
  svr_pose p{};
  p.orientation[3] = 1, p.position[1] = 1.0f, p.flags = SVR_POSE_VALID;
  w.update(a, p, 0);
  CHECK(v.refresh(r, t + 1000) == 1u && v.dev[0].connected && near(v.dev[0].d.pose.position[1], 1.0f));
  // stays connected while written, goes stale SVR_TRK_STALE_NS after the last change
  CHECK(v.refresh(r, t + SVR_TRK_STALE_NS / 2) == 0);
  CHECK(v.refresh(r, t + 1000 + SVR_TRK_STALE_NS) == 1u && !v.dev[0].connected);
  w.update(a, p, 0);
  CHECK(v.refresh(r, t + 2 * SVR_TRK_STALE_NS) == 1u && v.dev[0].connected);
  // a reserved slot is invisible; a takeover by serial keeps the slot and replaces the strings
  svr_trk_device b{};
  strcpy(b.serial, "unit-b");
  int bs = w.claim(b, false);
  CHECK(bs == 1 && !r.read_device(bs, &got));
  strcpy(b.controller_type, "vive_tracker_left_foot");
  CHECK(w.claim(b) == bs && r.read_device(bs, &got) && !strcmp(got.controller_type, "vive_tracker_left_foot"));
  // full table
  int n = 2;
  for (; n < SVR_TRK_MAX; n++) {
    svr_trk_device x{};
    snprintf(x.serial, sizeof x.serial, "unit-%d", n);
    CHECK(w.claim(x) == n);
  }
  svr_trk_device extra{};
  strcpy(extra.serial, "unit-extra");
  CHECK(w.claim(extra) == -1);
  svr_trk_device noserial{};
  CHECK(w.claim(noserial) == -1);
  // release: gone at once (no stale window)
  w.release(a);
  CHECK(!r.read_device(a, &got) && (v.refresh(r, t + 2 * SVR_TRK_STALE_NS + 1) & 1u) && !v.dev[0].present);
  CHECK(w.claim(extra) == 0);
  // mirror: written by the scene app, live only while its sequence moves
  svr_trk_mirror m{}, mo{};
  m.connected = 1, m.refresh_hz = 72;
  m.pose[SVR_DEV_HEAD].position[1] = 1.6f;
  CHECK(r.read_mirror(&mo) == 0);
  w.write_mirror(m);
  CHECK(r.read_mirror(&mo) != 0 && near(mo.pose[SVR_DEV_HEAD].position[1], 1.6f) && near(mo.refresh_hz, 72));
  CHECK(!v.mirror_live(r, t, &mo));  // first sight
  w.write_mirror(m);
  CHECK(v.mirror_live(r, t + 10, &mo) && !v.mirror_live(r, t + 10 + SVR_TRK_STALE_NS, &mo));

  // concurrent write_mirror must never expose dst.seq == 0 or tear fields
  {
    svr_trk_mirror init_m{};
    init_m.connected = 1;
    init_m.refresh_hz = 90.0f;
    init_m.pose[SVR_DEV_HEAD].position[1] = 1.5f;
    w.write_mirror(init_m);
    std::atomic<bool> stop_writer{false};
    std::thread writer([&] {
      for (int i = 0; i < 8000; i++) {
        svr_trk_mirror wm{};
        wm.connected = 1;
        bool odd = (i & 1) != 0;
        wm.refresh_hz = odd ? 120.0f : 90.0f;
        wm.pose[SVR_DEV_HEAD].position[1] = odd ? 2.0f : 1.5f;
        w.write_mirror(wm);
        if ((i & 15) == 0) std::this_thread::yield();
      }
      stop_writer.store(true, std::memory_order_release);
    });
    int raw_zero = 0, torn_reads = 0, ok_reads = 0;
    while (!stop_writer.load(std::memory_order_acquire) || ok_reads == 0) {
      if (__atomic_load_n(&r.raw()->mirror.seq, __ATOMIC_ACQUIRE) == 0) raw_zero++;
      svr_trk_mirror rm{};
      uint32_t seq = r.read_mirror(&rm);
      if (seq != 0) {
        ok_reads++;
        float want_y = near(rm.refresh_hz, 120.0f) ? 2.0f : 1.5f;
        if (!near(rm.pose[SVR_DEV_HEAD].position[1], want_y)) torn_reads++;
      }
    }
    writer.join();
    CHECK(ok_reads > 0 && raw_zero == 0 && torn_reads == 0);
  }

  // unchanged sequence skips copies cleanly while still tracking stale timeout and slot takeover
  {
    w.release(0);
    svr_trk_device d2{};
    strcpy(d2.serial, "unit-fast");
    strcpy(d2.model, "model-1");
    int s2 = w.claim(d2);
    CHECK(s2 == 0);
    int64_t t2 = t + 3 * SVR_TRK_STALE_NS;
    CHECK(v.refresh(r, t2) == 0 && v.dev[s2].present && !v.dev[s2].connected);
    svr_pose p2{};
    p2.orientation[3] = 1, p2.position[1] = 0.75f, p2.flags = SVR_POSE_VALID;
    w.update(s2, p2, t2);
    CHECK((v.refresh(r, t2 + 1000) & (1u << s2)) && v.dev[s2].connected && near(v.dev[s2].d.pose.position[1], 0.75f));
    // unchanged sequence stays connected before SVR_TRK_STALE_NS, then disconnects when stale
    CHECK(v.refresh(r, t2 + 2000) == 0 && v.dev[s2].connected);
    CHECK((v.refresh(r, t2 + 1000 + SVR_TRK_STALE_NS) & (1u << s2)) && !v.dev[s2].connected);
    // takeover with a new serial replaces strings and requires a fresh sequence bump to connect
    w.update(s2, p2, t2 + SVR_TRK_STALE_NS);
    CHECK((v.refresh(r, t2 + SVR_TRK_STALE_NS + 10) & (1u << s2)) && v.dev[s2].connected);
    svr_trk_device d3{};
    strcpy(d3.serial, "unit-takeover");
    strcpy(d3.model, "model-2");
    w.release(s2);
    int s3 = w.claim(d3);
    CHECK(s3 == s2);
    CHECK((v.refresh(r, t2 + SVR_TRK_STALE_NS + 20) & (1u << s3)) && !v.dev[s3].connected &&
          !strcmp(v.dev[s3].d.serial, "unit-takeover") && !strcmp(v.dev[s3].d.model, "model-2"));
  }

  // concurrent claim() across threads never assigns the same slot to two distinct serials
  {
    for (int i = 0; i < SVR_TRK_MAX; i++) w.release(i);
    std::vector<int> claimed(8, -1);
    std::vector<std::thread> ths;
    for (int i = 0; i < 8; i++) {
      ths.emplace_back([&, i] {
        svr_trk_device td{};
        snprintf(td.serial, sizeof td.serial, "conc-%d", i);
        claimed[i] = w.claim(td);
      });
    }
    for (auto &th : ths) th.join();
    bool unique = true;
    for (int i = 0; i < 8; i++) {
      if (claimed[i] < 0) unique = false;
      for (int j = i + 1; j < 8; j++)
        if (claimed[i] == claimed[j]) unique = false;
    }
    CHECK(unique);
    for (int s : claimed)
      if (s >= 0) w.release(s);
  }

  // an incompatible file is refused
  w.raw()->version = 99;
  TrackerTable bad;
  CHECK(!bad.open(path, false));
  unlink(path);
}

namespace {
class MockTransport : public Transport {
 public:
  std::atomic<int> hello_calls{0}, frame_calls{0}, submit_calls{0}, signal_only_calls{0}, haptic_calls{0};
  int64_t next_wake_offset_ns = 0;
  int pacer_pending_replies = 0;
  uint64_t next_frame_id = 1;
  float trigger_l = 0, trigger_r = 0, a_click_r = 0, b_click_l = 0, b_click_r = 0, stick_x_l = 0, stick_y_l = 0;
  bool submit_checked_runtime = false;
  bool signal_only_checked_runtime = false;
  bool haptic_checked_runtime = false;
  uint64_t last_submit_frame = 0;
  std::vector<svr_wmtvr_submit> submits;
  std::vector<svr_wmtvr_submit> signal_onlys;
  std::vector<svr_wmtvr_submit> *ext_signal_onlys = nullptr;
  int next_submit_err = 0;
  std::mutex block_m;
  std::condition_variable block_cv;
  bool block_next_frame = false;
  bool in_frame_call = false;
  bool unblock_frame = false;

  int call(const svr_hdr *req, svr_hdr *rep, uint32_t rep_cap) override {
    if (req->op == SVR_HELLO && rep_cap >= sizeof(svr_hello_rep)) {
      hello_calls++;
      svr_hello_rep r{};
      r.h = {SVR_HELLO, sizeof(r)};
      r.version = SVR_VERSION;
      r.connected = 1;
      r.eye_width = 1680;
      r.eye_height = 1760;
      r.refresh_hz = 90.0f;
      r.ipd_m = 0.064f;
      r.profile = SVR_PROFILE_TOUCH;
      for (int e = 0; e < 2; e++) {
        r.fov[e][0] = -0.8f;
        r.fov[e][1] = 0.8f;
        r.fov[e][2] = 0.8f;
        r.fov[e][3] = -0.8f;
      }
      snprintf(r.name, sizeof(r.name), "MockHMD");
      memcpy(rep, &r, sizeof(r));
      return 0;
    }
    if (req->op == SVR_FRAME && rep_cap >= sizeof(svr_frame_rep)) {
      {
        std::unique_lock<std::mutex> lk(block_m);
        if (block_next_frame) {
          block_next_frame = false;
          in_frame_call = true;
          block_cv.notify_all();
          block_cv.wait(lk, [&] { return unblock_frame; });
        }
      }
      frame_calls++;
      int64_t now = now_ns();
      svr_frame_rep r{};
      r.h = {SVR_FRAME, sizeof(r)};
      r.host_now = now;
      if (pacer_pending_replies > 0) {
        pacer_pending_replies--;
        r.frame_id = next_frame_id;
        r.flags = SVR_FRAME_PACER_LIVE;
        r.wake_up = now;
      } else {
        r.frame_id = next_frame_id++;
        r.flags = SVR_FRAME_PACER_LIVE | SVR_FRAME_FROM_PACER;
        r.wake_up = now + next_wake_offset_ns;
        next_wake_offset_ns = 0;
      }
      r.predicted_display = r.wake_up + 22222222LL;
      r.pose_time = r.predicted_display;
      r.refresh_hz = 90.0f;
      r.connected = 1;
      r.profile = SVR_PROFILE_TOUCH;
      r.ipd_m = 0.064f;
      for (int e = 0; e < 2; e++) {
        r.fov[e][0] = -0.8f;
        r.fov[e][1] = 0.8f;
        r.fov[e][2] = 0.8f;
        r.fov[e][3] = -0.8f;
      }
      for (int d = 0; d < SVR_DEV_COUNT; d++) {
        r.pose[d].orientation[3] = 1.0f;
        r.pose[d].flags = SVR_POSE_VALID | SVR_POSE_TRACKED | SVR_POSE_VEL;
      }
      r.pose[SVR_DEV_HEAD].position[1] = 1.7f;
      r.pose[SVR_DEV_HEAD].ang_vel[1] = 0.5f;
      r.pose[SVR_DEV_LEFT_GRIP].position[0] = -0.2f;
      r.pose[SVR_DEV_RIGHT_GRIP].position[0] = 0.2f;
      r.input[0][SVR_IN_TRIGGER_VALUE] = trigger_l;
      r.input[1][SVR_IN_TRIGGER_VALUE] = trigger_r;
      r.input[1][SVR_IN_A_CLICK] = a_click_r;
      r.input[0][SVR_IN_B_CLICK] = b_click_l;
      r.input[1][SVR_IN_B_CLICK] = b_click_r;
      r.input[0][SVR_IN_THUMBSTICK_X] = stick_x_l;
      r.input[0][SVR_IN_THUMBSTICK_Y] = stick_y_l;
      memcpy(rep, &r, sizeof(r));
      return 0;
    }
    if (req->op == SVR_HAPTIC && rep_cap >= sizeof(svr_ack)) {
      haptic_calls++;
      // Verify Runtime::m_ is not held across Transport::call (would deadlock if held).
      (void)Runtime::get().frame_id();
      haptic_checked_runtime = true;
      svr_ack a{{SVR_HAPTIC, sizeof(a)}, 0, 0};
      memcpy(rep, &a, sizeof(a));
      return 0;
    }
    return -EINVAL;
  }

  int submit(const svr_wmtvr_submit &info) override {
    submit_calls++;
    last_submit_frame = info.frame_id;
    submits.push_back(info);
    // Verify Runtime::m_ is not held across Transport::submit (would deadlock if held).
    if (Runtime::get().device_connected(kHmd)) submit_checked_runtime = Runtime::get().frame_id() == info.frame_id;
    int err = next_submit_err;
    next_submit_err = 0;
    return err;
  }

  int signal_only(const svr_wmtvr_submit &info) override {
    signal_only_calls++;
    signal_onlys.push_back(info);
    if (ext_signal_onlys) ext_signal_onlys->push_back(info);
    if (Runtime::get().device_connected(kHmd)) signal_only_checked_runtime = true;
    return 0;
  }

  const char *name() const override { return "mock"; }
};
}  // namespace

static void test_runtime_and_interfaces(const std::string &dir) {
  char trk_path[] = "/tmp/svr-rt-unitXXXXXX";
  int fd = mkstemp(trk_path);
  CHECK(fd >= 0);
  close(fd);
  const char *old_env = getenv("STEAMAC_VR_TRACKERS");
  std::string saved_env = old_env ? old_env : "";
  setenv("STEAMAC_VR_TRACKERS", trk_path, 1);

  Runtime &rt = Runtime::get();
  rt.shutdown();
  input_reset();

  auto mock_owned = std::make_unique<MockTransport>();
  MockTransport *mock = mock_owned.get();
  mock->next_wake_offset_ns = 3000000LL;  // 3 ms in future: triggers wake-up sleep + 2nd fetch

  CHECK(rt.init_with_transport(std::move(mock_owned), vr::VRApplication_Scene) == vr::VRInitError_None);
  CHECK(rt.ready() && mock->hello_calls == 1);

  auto *sys = (vr::IVRSystem *)system_iface();
  auto *comp = (vr::IVRCompositor *)compositor_iface();
  auto *in = (vr::IVRInput *)input_iface();
  CHECK(sys && comp && in);

  // 1. WaitGetPoses with future wake_up fetches twice, yet commits mirror ONCE
  vr::TrackedDevicePose_t render[vr::k_unMaxTrackedDeviceCount]{}, game[vr::k_unMaxTrackedDeviceCount]{};
  CHECK(comp->WaitGetPoses(render, vr::k_unMaxTrackedDeviceCount, game, vr::k_unMaxTrackedDeviceCount) ==
        vr::VRCompositorError_None);
  CHECK(mock->frame_calls == 2);
  CHECK(render[0].bDeviceIsConnected && render[0].bPoseIsValid && near(render[0].mDeviceToAbsoluteTracking.m[1][3], 1.7f));
  CHECK(render[1].bDeviceIsConnected && render[2].bDeviceIsConnected);
  CHECK(!render[3].bDeviceIsConnected && !render[3].bPoseIsValid);
  CHECK(!render[vr::k_unMaxTrackedDeviceCount - 1].bDeviceIsConnected);
  // game[0] is extrapolated 1 frame period (~11.1 ms) ahead at 0.5 rad/s yaw
  float ryaw = atan2f(render[0].mDeviceToAbsoluteTracking.m[0][2], render[0].mDeviceToAbsoluteTracking.m[2][2]);
  float gyaw = atan2f(game[0].mDeviceToAbsoluteTracking.m[0][2], game[0].mDeviceToAbsoluteTracking.m[2][2]);
  CHECK(near(gyaw - ryaw, 0.5f / 90.0f, 1e-3f));

  TrackerTable trk_reader;
  CHECK(trk_reader.open(trk_path, false));
  svr_trk_mirror mir{};
  uint32_t seq1 = trk_reader.read_mirror(&mir);
  CHECK(seq1 == 2 && mir.connected == 1);

  // 2. Pacer polling loop: 2 pending replies + 1 ready reply -> commits mirror ONCE
  mock->pacer_pending_replies = 2;
  int before_pacer_calls = mock->frame_calls;
  CHECK(comp->WaitGetPoses(render, vr::k_unMaxTrackedDeviceCount, nullptr, 0) == vr::VRCompositorError_None);
  CHECK(mock->frame_calls == before_pacer_calls + 3);
  uint32_t seq2 = trk_reader.read_mirror(&mir);
  CHECK(seq2 == seq1 + 2);

  // 3. Immediately following WaitGetPoses (<1 ms): GetDeviceToAbsoluteTrackingPose, GetControllerState,
  //    UpdateActionState must NOT trigger redundant SVR_FRAME IPCs; explicit rt.poll() still does.
  std::string manifest = dir + "/actions.json";
  CHECK(in->SetActionManifestPath(manifest.c_str()) == vr::VRInputError_None);
  vr::VRActionSetHandle_t global_set = 0, one_hand_set = 0;
  vr::VRActionHandle_t act_jump = 0, act_interact = 0, act_move = 0, act_pose = 0, act_haptic = 0, act_skel_l = 0,
                       act_use = 0, act_head = 0, act_safe = 0;
  vr::VRInputValueHandle_t h_left = 0, h_right = 0, h_foot = 0;
  in->GetActionSetHandle("/actions/global", &global_set);
  in->GetActionSetHandle("/actions/one_hand", &one_hand_set);
  in->GetActionHandle("/actions/global/in/jump", &act_jump);
  in->GetActionHandle("/actions/global/in/interact", &act_interact);
  in->GetActionHandle("/actions/global/in/move", &act_move);
  in->GetActionHandle("/actions/global/in/pose", &act_pose);
  in->GetActionHandle("/actions/global/out/haptic", &act_haptic);
  in->GetActionHandle("/actions/global/in/skeletonlefthand", &act_skel_l);
  in->GetActionHandle("/actions/one_hand/in/use", &act_use);
  in->GetActionHandle("/actions/global/in/headsetonhead", &act_head);
  in->GetActionHandle("/actions/global/in/safe_mode", &act_safe);
  in->GetInputSourceHandle("/user/hand/left", &h_left);
  in->GetInputSourceHandle("/user/hand/right", &h_right);
  in->GetInputSourceHandle("/user/foot/left", &h_foot);

  mock->trigger_r = 0.8f;
  mock->a_click_r = 1.0f;
  mock->stick_x_l = 0.5f;
  mock->stick_y_l = -0.5f;
  CHECK(comp->WaitGetPoses(render, vr::k_unMaxTrackedDeviceCount, nullptr, 0) == vr::VRCompositorError_None);
  int calls_after_wait = mock->frame_calls;
  vr::TrackedDevicePose_t abs0[vr::k_unMaxTrackedDeviceCount]{}, abs1[vr::k_unMaxTrackedDeviceCount]{};
  sys->GetDeviceToAbsoluteTrackingPose(vr::TrackingUniverseStanding, 0.0f, abs0, vr::k_unMaxTrackedDeviceCount);
  sys->GetDeviceToAbsoluteTrackingPose(vr::TrackingUniverseStanding, 0.1f, abs1, vr::k_unMaxTrackedDeviceCount);
  vr::VRControllerState_t cs{};
  CHECK(sys->GetControllerState(2, &cs, sizeof(cs)));
  vr::VRActiveActionSet_t as[2]{};
  as[0].ulActionSet = global_set;
  as[1].ulActionSet = one_hand_set;
  as[1].ulRestrictedToDevice = h_right;
  CHECK(in->UpdateActionState(as, sizeof(as[0]), 2) == vr::VRInputError_None);
  CHECK(mock->frame_calls == calls_after_wait);  // no redundant SVR_FRAME polls right after WaitGetPoses
  float y0 = atan2f(abs0[0].mDeviceToAbsoluteTracking.m[0][2], abs0[0].mDeviceToAbsoluteTracking.m[2][2]);
  float y1 = atan2f(abs1[0].mDeviceToAbsoluteTracking.m[0][2], abs1[0].mDeviceToAbsoluteTracking.m[2][2]);
  CHECK(near(y1 - y0, 0.05f, 1e-3f));
  CHECK((cs.ulButtonPressed & vr::ButtonMaskFromId(vr::k_EButton_A)) && near(cs.rAxis[1].x, 0.8f));

  // Verify compiled IVRInput evaluation + pose/skeleton action paths
  vr::InputDigitalActionData_t dj{}, di{}, du_r{}, du_l{};
  vr::InputAnalogActionData_t am{};
  vr::InputPoseActionData_t pl{}, pr{}, pf{}, pskel{}, pwrong{};
  vr::InputSkeletalActionData_t sk{};
  vr::VRSkeletalSummaryData_t ssum{};
  CHECK(in->GetDigitalActionData(act_jump, &dj, sizeof(dj), 0) == vr::VRInputError_None && dj.bActive && dj.bState &&
        dj.activeOrigin == h_right);
  CHECK(in->GetDigitalActionData(act_interact, &di, sizeof(di), h_right) == vr::VRInputError_None && di.bActive &&
        di.bState);
  CHECK(in->GetDigitalActionData(act_use, &du_r, sizeof(du_r), h_right) == vr::VRInputError_None && du_r.bActive &&
        du_r.bState);
  CHECK(in->GetDigitalActionData(act_use, &du_l, sizeof(du_l), h_left) == vr::VRInputError_None && !du_l.bActive);
  CHECK(in->GetAnalogActionData(act_move, &am, sizeof(am), 0) == vr::VRInputError_None && am.bActive &&
        near(am.x, 0.5f) && near(am.y, -0.5f));
  CHECK(in->GetPoseActionDataForNextFrame(act_pose, vr::TrackingUniverseStanding, &pl, sizeof(pl), h_left) ==
            vr::VRInputError_None &&
        pl.bActive && near(pl.pose.mDeviceToAbsoluteTracking.m[0][3], -0.2f));
  CHECK(in->GetPoseActionDataRelativeToNow(act_pose, vr::TrackingUniverseStanding, 0.0f, &pr, sizeof(pr), h_right) ==
            vr::VRInputError_None &&
        pr.bActive && near(pr.pose.mDeviceToAbsoluteTracking.m[0][3], 0.2f));
  CHECK(in->GetPoseActionDataForNextFrame(act_pose, vr::TrackingUniverseStanding, &pf, sizeof(pf), h_foot) ==
            vr::VRInputError_None &&
        !pf.bActive);
  CHECK(in->GetPoseActionDataForNextFrame(act_jump, vr::TrackingUniverseStanding, &pwrong, sizeof(pwrong), 0) ==
        vr::VRInputError_WrongType);
  CHECK(in->GetPoseActionDataForNextFrame(act_skel_l, vr::TrackingUniverseStanding, &pskel, sizeof(pskel), 0) ==
            vr::VRInputError_None &&
        pskel.bActive && near(pskel.pose.mDeviceToAbsoluteTracking.m[0][3], -0.2f));
  CHECK(in->GetSkeletalActionData(act_skel_l, &sk, sizeof(sk)) == vr::VRInputError_None && sk.bActive);
  CHECK(in->GetSkeletalSummaryData(act_skel_l, vr::VRSummaryType_FromDevice, &ssum) == vr::VRInputError_None);

  // CompiledHead & CompiledChord paths
  vr::InputDigitalActionData_t dhead{}, dsafe{};
  CHECK(in->GetDigitalActionData(act_head, &dhead, sizeof(dhead), 0) == vr::VRInputError_None && dhead.bActive &&
        dhead.bState);
  CHECK(in->GetDigitalActionData(act_safe, &dsafe, sizeof(dsafe), 0) == vr::VRInputError_None && dsafe.bActive &&
        !dsafe.bState);
  mock->trigger_l = 1.0f;
  mock->trigger_r = 1.0f;
  mock->b_click_l = 1.0f;
  mock->b_click_r = 1.0f;
  CHECK(rt.poll());
  CHECK(in->UpdateActionState(as, sizeof(as[0]), 2) == vr::VRInputError_None);
  CHECK(in->GetDigitalActionData(act_safe, &dsafe, sizeof(dsafe), 0) == vr::VRInputError_None && dsafe.bActive &&
        dsafe.bState);
  mock->trigger_l = 0;
  mock->b_click_l = 0;
  mock->b_click_r = 0;

  // Explicit rt.poll() still forces an immediate SVR_FRAME
  CHECK(rt.poll());
  CHECK(mock->frame_calls == calls_after_wait + 2);

  // 4. Submit & Haptic release Runtime::m_ before invoking transport IPC; copy-done propagation & signal_only
  svr_metal_texture mt[2]{};
  vr::Texture_t tex[2]{};
  for (int e = 0; e < 2; e++) {
    mt[e].magic = SVR_METAL_TEXTURE_MAGIC;
    mt[e].size = sizeof(mt[e]);
    mt[e].handle = 0x100 + (uint64_t)e;
    mt[e].width = 1680;
    mt[e].height = 1760;
    mt[e].dxgi_format = 28;
    mt[e].array_size = 1;
    mt[e].sample_count = 1;
    mt[e].signal_event = 0x900 + (uint64_t)e;
    mt[e].signal_value = 40 + (uint64_t)e;
    tex[e] = {&mt[e], vr::TextureType_Metal, vr::ColorSpace_Gamma};
  }
  CHECK(comp->Submit(vr::Eye_Left, &tex[0], nullptr, vr::Submit_Default) == vr::VRCompositorError_None);
  CHECK(comp->Submit(vr::Eye_Right, &tex[1], nullptr, vr::Submit_Default) == vr::VRCompositorError_None);
  CHECK(mock->submit_calls == 1 && mock->submit_checked_runtime);
  CHECK(mock->submits.back().flags == 0 && mock->submits.back().signal_event[0] == 0x900 &&
        mock->submits.back().signal_value[0] == 40 && mock->submits.back().signal_event[1] == 0x901 &&
        mock->submits.back().signal_value[1] == 41);

  // V1 svr_metal_texture (56 bytes, no signal_event/signal_value) remains accepted and zeroes signal fields
  {
    svr_metal_texture v1_left = mt[0], v1_right = mt[1];
    v1_left.size = SVR_METAL_TEXTURE_V1_SIZE;
    v1_right.size = SVR_METAL_TEXTURE_V1_SIZE;
    vr::Texture_t t1[2] = {{&v1_left, vr::TextureType_Metal, vr::ColorSpace_Gamma},
                           {&v1_right, vr::TextureType_Metal, vr::ColorSpace_Gamma}};
    CHECK(comp->Submit(vr::Eye_Left, &t1[0], nullptr, vr::Submit_Default) == vr::VRCompositorError_None);
    CHECK(comp->Submit(vr::Eye_Right, &t1[1], nullptr, vr::Submit_Default) == vr::VRCompositorError_None);
    CHECK(mock->submit_calls == 2 && mock->submits.back().signal_event[0] == 0 &&
          mock->submits.back().signal_value[0] == 0 && mock->submits.back().signal_event[1] == 0 &&
          mock->submits.back().signal_value[1] == 0);
    // Single-eye V1 submit discarded by clear_frame must NOT emit signal_only (no signal_event)
    int sig_before = mock->signal_only_calls;
    CHECK(comp->Submit(vr::Eye_Left, &t1[0], nullptr, vr::Submit_Default) == vr::VRCompositorError_None);
    comp->ClearLastSubmittedFrame();
    CHECK(mock->signal_only_calls == sig_before);
  }

  // Single-eye V2 submit overwritten by same eye -> SVR_SUBMIT_SIGNAL_ONLY for overwritten eye
  {
    uint32_t presented_before = rt.frames_presented();
    mt[0].signal_event = 0xA01;
    mt[0].signal_value = 101;
    CHECK(comp->Submit(vr::Eye_Left, &tex[0], nullptr, vr::Submit_Default) == vr::VRCompositorError_None);
    mt[0].signal_event = 0xA02;
    mt[0].signal_value = 102;
    CHECK(comp->Submit(vr::Eye_Left, &tex[0], nullptr, vr::Submit_Default) == vr::VRCompositorError_None);
    CHECK(mock->signal_only_calls == 1 && mock->signal_only_checked_runtime);
    CHECK((mock->signal_onlys.back().flags & SVR_SUBMIT_SIGNAL_ONLY) != 0);
    CHECK(mock->signal_onlys.back().signal_event[0] == 0xA01 && mock->signal_onlys.back().signal_value[0] == 101 &&
          mock->signal_onlys.back().signal_event[1] == 0);
    CHECK(rt.frames_presented() == presented_before);
    // ClearLastSubmittedFrame discards the second pending single-eye submit -> SIGNAL_ONLY
    comp->ClearLastSubmittedFrame();
    CHECK(mock->signal_only_calls == 2 && mock->signal_onlys.back().signal_event[0] == 0xA02 &&
          mock->signal_onlys.back().signal_value[0] == 102);
    CHECK(rt.frames_presented() == presented_before);
    // PostPresentHandoff discards a pending single-eye submit -> SIGNAL_ONLY
    mt[1].signal_event = 0xA03;
    mt[1].signal_value = 103;
    CHECK(comp->Submit(vr::Eye_Right, &tex[1], nullptr, vr::Submit_Default) == vr::VRCompositorError_None);
    comp->PostPresentHandoff();
    CHECK(mock->signal_only_calls == 3 && mock->signal_onlys.back().signal_event[1] == 0xA03 &&
          mock->signal_onlys.back().signal_value[1] == 103 && mock->signal_onlys.back().signal_event[0] == 0);
    CHECK(rt.frames_presented() == presented_before);
    // WaitGetPoses discards a pending single-eye submit from the previous frame -> SIGNAL_ONLY
    mt[0].signal_event = 0xA04;
    mt[0].signal_value = 104;
    CHECK(comp->Submit(vr::Eye_Left, &tex[0], nullptr, vr::Submit_Default) == vr::VRCompositorError_None);
    CHECK(comp->WaitGetPoses(render, vr::k_unMaxTrackedDeviceCount, nullptr, 0) == vr::VRCompositorError_None);
    CHECK(mock->signal_only_calls == 4 && mock->signal_onlys.back().signal_event[0] == 0xA04 &&
          mock->signal_onlys.back().signal_value[0] == 104);
    CHECK(rt.frames_presented() == presented_before);

    // Transport::submit failure must propagate non-zero EVRCompositorError rather than swallowing errors
    mock->next_submit_err = -EIO;
    CHECK(comp->Submit(vr::Eye_Left, &tex[0], nullptr, vr::Submit_Default) == vr::VRCompositorError_None);
    CHECK(comp->Submit(vr::Eye_Right, &tex[1], nullptr, vr::Submit_Default) == vr::VRCompositorError_RequestFailed);
    CHECK(rt.frames_presented() == presented_before);

    CHECK(mock->signal_only_calls == 5);  // Bug #1 recovery emitted signal_only on failed submit

    mock->next_submit_err = -ENOTCONN;
    CHECK(comp->Submit(vr::Eye_Left, &tex[0], nullptr, vr::Submit_Default) == vr::VRCompositorError_None);
    CHECK(comp->Submit(vr::Eye_Right, &tex[1], nullptr, vr::Submit_Default) == vr::VRCompositorError_DoNotHaveFocus);
    CHECK(mock->signal_only_calls == 6);
    CHECK(rt.frames_presented() == presented_before);

    // Bounds clamping and invalid bounds validation
    vr::VRTextureBounds_t clamp_b{-0.05f, 1.05f, 1.05f, -0.05f};  // clamps to [0,1] + bottom-up flip
    svr_metal_texture odd_mt = mt[0];
    odd_mt.width = 1001;
    odd_mt.height = 1001;
    vr::Texture_t odd_tex{&odd_mt, vr::TextureType_Metal, vr::ColorSpace_Gamma};
    vr::VRTextureBounds_t odd_b{0.5f, 0.0f, 1.0f, 1.0f};  // rounding edge: x0=501, x1=1001 -> w=500 (501+500 <= 1001)
    vr::VRTextureBounds_t bad_inv{0.8f, 0.0f, 0.2f, 1.0f};
    vr::VRTextureBounds_t bad_zero{0.5f, 0.0f, 0.5f, 1.0f};
    vr::VRTextureBounds_t bad_nan{std::numeric_limits<float>::quiet_NaN(), 0.0f, 1.0f, 1.0f};
    CHECK(comp->Submit(vr::Eye_Left, &odd_tex, &bad_inv, vr::Submit_Default) == vr::VRCompositorError_InvalidBounds);
    CHECK(comp->Submit(vr::Eye_Left, &odd_tex, &bad_zero, vr::Submit_Default) == vr::VRCompositorError_InvalidBounds);
    CHECK(comp->Submit(vr::Eye_Left, &odd_tex, &bad_nan, vr::Submit_Default) == vr::VRCompositorError_InvalidBounds);
    CHECK(comp->Submit(vr::Eye_Left, &tex[0], &clamp_b, vr::Submit_Default) == vr::VRCompositorError_None);
    CHECK(comp->Submit(vr::Eye_Right, &odd_tex, &odd_b, vr::Submit_Default) == vr::VRCompositorError_None);
    CHECK(mock->submits.back().eye[0].x == 0 && mock->submits.back().eye[0].y == 0 &&
          mock->submits.back().eye[0].w == 0 && mock->submits.back().eye[0].h == 0 &&
          (mock->submits.back().eye[0].flags & SVR_EYE_FLIP_Y) != 0);
    CHECK(mock->submits.back().eye[1].x + mock->submits.back().eye[1].w <= 1001 &&
          mock->submits.back().eye[1].w == 500 && mock->submits.back().eye[1].h == 1001);
  }
  CHECK(in->TriggerHapticVibrationAction(act_haptic, 0, 0.1f, 150.0f, 0.5f, h_right) == vr::VRInputError_None);
  CHECK(mock->haptic_calls == 1 && mock->haptic_checked_runtime);

  // 5. Trackers through Runtime + IVRSystem property and enumeration paths
  svr_trk_device td1{}, td2{};
  strcpy(td1.serial, "trk-w");
  td1.role = SVR_TRK_ROLE_WAIST;
  strcpy(td2.serial, "trk-f");
  strcpy(td2.tracking_system, "lighthouse");
  td2.role = SVR_TRK_ROLE_LEFT_FOOT;
  int s_w = trk_reader.claim(td1), s_f = trk_reader.claim(td2);
  CHECK(s_w == 0 && s_f == 1);
  svr_pose tp{};
  tp.orientation[3] = 1.0f;
  tp.position[1] = 0.9f;
  tp.flags = SVR_POSE_VALID | SVR_POSE_TRACKED;
  trk_reader.update(s_w, tp, now_ns());
  trk_reader.update(s_f, tp, now_ns());
  CHECK(comp->WaitGetPoses(render, vr::k_unMaxTrackedDeviceCount, nullptr, 0) == vr::VRCompositorError_None);
  // First sight is not connected; a second update connects them on the next frame
  trk_reader.update(s_w, tp, now_ns());
  trk_reader.update(s_f, tp, now_ns());
  CHECK(comp->WaitGetPoses(render, vr::k_unMaxTrackedDeviceCount, nullptr, 0) == vr::VRCompositorError_None);
  CHECK(render[3].bDeviceIsConnected && render[3].bPoseIsValid && near(render[3].mDeviceToAbsoluteTracking.m[1][3], 0.9f));
  vr::TrackedDeviceIndex_t tids[16]{};
  CHECK(sys->GetSortedTrackedDeviceIndicesOfClass(vr::TrackedDeviceClass_GenericTracker, tids, 16) == 2);
  CHECK(tids[0] == 3 && tids[1] == 4);
  char pbuf[128]{};
  vr::ETrackedPropertyError perr = vr::TrackedProp_UnknownProperty;
  CHECK(sys->GetStringTrackedDeviceProperty(3, vr::Prop_ControllerType_String, pbuf, sizeof(pbuf), &perr) > 0 &&
        perr == vr::TrackedProp_Success && !strcmp(pbuf, "vive_tracker_waist"));
  CHECK(sys->GetStringTrackedDeviceProperty(4, vr::Prop_RegisteredDeviceType_String, pbuf, sizeof(pbuf), &perr) > 0 &&
        perr == vr::TrackedProp_Success && !strcmp(pbuf, "lighthouse/trk-f"));
  CHECK(sys->GetStringTrackedDeviceProperty(3, vr::Prop_SerialNumber_String, pbuf, 2, &perr) == 6 &&
        perr == vr::TrackedProp_BufferTooSmall);
  CHECK(sys->GetInt32TrackedDeviceProperty(3, vr::Prop_ControllerRoleHint_Int32, &perr) ==
            vr::TrackedControllerRole_OptOut &&
        perr == vr::TrackedProp_Success);

  // GetLastPoses & GetTimeSinceLastVsync (set wake_up 3 ms ahead after a 1 ms display lead on prev frame)
  vr::TrackedDevicePose_t last_r[vr::k_unMaxTrackedDeviceCount]{}, last_g[vr::k_unMaxTrackedDeviceCount]{};
  CHECK(comp->GetLastPoses(last_r, vr::k_unMaxTrackedDeviceCount, last_g, vr::k_unMaxTrackedDeviceCount) ==
        vr::VRCompositorError_None);
  CHECK(last_r[0].bPoseIsValid && last_g[3].bPoseIsValid);
  float since = 0;
  uint64_t fid = 0;
  CHECK(sys->GetTimeSinceLastVsync(&since, &fid) && fid == rt.frame_id() && std::isfinite(since));

  // Manifest reload: loading a second manifest clears old compiled actions/bindings cleanly
  std::string manifest2 = dir + "/../actions.json";
  CHECK(in->SetActionManifestPath(manifest2.c_str()) == vr::VRInputError_None);
  vr::VRActionSetHandle_t main_set = 0;
  vr::VRActionHandle_t act_main_jump = 0, act_main_aim = 0;
  in->GetActionSetHandle("/actions/main", &main_set);
  in->GetActionHandle("/actions/main/in/jump", &act_main_jump);
  in->GetActionHandle("/actions/main/in/rightaim", &act_main_aim);
  vr::VRActiveActionSet_t main_as{};
  main_as.ulActionSet = main_set;
  CHECK(in->UpdateActionState(&main_as, sizeof(main_as), 1) == vr::VRInputError_None);
  CHECK(in->GetDigitalActionData(act_use, &du_r, sizeof(du_r), h_right) == vr::VRInputError_None && !du_r.bActive);
  CHECK(in->GetDigitalActionData(act_main_jump, &dj, sizeof(dj), 0) == vr::VRInputError_None && dj.bActive &&
        dj.bState);
  CHECK(in->GetPoseActionDataForNextFrame(act_main_aim, vr::TrackingUniverseStanding, &pr, sizeof(pr), h_right) ==
            vr::VRInputError_None &&
        pr.bActive);

  // Drain any queued events before testing concurrent shutdown() race
  vr::VREvent_t ev{};
  while (rt.pop_event(&ev, sizeof(ev))) {}

  // Concurrent shutdown() while WaitGetPoses is blocked in Transport::call must not re-populate state
  {
    std::lock_guard<std::mutex> lk(mock->block_m);
    mock->block_next_frame = true;
    mock->in_frame_call = false;
    mock->unblock_frame = false;
  }
  std::thread killer([&] {
    {
      std::unique_lock<std::mutex> lk(mock->block_m);
      mock->block_cv.wait(lk, [&] { return mock->in_frame_call; });
    }
    rt.shutdown();
    {
      std::lock_guard<std::mutex> lk(mock->block_m);
      mock->unblock_frame = true;
    }
    mock->block_cv.notify_all();
  });
  CHECK(comp->WaitGetPoses(render, vr::k_unMaxTrackedDeviceCount, nullptr, 0) == vr::VRCompositorError_DoNotHaveFocus);
  killer.join();
  CHECK(!rt.ready());
  CHECK(!rt.device_connected(kHmd));
  CHECK(!rt.pop_event(&ev, sizeof(ev)));
  CHECK(!rt.tracker_present(kTrackerBase));

  // Pending single-eye submit on shutdown() emits SVR_SUBMIT_SIGNAL_ONLY before dropping transport
  {
    std::vector<svr_wmtvr_submit> sd_signals;
    auto sd_owned = std::make_unique<MockTransport>();
    sd_owned->ext_signal_onlys = &sd_signals;
    CHECK(rt.init_with_transport(std::move(sd_owned), vr::VRApplication_Scene) == vr::VRInitError_None);
    svr_metal_texture smt{};
    smt.magic = SVR_METAL_TEXTURE_MAGIC;
    smt.size = sizeof(smt);
    smt.handle = 0x222;
    smt.width = 640;
    smt.height = 480;
    smt.dxgi_format = 28;
    smt.array_size = 1;
    smt.sample_count = 1;
    smt.signal_event = 0xB01;
    smt.signal_value = 77;
    vr::Texture_t stex{&smt, vr::TextureType_Metal, vr::ColorSpace_Gamma};
    CHECK(comp->Submit(vr::Eye_Left, &stex, nullptr, vr::Submit_Default) == vr::VRCompositorError_None);
    rt.shutdown();
    CHECK(sd_signals.size() == 1 && (sd_signals[0].flags & SVR_SUBMIT_SIGNAL_ONLY) != 0 &&
          sd_signals[0].signal_event[0] == 0xB01 && sd_signals[0].signal_value[0] == 77);
  }

  trk_reader.close();
  input_reset();
  rt.shutdown();
  unlink(trk_path);
  if (old_env) setenv("STEAMAC_VR_TRACKERS", saved_env.c_str(), 1);
  else unsetenv("STEAMAC_VR_TRACKERS");
}

extern "C" void *VRClientCoreFactory(const char *name, int *ret);

static void test_registry_probe_and_background_rejection() {
  Runtime &rt = Runtime::get();
  rt.shutdown();
  input_reset();

  const char *old_sock = getenv("STEAMAC_VR_SOCKET");
  std::string saved_sock = old_sock ? old_sock : "";
  unsetenv("STEAMAC_VR_SOCKET");
  const char *old_trk = getenv("STEAMAC_VR_TRACKERS");
  std::string saved_trk = old_trk ? old_trk : "";
  setenv("STEAMAC_VR_TRACKERS", "/tmp/nonexistent-svr-trk-probe-check", 1);

  int err = -1;
  auto *core = static_cast<IVRClientCore *>(VRClientCoreFactory("IVRClientCore_003", &err));
  CHECK(core != nullptr && err == vr::VRInitError_None);

  // Without a scene app running, VRApplication_Background must be rejected with Init_NoServerForBackgroundApp.
  CHECK(core->Init(vr::VRApplication_Background, nullptr) == vr::VRInitError_Init_NoServerForBackgroundApp);
  CHECK(!strcmp(core->GetIDForVRInitError(vr::VRInitError_Init_NoServerForBackgroundApp),
                "VRInitError_Init_NoServerForBackgroundApp"));
  CHECK(!rt.probe_only() && !rt.ready());

  // Registry init utility probe succeeds quickly with no host transport and no 250 ms mirror poll.
  int64_t t0 = now_ns();
  CHECK(core->Init(vr::VRApplication_Utility, "{\"steamac_registry_init\":true}") == vr::VRInitError_None);
  int64_t dt_ms = (now_ns() - t0) / 1000000LL;
  CHECK(dt_ms < 50);
  CHECK(rt.probe_only() && !rt.ready());
  CHECK(core->BIsHmdPresent());

  vr::EVRInitError comp_err = vr::VRInitError_Init_InterfaceNotFound;
  auto *comp = static_cast<vr::IVRCompositor *>(core->GetGenericInterface(vr::IVRCompositor_Version, &comp_err));
  CHECK(comp != nullptr && comp_err == vr::VRInitError_None);
  char ext_buf[8] = {'X', 'Y', 0};
  uint32_t inst_len = comp->GetVulkanInstanceExtensionsRequired(nullptr, 0);
  CHECK(inst_len >= 1);
  CHECK(comp->GetVulkanInstanceExtensionsRequired(ext_buf, sizeof(ext_buf)) == inst_len && ext_buf[0] == '\0');
  ext_buf[0] = 'X';
  uint32_t dev_len = comp->GetVulkanDeviceExtensionsRequired(nullptr, nullptr, 0);
  CHECK(dev_len >= 1);
  CHECK(comp->GetVulkanDeviceExtensionsRequired(nullptr, ext_buf, sizeof(ext_buf)) == dev_len && ext_buf[0] == '\0');

  CHECK(core->IsInterfaceVersionValid("IVRUnknown_999") == vr::VRInitError_Init_InterfaceNotFound);

  core->Cleanup();
  CHECK(!rt.probe_only() && !rt.ready());

  if (old_sock) setenv("STEAMAC_VR_SOCKET", saved_sock.c_str(), 1);
  else unsetenv("STEAMAC_VR_SOCKET");
  if (old_trk) setenv("STEAMAC_VR_TRACKERS", saved_trk.c_str(), 1);
  else unsetenv("STEAMAC_VR_TRACKERS");
}

int main(int argc, char **argv) {
  std::string data_dir = argc > 1 ? argv[1] : "tests/data/vrchat";
  test_registry_probe_and_background_rejection();
  test_trackers();
  test_runtime_and_interfaces(data_dir);
  test_title_bindings(data_dir);
  test_skeleton();
  test_overlay();
  test_json();
  test_bindings();
  test_math();
  printf("%s: %d checks, %d failures\n", failures ? "FAIL" : "PASS", checks, failures);
  return failures ? 1 : 0;
}
