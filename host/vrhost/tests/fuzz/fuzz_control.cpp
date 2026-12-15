// SPDX-License-Identifier: GPL-3.0-or-later
// libFuzzer target: ControlServer::handle(), json_string(), and status() JSON formatting against fuzzed
// control commands and untrusted headset metadata.
// Build via CMake with -DVRHOST_FUZZ=ON or link against libvrhost-core.a.
#include "control/control_server.h"
#include "session/session_control.h"
#include "session/vr_session.h"

#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <string>
#include <unistd.h>
#include <vector>

namespace
{
struct MockSession final : vrhost::VrSession
{
	bool is_conn = true;
	std::optional<vrhost::HeadsetInfo> hs;
	void start(vrhost::SessionListener *) override {}
	void stop() override {}
	bool connected() const override { return is_conn; }
	std::optional<vrhost::HeadsetInfo> headset() const override { return hs; }
	vrhost::FrameTiming next_frame_timing() override { return {}; }
	bool views_at(vrhost::ns, std::array<vrhost::Pose, 2> &, std::array<vrhost::Fov, 2> &) override { return false; }
	std::optional<vrhost::TrackedPose> pose_at(vrhost::Device, vrhost::ns) override { return std::nullopt; }
	void submit(const vrhost::Frame &) override {}
	void haptics(vrhost::Device, float, float, float) override {}
	void request_idr() override {}
	void send_audio(std::span<const int16_t>) override {}
	void set_microphone(bool) override {}
};

struct MockControl final : vrhost::SessionControl
{
	MockSession & s;
	std::string codec = "hevc";
	std::optional<Battery> bat;
	float cur_hz = 0;
	explicit MockControl(MockSession & s) : s(s) {}
	vrhost::VrSession & session() override { return s; }
	std::string protocol() const override { return "mock"; }
	PairingState pairing_state() const override { return PairingState::waiting; }
	std::vector<Param> params() const override { return {}; }
	bool set_pairing(bool) override { return true; }
	std::vector<Peer> paired() const override { return {}; }
	int unpair(const std::string &) override { return 0; }
	uint32_t bitrate_bps() const override { return 50'000'000; }
	Counters counters() const override { return {}; }
	bool set_bitrate(uint32_t) override { return true; }
	bool request_refresh_rate(float hz) override { return std::isfinite(hz) and hz > 0; }
	float refresh_rate() const override { return cur_hz; }
	std::string codec_name() const override { return codec; }
	std::optional<Battery> battery() const override { return bat; }
	bool set_installed_apps(const std::vector<uint64_t> &) override { return true; }
};

struct Harness
{
	MockSession ms;
	MockControl mc{ms};
	vrhost::ControlServer ctl;
	Harness() :
	        ctl("/tmp/vrhost-fuzz-ctl-" + std::to_string(getpid()) + ".sock", mc,
	            {.set_frames_in_flight = [](uint32_t) { return true; }})
	{
	}
};

Harness & harness()
{
	static Harness h;
	return h;
}
} // namespace

extern "C" int LLVMFuzzerTestOneInput(const uint8_t * data, size_t size)
{
	auto & h = harness();
	std::string req(reinterpret_cast<const char *>(data), size);
	(void)vrhost::ControlServer::json_string(req);
	(void)h.ctl.handle(req);
	if (size >= 8)
	{
		vrhost::HeadsetInfo hi{};
		hi.eye_width = 1836;
		hi.eye_height = 1924;
		hi.name = req;
		float f0 = 0, f1 = 0;
		memcpy(&f0, data, 4);
		memcpy(&f1, data + 4, 4);
		hi.preferred_refresh_rate = f0;
		hi.refresh_rates = {f0, f1, 90.f};
		h.ms.hs = hi;
		h.mc.cur_hz = f1;
		h.mc.codec = req;
		h.mc.bat = vrhost::SessionControl::Battery{f0, (data[0] & 1) != 0};
		auto st = h.ctl.handle("status");
		if (st.empty() or st.back() != '}')
			__builtin_trap();
	}
	return 0;
}
