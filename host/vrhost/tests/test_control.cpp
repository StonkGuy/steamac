// SPDX-License-Identifier: GPL-3.0-or-later
// Control socket (docs/vr-interfaces.md section 5) over a real AF_UNIX socket against a loopback session: status
// while waiting, pairing switched on at run time (fresh PIN) and a new headset pairing with exactly that PIN, the
// connected headset's info and stream counters in the status, the paired list, unpair, pairing off, bad requests.
#include "check.h"
#include "control/control_server.h"
#include "session/frames_in_flight.h"
#include "wivrn/wivrn_control.h"
#include "fake_headset.h"
#include "pattern_server.h"

#include <cmath>
#include <csignal>
#include <filesystem>
#include <limits>
#include <mutex>
#include <vector>
#include <string>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#include "crypto.h"

static std::string ask(const std::string & path, const std::string & req)
{
	int fd = socket(AF_UNIX, SOCK_STREAM, 0);
	sockaddr_un a{};
	a.sun_family = AF_UNIX;
	strcpy(a.sun_path, path.c_str());
	if (connect(fd, (sockaddr *)&a, sizeof a) != 0)
	{
		close(fd);
		return "";
	}
	std::string line = req + "\n", out;
	send(fd, line.data(), line.size(), 0);
	char buf[512];
	ssize_t n;
	while ((n = recv(fd, buf, sizeof buf, 0)) > 0)
		out.append(buf, n);
	close(fd);
	printf("> %s\n< %s", req.c_str(), out.c_str());
	return out;
}

static bool has(const std::string & s, const std::string & what)
{
	return s.find(what) != std::string::npos;
}

static std::string field(const std::string & s, const std::string & key) // string value of "key":"..."
{
	auto k = s.find("\"" + key + "\":\"");
	if (k == std::string::npos)
		return "";
	k += key.size() + 4;
	return s.substr(k, s.find('"', k) - k);
}

