// SPDX-License-Identifier: Apache-2.0
#include "input_bindings.h"

#include <math.h>

#include "json.h"

namespace svr {
namespace {
std::string lower(std::string s) {
  for (auto &c : s) c = (char)tolower((unsigned char)c);
  return s;
}

std::string dir_of(const std::string &p) {
  size_t i = p.find_last_of('/');
  return i == std::string::npos ? "." : p.substr(0, i);
}

// "/user/hand/left/input/trigger" → hand 0, component "trigger"; false for other devices
bool split_input_path(const std::string &path, const char *kind, int *hand, std::string *rest) {
  std::string p = lower(path);
  std::string l = std::string("/user/hand/left/") + kind + "/", r = std::string("/user/hand/right/") + kind + "/";
  if (!p.compare(0, l.size(), l)) return *hand = 0, *rest = p.substr(l.size()), true;
  if (!p.compare(0, r.size(), r)) return *hand = 1, *rest = p.substr(r.size()), true;
  return false;
}

float param(const Json *params, const char *key, float def) {
  const Json *v = params ? params->get(key) : nullptr;
  if (!v) return def;
  if (v->type == Json::Number) return (float)v->num;
  if (v->type == Json::String) return (float)atof(v->str.c_str());
  return def;
}
}  // namespace

bool Manifest::load_bindings_text(const std::string &text, std::string *err) {
  Json root;
  if (!Json::parse(text, &root, err)) return false;
  const Json *sets = root.get("bindings");
  if (!sets || !sets->is_obj()) return true;  // a binding file without bindings is legal
  for (auto &skv : sets->obj) {
    const std::string set = lower(skv.first);
    const Json &s = skv.second;
    if (const Json *sources = s.get("sources"); sources && sources->is_arr()) {
      for (auto &src : sources->arr) {
        Binding b;
        b.set = set;
        b.input_path = lower(src.get_str("path"));
        b.mode = lower(src.get_str("mode"));
        if (!split_input_path(b.input_path, "input", &b.hand, &b.component)) continue;
        const Json *params = src.get("parameters");
        b.click_threshold = params && params->get("click_activate_threshold");
        b.click_activate = param(params, "click_activate_threshold", b.click_activate);
        b.click_deactivate = param(params, "click_deactivate_threshold", b.click_deactivate);
        if (b.click_deactivate > b.click_activate) b.click_deactivate = b.click_activate;
        b.dpad_touch = params && lower(params->get_str("sub_mode")) == "touch";
        b.comp_id = parse_input_comp(b.component);
        b.mode_id = parse_bind_mode(b.mode);
        const Json *inputs = src.get("inputs");
        if (!inputs || !inputs->is_obj()) continue;
        for (auto &ikv : inputs->obj) {
          Binding bi = b;
          bi.slot = lower(ikv.first);
          bi.slot_id = parse_input_slot(bi.slot);
          bi.output = ikv.second.get_str("output");
          if (!bi.output.empty()) bindings.push_back(bi);
        }
      }
    }
    if (const Json *cj = s.get("chords"); cj && cj->is_arr()) {
      for (auto &c : cj->arr) {
        ChordBinding cb;
        cb.set = set;
        cb.output = c.get_str("output");
        const Json *inputs = c.get("inputs");
        bool ok = !cb.output.empty() && inputs && inputs->is_arr() && !inputs->arr.empty();
        for (size_t i = 0; ok && i < inputs->arr.size(); i++) {  // each input is [path, slot]
          const Json &in = inputs->arr[i];
          ChordBinding::Input ci;
          ok = in.is_arr() && in.arr.size() == 2 && in.arr[0].type == Json::String && in.arr[1].type == Json::String &&
               split_input_path(in.arr[0].str, "input", &ci.hand, &ci.component);
          if (!ok) break;
          ci.slot = lower(in.arr[1].str);
          ci.comp_id = parse_input_comp(ci.component);
          ci.slot_id = parse_input_slot(ci.slot);
          cb.inputs.push_back(ci);
        }
        if (ok) chords.push_back(cb);  // a chord with an input this runtime cannot read never fires
      }
    }
    if (const Json *poses_j = s.get("poses"); poses_j && poses_j->is_arr()) {
      for (auto &pj : poses_j->arr) {
        PoseBinding pb;
        std::string rest;
        pb.set = set;
        pb.output = pj.get_str("output");
        if (!split_input_path(pj.get_str("path"), "pose", &pb.hand, &rest)) continue;
        pb.aim = rest == "tip";
        poses.push_back(pb);
      }
    }
    if (const Json *hj = s.get("haptics"); hj && hj->is_arr()) {
      for (auto &h : hj->arr) {
        HandBinding hb;
        std::string rest;
        hb.set = set;
        hb.output = h.get_str("output");
        if (split_input_path(h.get_str("path"), "output", &hb.hand, &rest)) haptics.push_back(hb);
      }
    }
    if (const Json *kj = s.get("skeleton"); kj && kj->is_arr()) {
      for (auto &k : kj->arr) {
        HandBinding hb;
        std::string rest;
        hb.set = set;
        hb.output = k.get_str("output");
        if (split_input_path(k.get_str("path"), "input", &hb.hand, &rest)) skeletons.push_back(hb);
      }
    }
  }
  return true;
}

bool Manifest::load(const std::string &manifest_path, const std::string &controller_type, std::string *err) {
  *this = Manifest{};
  std::string text;
  if (!read_file(manifest_path, &text)) {
    if (err) *err = "cannot read file";
    return false;
  }
  Json root;
  if (!Json::parse(text, &root, err)) return false;
  if (const Json *acts = root.get("actions"); acts && acts->is_arr())
    for (auto &a : acts->arr) actions.push_back({a.get_str("name"), lower(a.get_str("type")), lower(a.get_str("skeleton"))});

  // choose the binding file: exact controller type, then Touch, then Index, then the first one
  const Json *defs = root.get("default_bindings");
  if (!defs || !defs->is_arr() || defs->arr.empty()) return true;
  const Json *pick = nullptr;
  for (const char *want : {controller_type.c_str(), "oculus_touch", "knuckles"}) {
    for (auto &d : defs->arr)
      if (lower(d.get_str("controller_type")) == want) {
        pick = &d;
        break;
      }
    if (pick) break;
  }
  if (!pick) pick = &defs->arr[0];
  std::string url = pick->get_str("binding_url");
  std::string path = !url.empty() && url[0] == '/' ? url : dir_of(manifest_path) + "/" + url;
  std::string btext, berr;
  if (!read_file(path, &btext)) {
    if (err) *err = "cannot read binding file " + path;
    return true;  // the manifest itself is fine; actions stay unbound
  }
  if (!load_bindings_text(btext, &berr)) {
    if (err) *err = "binding file " + path + ": " + berr;
    return true;
  }
  binding_controller = lower(pick->get_str("controller_type"));
  // the headset's own binding (SteamVR loads it beside the controller's): only /user/head sources are used
  for (auto &d : defs->arr) {
    if (lower(d.get_str("controller_type")) != "generic_hmd") continue;
    std::string hurl = d.get_str("binding_url"), htext;
    std::string hpath = !hurl.empty() && hurl[0] == '/' ? hurl : dir_of(manifest_path) + "/" + hurl;
    Json hroot;
    std::string herr;
    if (!read_file(hpath, &htext) || !Json::parse(htext, &hroot, &herr)) break;
    const Json *hsets = hroot.get("bindings");
    if (!hsets || !hsets->is_obj()) break;
    for (auto &skv : hsets->obj) {
      const Json *sources = skv.second.get("sources");
      if (!sources || !sources->is_arr()) continue;
      for (auto &src : sources->arr) {
        std::string path = lower(src.get_str("path"));
        if (path.compare(0, 11, "/user/head/")) continue;
        const Json *inputs = src.get("inputs");
        if (!inputs || !inputs->is_obj()) continue;
        for (auto &ikv : inputs->obj)
          if (const Json *o = ikv.second.get("output"))
            if (o->type == Json::String) head.push_back({lower(skv.first), lower(o->str), path.substr(11)});
      }
    }
    break;
  }
  for (auto &b : bindings) b.output = lower(b.output);
  for (auto &c : chords) c.output = lower(c.output);
  for (auto &p : poses) p.output = lower(p.output);
  for (auto &h : haptics) h.output = lower(h.output);
  for (auto &k : skeletons) k.output = lower(k.output);
  return true;
}

InputComp parse_input_comp(const std::string &comp) {
  if (comp == "trigger") return InputComp::Trigger;
  if (comp == "grip") return InputComp::Grip;
  if (comp == "joystick" || comp == "thumbstick") return InputComp::Joystick;
  if (comp == "trackpad") return InputComp::Trackpad;
  if (comp == "a" || comp == "x") return InputComp::A;
  if (comp == "b" || comp == "y") return InputComp::B;
  if (comp == "system") return InputComp::System;
  if (comp == "application_menu" || comp == "menu") return InputComp::Menu;
  if (comp == "thumbrest") return InputComp::Thumbrest;
  return InputComp::Unknown;
}

InputSlot parse_input_slot(const std::string &slot) {
  if (slot == "click") return InputSlot::Click;
  if (slot == "touch") return InputSlot::Touch;
  if (slot == "pull") return InputSlot::Pull;
  if (slot == "position") return InputSlot::Position;
  if (slot == "value") return InputSlot::Value;
  if (slot == "force") return InputSlot::Force;
  if (slot == "grab") return InputSlot::Grab;
  if (slot == "held") return InputSlot::Held;
  if (slot == "on") return InputSlot::On;
  if (slot == "north") return InputSlot::North;
  if (slot == "south") return InputSlot::South;
  if (slot == "east") return InputSlot::East;
  if (slot == "west") return InputSlot::West;
  if (slot == "center") return InputSlot::Center;
  if (slot == "x") return InputSlot::X;
  if (slot == "y") return InputSlot::Y;
  return InputSlot::Unknown;
}

BindMode parse_bind_mode(const std::string &mode) {
  if (mode == "trigger") return BindMode::Trigger;
  if (mode == "joystick") return BindMode::Joystick;
  if (mode == "trackpad") return BindMode::Trackpad;
  if (mode == "scalar_constant") return BindMode::ScalarConstant;
  if (mode == "force_sensor") return BindMode::ForceSensor;
  if (mode == "grab") return BindMode::Grab;
  if (mode == "toggle_button") return BindMode::ToggleButton;
  if (mode == "dpad") return BindMode::Dpad;
  if (mode == "button") return BindMode::Button;
  return BindMode::Unknown;
}

float read_raw_input(const InputSnapshot &in, int hand, InputComp comp, InputSlot sub) {
  const float *v = in.v[hand];
  switch (comp) {
    case InputComp::Trigger:
      if (sub == InputSlot::Click) return fmaxf(v[SVR_IN_TRIGGER_CLICK], v[SVR_IN_TRIGGER_VALUE] >= 0.95f ? 1.0f : 0.0f);
      if (sub == InputSlot::Touch) return fmaxf(v[SVR_IN_TRIGGER_TOUCH], v[SVR_IN_TRIGGER_VALUE] > 0.05f ? 1.0f : 0.0f);
      return v[SVR_IN_TRIGGER_VALUE];
    case InputComp::Grip:
      if (sub == InputSlot::Click) return fmaxf(v[SVR_IN_SQUEEZE_CLICK], v[SVR_IN_SQUEEZE_VALUE] >= 0.95f ? 1.0f : 0.0f);
      if (sub == InputSlot::Touch) return v[SVR_IN_SQUEEZE_VALUE] > 0.05f ? 1.0f : 0.0f;
      if (sub == InputSlot::Force) return v[SVR_IN_SQUEEZE_FORCE];
      return v[SVR_IN_SQUEEZE_VALUE];
    case InputComp::Joystick:
      if (sub == InputSlot::X) return v[SVR_IN_THUMBSTICK_X];
      if (sub == InputSlot::Y) return v[SVR_IN_THUMBSTICK_Y];
      if (sub == InputSlot::Click) return v[SVR_IN_THUMBSTICK_CLICK];
      if (sub == InputSlot::Touch) return v[SVR_IN_THUMBSTICK_TOUCH];
      return 0;
    case InputComp::Trackpad:
      if (sub == InputSlot::X) return v[SVR_IN_TRACKPAD_X];
      if (sub == InputSlot::Y) return v[SVR_IN_TRACKPAD_Y];
      if (sub == InputSlot::Touch) return v[SVR_IN_TRACKPAD_TOUCH];
      if (sub == InputSlot::Force) return v[SVR_IN_TRACKPAD_FORCE];
      if (sub == InputSlot::Click) return v[SVR_IN_TRACKPAD_FORCE] > 0.6f ? 1.0f : 0.0f;
      return 0;
    case InputComp::A: return sub == InputSlot::Touch ? v[SVR_IN_A_TOUCH] : v[SVR_IN_A_CLICK];
    case InputComp::B: return sub == InputSlot::Touch ? v[SVR_IN_B_TOUCH] : v[SVR_IN_B_CLICK];
    case InputComp::System: return sub == InputSlot::Touch ? 0 : v[SVR_IN_SYSTEM_CLICK];
    case InputComp::Menu: return sub == InputSlot::Touch ? 0 : v[SVR_IN_MENU_CLICK];
    case InputComp::Thumbrest: return v[SVR_IN_THUMBREST_TOUCH];
    default: return 0;
  }
}

bool eval_binding(const Binding &b, const InputSnapshot &in, ActionValue *out) {
  *out = ActionValue{};
  InputComp c = b.comp_id != InputComp::Unset ? b.comp_id : parse_input_comp(b.component);
  BindMode m = b.mode_id != BindMode::Unset ? b.mode_id : parse_bind_mode(b.mode);
  InputSlot s = b.slot_id != InputSlot::Unset ? b.slot_id : parse_input_slot(b.slot);
  auto digital = [&](float x) {
    out->digital = x > 0.5f;
    out->v[0] = out->digital ? 1.0f : 0.0f;
  };
  if (m == BindMode::Trigger && s == InputSlot::Pull) {
    out->v[0] = read_raw_input(in, b.hand, c, InputSlot::Value);
    bool press = b.latched ? out->v[0] > b.click_deactivate : out->v[0] >= b.click_activate;
    b.latched = press;
    out->digital = press;
  } else if ((m == BindMode::Joystick || m == BindMode::Trackpad) && s == InputSlot::Position) {
    out->v[0] = read_raw_input(in, b.hand, c, InputSlot::X);
    out->v[1] = read_raw_input(in, b.hand, c, InputSlot::Y);
    out->digital = fabsf(out->v[0]) + fabsf(out->v[1]) > 0.5f;
  } else if (m == BindMode::ScalarConstant && s == InputSlot::Value) {
    out->v[0] = read_raw_input(in, b.hand, c, InputSlot::Value);
    out->digital = out->v[0] > 0.5f;
  } else if (m == BindMode::ForceSensor && s == InputSlot::Force) {
    out->v[0] = read_raw_input(in, b.hand, c, InputSlot::Force);
    if (out->v[0] == 0 && c == InputComp::Grip) out->v[0] = read_raw_input(in, b.hand, c, InputSlot::Value);
    out->digital = out->v[0] > 0.5f;
  } else if (m == BindMode::Grab && (s == InputSlot::Grab || s == InputSlot::Held)) {
    float v = read_raw_input(in, b.hand, c, InputSlot::Value);
    float f = read_raw_input(in, b.hand, c, InputSlot::Force);
    float x = fmaxf(v, f);
    b.latched = b.latched ? x > 0.6f : x >= 0.7f;
    out->digital = b.latched;
    out->v[0] = x;
  } else if (m == BindMode::ToggleButton && (s == InputSlot::Click || s == InputSlot::On)) {
    bool press = read_raw_input(in, b.hand, c, InputSlot::Click) > 0.5f;
    if (press && !b.prev_press) b.toggled = !b.toggled;
    b.prev_press = press;
    digital(b.toggled ? 1.0f : 0.0f);
  } else if (m == BindMode::Dpad) {
    float x = read_raw_input(in, b.hand, c, InputSlot::X), y = read_raw_input(in, b.hand, c, InputSlot::Y);
    bool engaged = read_raw_input(in, b.hand, c, b.dpad_touch ? InputSlot::Touch : InputSlot::Click) > 0.5f;
    InputSlot dir = InputSlot::Center;
    if (x * x + y * y > 0.25f) {
      float a = atan2f(y, x);  // radians, 0 = east
      dir = fabsf(a) < 0.785f ? InputSlot::East
          : a >= 0.785f && a < 2.356f ? InputSlot::North
          : a <= -0.785f && a > -2.356f ? InputSlot::South
          : InputSlot::West;
    }
    digital(engaged && s == dir ? 1.0f : 0.0f);
  } else if (s == InputSlot::Click && b.click_threshold && (c == InputComp::Trigger || c == InputComp::Grip)) {
    // a click the binding puts on the analog travel (Touch has no trigger or grip switch)
    float x = fmaxf(read_raw_input(in, b.hand, c, InputSlot::Value), read_raw_input(in, b.hand, c, InputSlot::Force));
    b.latched = b.latched ? x > b.click_deactivate : x >= b.click_activate;
    digital(b.latched || read_raw_input(in, b.hand, c, InputSlot::Click) > 0.5f ? 1.0f : 0.0f);
  } else if (s == InputSlot::Click || s == InputSlot::Touch) {
    // button mode and the click/touch inputs of trigger/joystick/trackpad/grab modes
    digital(read_raw_input(in, b.hand, c, s));
  } else {
    return false;  // slot this runtime does not produce (e.g. "double", "long", "held")
  }
  return true;
}

void evaluate(const Manifest &m, const std::vector<std::string> &active_sets, const InputSnapshot &in, int64_t now,
              const std::function<void(const std::string &, int, const ActionValue &)> &emit) {
  std::vector<ActiveSet> sets;
  for (auto &s : active_sets) sets.push_back({s, 3});
  if (sets.empty()) {
    for (auto &b : m.bindings) sets.push_back({b.set, 3});
    for (auto &c : m.chords) sets.push_back({c.set, 3});
  }
  evaluate(m, sets, in, now, emit);
}

void evaluate(const Manifest &m, const std::vector<ActiveSet> &active_sets, const InputSnapshot &in, int64_t,
              const std::function<void(const std::string &, int, const ActionValue &)> &emit) {
  if (active_sets.empty()) return;
  auto is_active = [&](const std::string &set, int hand) {
    for (auto &s : active_sets)
      if ((s.hands >> hand & 1) && s.name == set) return true;
    return false;
  };
  for (const Binding &b : m.bindings) {
    if (!is_active(b.set, b.hand)) continue;
    ActionValue out;
    if (eval_binding(b, in, &out)) emit(b.output, b.hand, out);
  }
  for (const ChordBinding &cb : m.chords) {
    bool all = true, set_active = true;
    for (auto &ci : cb.inputs) {
      set_active = set_active && is_active(cb.set, ci.hand);
      // held/single/long/double are press variants of the same switch; the chord needs it down
      InputComp comp = ci.comp_id != InputComp::Unset ? ci.comp_id : parse_input_comp(ci.component);
      InputSlot slot = ci.slot_id != InputSlot::Unset ? ci.slot_id : parse_input_slot(ci.slot);
      all = all && read_raw_input(in, ci.hand, comp, slot == InputSlot::Touch ? InputSlot::Touch : InputSlot::Click) > 0.5f;
    }
    if (!set_active) continue;
    ActionValue out;
    out.digital = all;
    out.v[0] = all ? 1.0f : 0.0f;
    emit(cb.output, cb.inputs[0].hand, out);
  }
}

void finger_curls(int, const std::function<float(int)> &in, float out[5]) {
  bool thumb_down = in(SVR_IN_THUMBSTICK_TOUCH) > 0.5f || in(SVR_IN_A_TOUCH) > 0.5f || in(SVR_IN_B_TOUCH) > 0.5f ||
                    in(SVR_IN_THUMBREST_TOUCH) > 0.5f || in(SVR_IN_TRACKPAD_TOUCH) > 0.5f;
  out[0] = thumb_down ? 1.0f : 0.0f;
  float trig = in(SVR_IN_TRIGGER_VALUE);
  out[1] = trig > 0 ? trig : (in(SVR_IN_TRIGGER_TOUCH) > 0.5f ? 0.35f : 0.0f);
  float grip = fmaxf(in(SVR_IN_SQUEEZE_VALUE), in(SVR_IN_SQUEEZE_FORCE));
  out[2] = out[3] = out[4] = grip;
}

void finger_curls(int, const float v[SVR_IN_COUNT], float out[5]) {
  bool thumb_down = v[SVR_IN_THUMBSTICK_TOUCH] > 0.5f || v[SVR_IN_A_TOUCH] > 0.5f || v[SVR_IN_B_TOUCH] > 0.5f ||
                    v[SVR_IN_THUMBREST_TOUCH] > 0.5f || v[SVR_IN_TRACKPAD_TOUCH] > 0.5f;
  out[0] = thumb_down ? 1.0f : 0.0f;
  float trig = v[SVR_IN_TRIGGER_VALUE];
  out[1] = trig > 0 ? trig : (v[SVR_IN_TRIGGER_TOUCH] > 0.5f ? 0.35f : 0.0f);
  float grip = fmaxf(v[SVR_IN_SQUEEZE_VALUE], v[SVR_IN_SQUEEZE_FORCE]);
  out[2] = out[3] = out[4] = grip;
}
}  // namespace svr