int main()
{
	signal(SIGPIPE, SIG_IGN);
	char dir_template[] = "/tmp/vrhost-ctl.XXXXXX";
	REQUIRE(mkdtemp(dir_template) != nullptr);
	std::string dir = dir_template, keys_file = dir + "/known_keys", sock = dir + "/control.sock";
	std::string headset_key = crypto::key::generate_x448_keypair().private_key();
	{
		// encryption on, nothing paired, pairing off: what a host started without --pair after unpairing everything
		Server srv({.encryption = WivrnConfig::Encryption::enabled, .known_keys_file = keys_file});
		WivrnControl wc(srv.session);
		ControlServer ctl(sock, wc);
		CHECK(ControlServer::json_string("a\"b\\c\n") == "\"a\\\"b\\\\c\\u000a\"");

		auto s = ask(sock, "status");
		CHECK(has(s, "\"v\":1") and field(s, "state") == "waiting" and field(s, "encryption") == "enabled");
		CHECK(field(s, "pin").empty() and has(s, "\"headset\":null"));
		CHECK(has(s, "\"port\":" + std::to_string(srv.session.port())));
		CHECK(field(s, "adapter") == "wivrn");

		// pairing on at run time: fresh 6-digit PIN, a new headset pairs with it
		s = ask(sock, "pair on");
		std::string pin = field(s, "pin");
		CHECK(field(s, "state") == "pairing" and pin.size() == 6);
		CHECK(srv.session.pin() == pin);
		auto wrong = run_fake_headset({.port = srv.session.port(), .frames = 5, .timeout_ms = 5000, .pin = pin == "111111" ? "222222" : "111111"});
		CHECK(wrong.error == "Incorrect PIN");
		srv.wait_disconnect();

		std::atomic<bool> saw_connected{false};
		std::string connected_status;
		std::thread poller([&] {
			for (int i = 0; i < 400 and not saw_connected; ++i)
			{
				auto st = ask(sock, "status");
				if (field(st, "state") == "connected" and not has(st, "\"frames\":0,"))
				{
					connected_status = st;
					saw_connected = true;
				}
				std::this_thread::sleep_for(std::chrono::milliseconds(25));
			}
		});
		auto r = run_fake_headset({.port = srv.session.port(), .frames = 60, .private_key = headset_key, .pin = pin});
		poller.join();
		CHECK(r.error.empty() and r.handshake_state == "pin_needed" and r.decoded[0] >= 60);
		CHECK(saw_connected);
		CHECK(has(connected_status, "\"eye_width\":640") and has(connected_status, "\"eye_height\":704"));
		CHECK(has(connected_status, "\"headset\":{\"name\":"));
		CHECK(has(connected_status, "\"target_mbps\":50.0"));
		srv.wait_disconnect();

		auto h = ask(sock, "headsets");
		CHECK(has(h, "\"headsets\":[{\"name\":") and has(h, "\"last_connection\":"));

		// pairing off: no PIN, state back to waiting, the paired headset still connects
		s = ask(sock, "pair off");
		CHECK(field(s, "state") == "waiting" and field(s, "pin").empty() and field(s, "encryption") == "enabled");
		auto again = run_fake_headset({.port = srv.session.port(), .frames = 10, .private_key = headset_key});
		CHECK(again.error.empty() and again.handshake_state == "client_already_paired");
		srv.wait_disconnect();

		// unpair it: the list is empty and it is refused (pairing off)
		h = ask(sock, "unpair-all");
		CHECK(has(h, "\"headsets\":[]"));
		auto refused = run_fake_headset({.port = srv.session.port(), .frames = 5, .timeout_ms = 3000, .private_key = headset_key});
		CHECK(refused.handshake_state == "pairing_disabled");
		s = ask(sock, "status");
		CHECK(has(s, "\"pairing_request\":{\"name\":\"steamac fake headset\",\"at\":") and has(s, "\"refused\":true}"));
		CHECK(has(s, "\"app_request\":{\"id\":\"\",\"seq\":0}"));
		CHECK(has(ask(sock, "refresh 90"), "\"error\"")); // no headset connected
		CHECK(has(ask(sock, "bitrate 0"), "\"error\"") and has(ask(sock, "bitrate 12x"), "\"error\""));
		CHECK(has(ask(sock, "bitrate 80"), "\"target_mbps\":80.0"));
		CHECK(srv.session.bitrate_bps() == 80'000'000u);

		CHECK(has(ask(sock, "bogus"), "\"error\":\"unknown request\""));
		CHECK(has(ask(sock, "unpair "), "\"error\""));
	}
	CHECK(not std::filesystem::exists(sock)); // removed with the server
	{
		// pairing off with --pair-on-request: an unpaired headset opens pairing (the PIN goes to on_pin, as the PIN
		// file and the launcher's panel), pairs with it, and pairing closes again. Also: H.264 chosen by the host,
		// battery, the app list and a start request, refresh rate and bitrate changes while connected.
		std::string keys2 = dir + "/known_keys2";
		std::mutex m;
		std::vector<std::string> pins;
		Server srv({.encryption = WivrnConfig::Encryption::enabled,
		            .pin = "424242",
		            .known_keys_file = keys2,
		            .pair_on_request = true,
		            .render_scale = 0.5f,
		            .keyframe_interval_s = 0.25f,
		            .prioritize_speed = true,
		            .codec = WivrnConfig::Codec::h264,
		            .applications = {{"438100", "VRChat"}},
		            .on_pin = [&](const std::string & p) {
			            std::lock_guard l(m);
			            pins.push_back(p);
		            }});
		WivrnControl wc(srv.session);
		ControlServer ctl(sock, wc);
		auto s = ask(sock, "status");
		CHECK(field(s, "state") == "waiting" and field(s, "encryption") == "enabled" and field(s, "pin").empty());

		std::string connected_status, refresh_reply, bitrate_reply;
		std::atomic<bool> done{false};
		std::thread poller([&] {
			for (int i = 0; i < 400 and not done; ++i)
			{
				auto st = ask(sock, "status");
				if (field(st, "state") == "connected" and has(st, "\"battery\"") and not has(st, "\"frames\":0,"))
				{
					refresh_reply = ask(sock, "refresh 90");
					bitrate_reply = ask(sock, "bitrate 30");
					// the headset answers refresh_rate_change with refresh_rate_changed: wait for the round trip
					for (int j = 0; j < 80 and not has(connected_status, "\"refresh_hz\":90.0"); ++j)
					{
						connected_status = ask(sock, "status");
						std::this_thread::sleep_for(std::chrono::milliseconds(25));
					}
					done = true;
				}
				std::this_thread::sleep_for(std::chrono::milliseconds(25));
			}
		});
		std::string key2 = crypto::key::generate_x448_keypair().private_key();
		auto r = run_fake_headset({.port = srv.session.port(),
		                           .frames = 150,
		                           .private_key = key2,
		                           .pin = "424242",
		                           .expect_h264 = true,
		                           .battery_charge = 0.5f,
		                           .start_app = "438100"});
		done = true;
		poller.join();
		CHECK(r.error.empty() and r.handshake_state == "pin_needed" and r.decoded[0] >= 150);
		CHECK(r.got_stream_description); // H.264 described
		CHECK(r.app_ids == std::vector<std::string>{"438100"});
		CHECK(r.refresh_changes == std::vector<float>{90.0f});
		CHECK(not has(refresh_reply, "\"error\"") and has(bitrate_reply, "\"target_mbps\":30.0"));
		CHECK(has(connected_status, "\"codec\":\"h264\"") and has(connected_status, "\"battery\":{\"charge\":0.50,\"charging\":true}"));
		CHECK(has(connected_status, "\"refresh_hz\":90.0"));
		CHECK(has(connected_status, "\"idr_requests\":"));
		CHECK(has(connected_status, "\"render_width\":320,\"render_height\":352")); // render scale 0.5 of 640x704
		printf("keyframe interval 0.25 s: %d IDR on eye 0 for %d frames\n", r.idr[0], r.decoded[0]);
		CHECK(r.idr[0] >= 4);                                                         // ~2 s of frames, IDR every 0.25 s
		CHECK(has(connected_status, "\"app_request\":{\"id\":\"438100\",\"seq\":1}"));
		srv.wait_disconnect();
		{
			std::lock_guard l(m);
			CHECK((pins == std::vector<std::string>{"424242", ""}));
		}
		s = ask(sock, "status");
		CHECK(field(s, "encryption") == "enabled" and field(s, "pin").empty() and has(s, "\"pairing_request\":null"));
		auto again = run_fake_headset({.port = srv.session.port(), .frames = 10, .private_key = key2, .expect_h264 = true});
		CHECK(again.error.empty() and again.handshake_state == "client_already_paired");
		srv.wait_disconnect();
		CHECK(has(ask(sock, "headsets"), "\"headsets\":[{\"name\":\"steamac fake headset\""));
	}
	{
		// encryption disabled: no pairing to switch on
		Server srv({.encryption = WivrnConfig::Encryption::disabled, .known_keys_file = keys_file});
		WivrnControl wc(srv.session);
		ControlServer ctl(sock, wc);
		CHECK(field(ask(sock, "status"), "encryption") == "disabled");
		CHECK(has(ask(sock, "pair on"), "\"error\""));
	}
	{
		// "frames-in-flight N|auto": 0-8 or auto reach the pipeline's hook, anything else is refused; no game link = error
		Server srv({.encryption = WivrnConfig::Encryption::disabled, .known_keys_file = keys_file});
		std::vector<uint32_t> got;
		bool linked = true;
		WivrnControl wc(srv.session);
		ControlServer ctl(sock, wc, {.set_frames_in_flight = [&](uint32_t n) {
			                                      if (linked)
				                                      got.push_back(n);
			                                      return linked;
		                                      }});
		CHECK(not has(ask(sock, "frames-in-flight 1"), "\"error\""));
		CHECK(not has(ask(sock, "frames-in-flight 0"), "\"error\""));
		CHECK(not has(ask(sock, "frames-in-flight auto"), "\"error\""));
		CHECK(has(ask(sock, "frames-in-flight 9"), "\"error\""));
		CHECK(has(ask(sock, "frames-in-flight -1"), "\"error\""));
		CHECK(has(ask(sock, "frames-in-flight autox"), "\"error\""));
		CHECK(has(ask(sock, "frames-in-flight 2x"), "\"error\""));
		CHECK((got == std::vector<uint32_t>{1, 0, FramesInFlight::adaptive}));
		linked = false;
		CHECK(has(ask(sock, "frames-in-flight auto"), "no game link"));
	}
	{
		// Malformed / boundary / oversized control commands and unbounded JSON status escaping
		struct MockSession final : VrSession
		{
			bool is_conn = true;
			std::optional<HeadsetInfo> hs;
			void start(SessionListener *) override {}
			void stop() override {}
			bool connected() const override { return is_conn; }
			std::optional<HeadsetInfo> headset() const override { return hs; }
			FrameTiming next_frame_timing() override { return {}; }
			bool views_at(ns, std::array<Pose, 2> &, std::array<Fov, 2> &) override { return false; }
			std::optional<TrackedPose> pose_at(Device, ns) override { return std::nullopt; }
			void submit(const Frame &) override {}
			void haptics(Device, float, float, float) override {}
			void request_idr() override {}
			void send_audio(std::span<const int16_t>) override {}
			void set_microphone(bool) override {}
		};
		struct MockControl final : SessionControl
		{
			MockSession & s;
			uint32_t bps = 50'000'000;
			float hz = 90.f;
			std::vector<uint64_t> apps;
			std::string codec = "hevc\"\\";
			std::optional<Battery> bat;
			explicit MockControl(MockSession & s) : s(s) {}
			VrSession & session() override { return s; }
			std::string protocol() const override { return "mock"; }
			PairingState pairing_state() const override { return PairingState::waiting; }
			std::vector<Param> params() const override { return {}; }
			bool set_pairing(bool) override { return false; }
			std::vector<Peer> paired() const override { return {}; }
			int unpair(const std::string &) override { return 0; }
			uint32_t bitrate_bps() const override { return bps; }
			Counters counters() const override { return {}; }
			bool set_bitrate(uint32_t b) override { bps = b; return true; }
			bool request_refresh_rate(float r) override { hz = r; return true; }
			float refresh_rate() const override { return hz; }
			std::string codec_name() const override { return codec; }
			std::optional<Battery> battery() const override { return bat; }
			bool set_installed_apps(const std::vector<uint64_t> & ids) override { apps = ids; return true; }
		};
		MockSession ms;
		HeadsetInfo hi{};
		hi.eye_width = 1836;
		hi.eye_height = 1924;
		hi.render_eye_width = 1836;
		hi.render_eye_height = 1924;
		hi.preferred_refresh_rate = 90.f;
		// >512 byte headset name and long refresh_rates list + NaN float fields must produce complete, valid JSON
		hi.name = std::string(600, 'H') + "\"TAIL\"";
		hi.refresh_rates.assign(120, 90.f);
		hi.refresh_rates.push_back(std::numeric_limits<float>::quiet_NaN());
		ms.hs = hi;
		MockControl mc(ms);
		mc.bat = SessionControl::Battery{std::numeric_limits<float>::quiet_NaN(), true};
		std::vector<uint32_t> fif;
		double lat_val = std::numeric_limits<double>::infinity();
		ControlServer ctl(sock, mc, {.pipeline_latency_ms = [&] { return lat_val; },
		                             .set_frames_in_flight = [&](uint32_t n) { fif.push_back(n); return true; }});

		auto st = ctl.handle("status");
		CHECK(has(st, "\"name\":\"" + std::string(600, 'H') + "\\\"TAIL\\\"\""));
		CHECK(has(st, "\"codec\":\"hevc\\\"\\\\\""));
		CHECK(has(st, "\"battery\":{\"charge\":0.00,\"charging\":true}"));
		CHECK(has(st, "\"pipeline_ms\":0.00"));
		CHECK(not has(st, "nan") and not has(st, "inf") and st.back() == '}');

		// large finite double (DBL_MAX) must format completely without truncating the closing json
		lat_val = std::numeric_limits<double>::max();
		auto st_big = ctl.handle("status");
		CHECK(has(st_big, "\"idr_requests\":0}") and st_big.back() == '}');
		lat_val = std::numeric_limits<double>::infinity();

		// strict numeric / argument / NUL validation (all of these must error without mutating state)
		for (const char * bad_fif: {"frames-in-flight ", "frames-in-flight  1", "frames-in-flight +1",
		                            "frames-in-flight -0", "frames-in-flight 9999999999999999999999"})
			CHECK(has(ctl.handle(bad_fif), "\"error\""));
		CHECK(fif.empty());

		for (const char * bad_br: {"bitrate ", "bitrate  50", "bitrate +50", "bitrate 401", "bitrate -1",
		                           "bitrate 9999999999999999999999"})
			CHECK(has(ctl.handle(bad_br), "\"error\""));
		CHECK(mc.bps == 50'000'000);

		for (const char * bad_hz: {"refresh ", "refresh  90", "refresh +90", "refresh -90", "refresh 0",
		                           "refresh inf", "refresh infinity", "refresh nan", "refresh 1e999", "refresh 0x1.2p5"})
			CHECK(has(ctl.handle(bad_hz), "\"error\""));
		CHECK(mc.hz == 90.f);
		CHECK(not has(ctl.handle("refresh 72.5"), "\"error\"") and mc.hz == 72.5f);

		for (const char * bad_apps: {"apps \t438100", "apps +438100", "apps 18446744073709551616",
		                             "apps 999999999999999999999999999"})
			CHECK(has(ctl.handle(bad_apps), "\"error\""));
		CHECK(mc.apps.empty());
		CHECK(not has(ctl.handle("apps 18446744073709551615"), "\"error\"") and
		      (mc.apps == std::vector<uint64_t>{std::numeric_limits<uint64_t>::max()}));

		// embedded NUL bytes must be rejected rather than silently terminating strto*
		CHECK(has(ctl.handle(std::string("bitrate 100\0junk", 16)), "\"error\""));
		CHECK(has(ctl.handle(std::string("frames-in-flight 2\0junk", 23)), "\"error\""));
		CHECK(has(ctl.handle(std::string("refresh 120\0junk", 16)), "\"error\""));
		CHECK(has(ctl.handle(std::string("status\0junk", 11)), "\"error\""));
		CHECK(mc.bps == 50'000'000 and fif.empty() and mc.hz == 72.5f);

		// oversized line over real socket (> 1024 bytes) must return error instead of truncating and executing prefix
		mc.apps.clear();
		std::string over = "apps 438100 " + std::string(1020, ' ') + "bogus";
		CHECK(has(ask(sock, over), "request too long") and mc.apps.empty());
		// exact 1024-byte request line still succeeds
		std::string exact = "apps 438100" + std::string(1024 - 11, ' ');
		REQUIRE(exact.size() == 1024);
		CHECK(not has(ask(sock, exact), "\"error\"") and (mc.apps == std::vector<uint64_t>{438100}));
	}
	// Bug #16: UTF-8 sanitization + slowloris shutdown responsiveness
	{
		CHECK(ControlServer::json_string("ok\xff\xfe" "\xce\xb1") == "\"ok\\ufffd\\ufffd\xce\xb1\"");
		std::string slow_sock = dir + "/slow.sock";
		WivrnSession ws({.port = 0, .advertise = false, .known_keys_file = dir + "/known_keys_slow"});
		WivrnControl wc(ws);
		auto ctl = std::make_unique<ControlServer>(slow_sock, wc, ControlServer::Hooks{});
		int fd = socket(AF_UNIX, SOCK_STREAM, 0);
		sockaddr_un a{};
		a.sun_family = AF_UNIX;
		snprintf(a.sun_path, sizeof a.sun_path, "%s", slow_sock.c_str());
		REQUIRE(connect(fd, (sockaddr *)&a, sizeof a) == 0);
		// Send partial request without newline so loop waits on poll
		REQUIRE(send(fd, "stat", 4, 0) == 4);
		std::this_thread::sleep_for(std::chrono::milliseconds(20));
		int64_t t0 = int64_t(clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
		ctl.reset(); // ~ControlServer must break out of client poll quickly (< 500 ms)
		int64_t dt_ms = (int64_t(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) - t0) / 1'000'000;
		CHECK(dt_ms < 500);
		close(fd);
	}
	{
		// DnssdPublisher failure must degrade gracefully without killing TCP/UDP transport
		std::vector<std::string> logs;
		std::mutex log_m;
		Server srv(Server::RawConfig{},
		           {.port = 0,
		            .advertise = true,
		            .bonjour_service_type = "invalid",
		            .encryption = WivrnConfig::Encryption::disabled,
		            .known_keys_file = keys_file,
		            .log = [&](const std::string & s) {
			            std::lock_guard l(log_m);
			            logs.push_back(s);
		            }});
		WivrnControl wc(srv.session);
		ControlServer ctl(sock, wc);
		CHECK(srv.session.advertised_name().empty());
		auto st = ask(sock, "status");
		CHECK(field(st, "bonjour").empty() and has(st, "\"port\":" + std::to_string(srv.session.port())));
		bool logged_fallback = false;
		{
			std::lock_guard l(log_m);
			for (const auto & line : logs)
				if (has(line, "port " + std::to_string(srv.session.port())))
					logged_fallback = true;
		}
		CHECK(logged_fallback);
		auto r = run_fake_headset({.port = srv.session.port(), .frames = 15});
		CHECK(r.error.empty() and r.decoded[0] >= 15);
		srv.wait_disconnect();
	}
	std::filesystem::remove_all(dir);
	return test_result("control");
}
