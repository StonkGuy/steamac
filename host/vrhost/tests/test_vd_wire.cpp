// SPDX-License-Identifier: GPL-3.0-or-later
// Virtual Desktop adapter, offline: pins every protocol fact of src/vd/vd_assumptions.h (a change there must change
// this test), and checks the wire primitives: big-endian control framing, varints, the AES stream wrapper on a socket
// pair, the tracking blob offsets, discovery datagrams and the exact computer record, settings objects, and the
// render-divisor pacing (A1).
#include "check.h"
#include "session/clock.h"
#include "vd/vd_accounts.h"
#include "vd/vd_channel.h"
#include "vd/vd_discovery.h"
#include "vd/vd_session.h"
#include "vd/vd_settings.h"
#include "vd/vd_wire.h"

#include <climits>
#include <cmath>
#include <cstddef>
#include <filesystem>
#include <fstream>
#include <limits>
#include <lz4.h>
#include <set>
#include <stdexcept>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>

using namespace vrhost;
using namespace vrhost::vd;

static void pinned_constants()
{
	// VD-FACT(ports)
	CHECK(default_control_port == 38810 and default_data_port == 38820 and default_video_port == 38830 and
	      default_audio_port == 38840 and default_discovery_port == 38850);
	VdConfig cfg;
	CHECK(cfg.control_port == 38810 and cfg.data_port == 38820 and cfg.video_port == 38830 and cfg.audio_port == 38840 and
	      cfg.discovery_port == 38850);
	// VD-FACT(control-ids)
	CHECK(uint8_t(Msg::peer_info) == 1 and uint8_t(Msg::update_required) == 4 and uint8_t(Msg::update_unavailable) == 5 and
	      uint8_t(Msg::reload_user_settings) == 11 and uint8_t(Msg::user_setting_changed) == 12 and
	      uint8_t(Msg::reload_mobile_settings) == 13 and uint8_t(Msg::mobile_setting_changed) == 14 and
	      uint8_t(Msg::reload_streamer_settings) == 15 and uint8_t(Msg::streamer_setting_changed) == 16 and
	      uint8_t(Msg::restart_stream) == 23 and uint8_t(Msg::force_key_frame) == 24 and uint8_t(Msg::recenter) == 29 and
	      uint8_t(Msg::exit) == 71 and uint8_t(Msg::toggle_vr_passthrough) == 74 and
	      uint8_t(Msg::toggle_performance_overlay) == 77 and uint8_t(Msg::toggle_foveated_streaming) == 79 and
	      uint8_t(Msg::disconnect) == 81 and uint8_t(Msg::wake_up_computer) == 90 and uint8_t(Msg::computer_awaken) == 91);
	// VD-FACT(video-tags, enum-values)
	CHECK(tag_frame == 0 and tag_slice == 1 and tag_video_format_old == 2 and tag_subtitle == 3 and tag_video_format == 4);
	CHECK(uint8_t(Source::desktop) == 0 and uint8_t(Source::vr) == 1);
	CHECK(int(VideoCodec::h264) == 1 and int(VideoCodec::hevc) == 2 and int(VideoCodec::h264_plus) == 5 and
	      int(VideoCodec::hevc_10bit) == 6 and int(VideoCodec::av1) == 10 and int(VideoCodec::av1_10bit) == 11);
	CHECK(int(HmdType::quest3) == 1000 and int(HmdType::quest3s) == 1001 and int(Quality::low) == 0 and int(Quality::potato) == -1);
	CHECK(feature_hevc == 0x40000 and feature_av1 == 0x4000 and feature_hand_tracking == 0x20 and feature_eye_tracking == 0x80);
	// VD-FACT(button-bits)
	CHECK(button_a == 1 and button_b == 2 and button_x == 4 and button_y == 8 and button_right_thumb == 0x10 and
	      button_right_trigger == 0x20 and button_right_grip == 0x40 and button_left_thumb == 0x80 and
	      button_left_trigger == 0x100 and button_left_grip == 0x200 and button_enter == 0x400 and button_back == 0x800);
	CHECK(touch_right_thumbrest == 0x40 and touch_left_thumbrest == 0x200 and touch_left_thumb_up == 0x2000);
	// VD-FACT(settings-keys)
	CHECK(std::string(key_spacewarp) == "UseSpacewarp" and std::string(key_annexb) == "UseAnnexB" and
	      std::string(key_framerate) == "VRFramerate" and std::string(key_hmd_type) == "HmdType" and
	      std::string(key_quality) == "VRGraphicsQuality" and std::string(key_ipd) == "IPD" and
	      std::string(key_fov_left) == "FovLeft" and std::string(key_has_vr) == "HasVR" and
	      std::string(key_active_codec) == "ActiveCodec" and std::string(key_streaming_source) == "StreamingSource");
	// VD-FACT(preset-sizes): Quest 3 Low = render 1728x1824, stream 1152x1216; Medium stream 1408x1536
	CHECK(quest3_render[1].width == 1728 and quest3_render[1].height == 1824 and quest3_stream[1].width == 1152 and
	      quest3_stream[1].height == 1216 and quest3_stream[2].width == 1408 and quest3_stream[8].height == 3584);
	// VD-FACT(bitrate), user decision OS = Windows, VD-FACT(version)
	CHECK(max_bitrate_bps == 200'000'000 and std::string(os_windows) == "Windows");
	CHECK(streamer_version[0] == 1 and streamer_version[1] == 34 and streamer_version[2] == 25 and streamer_version[3] == 0);
	// VD-FACT(audio-format)
	CHECK(audio_rate == 48000 and speaker_channels == 2 and mic_channels == 1 and speaker_packet_bytes == 1152);
	// VD-FACT(connect-now, offer-layout, rsa-padding, framedata-prefix)
	CHECK(connect_now_size == 17 and offer_key_chars == 243 and rsa_block_size == 128 and frame_data_prefix == 12);
	CHECK(frame_data_base == 312 and frame_data_hands == 3344 and frame_data_body == 4632 and frame_data_eye == 4700 and
	      frame_data_face == 4992);
}

static void pinned_layouts()
{
	// VD-FACT(eye-delivery): natural alignment, little-endian, as measured on the official structs
	CHECK(sizeof(RenderPose) == 92 and offsetof(RenderPose, eye) == 4 and offsetof(RenderPose, fov) == 60);
	CHECK(offsetof(FrameMetadata, timestamp_us) == 0 and offsetof(FrameMetadata, frame_index) == 8 and
	      offsetof(FrameMetadata, source) == 12 and offsetof(FrameMetadata, is_sync_frame) == 13 and
	      offsetof(FrameMetadata, is_hdr) == 14 and offsetof(FrameMetadata, frame_time_ms) == 16 and
	      offsetof(FrameMetadata, encode_time_ms) == 24 and offsetof(FrameMetadata, pose) == 28 and
	      offsetof(FrameMetadata, haptic) == 120 and offsetof(FrameMetadata, render_width) == 144 and
	      offsetof(FrameMetadata, data_size) == 152 and sizeof(FrameMetadata) == 160);
	CHECK(sizeof(HapticVibration) == 12 and offsetof(HapticVibration, fovea_x) == 4);
	CHECK(sizeof(SliceHeader) == 16 and offsetof(SliceHeader, stream_index) == 8 and offsetof(SliceHeader, data_size) == 12);
	CHECK(sizeof(VideoFormat) == 112 and offsetof(VideoFormat, codec) == 4 and offsetof(VideoFormat, frame_rate) == 8 and
	      offsetof(VideoFormat, frame_size) == 12 and offsetof(VideoFormat, stream_count) == 20 and
	      offsetof(VideoFormat, bounds) == 24 and offsetof(VideoFormat, more) == 40 and video_format_old_size == 88);
	// little-endian raw copy
	FrameMetadata md;
	md.data_size = 0x01020304;
	auto b = bytes_of(md);
	CHECK(b[152] == 4 and b[153] == 3 and b[154] == 2 and b[155] == 1);
	VideoFormat f;
	f.frame_rate = 72;
	f.stream_count = 2;
	auto vf = video_format_message(f);
	// 1.34.25: the full 112-byte VideoFormat under tag 4 (STEAMAC_VD_OLD_FORMAT=1 sends the 88-byte tag-2 form)
	CHECK(vf.size() == 113 and vf[0] == tag_video_format and vf[1] == 1 and vf[5] == 2 and vf[9] == 72 and vf[21] == 2);

	// VD-FACT(framedata-layout): tracking sample at fixed offsets
	TrackingSample s;
	s.frame_index = 0x11223344;
	s.latency_s = 0.25f;
	s.input.buttons = button_a | button_left_grip;
	s.input.touches = touch_right_thumbrest;
	s.input.trigger[1] = 200;
	s.input.grip[0] = 7;
	s.input.thumb_x[0] = -5;
	s.input.thumb_y[1] = 32767;
	s.head.position = {1, 2, 3};
	s.head.tracked = true;
	s.controller[1].position = {4, 5, 6};
	s.controller[1].tracked = controller_tracked;
	s.controller[0].battery = 80;
	auto raw = encode_tracking(s);
	CHECK(raw.size() == 312);
	float f32;
	int16_t i16;
	CHECK(raw[0] == 0x44 and raw[3] == 0x11);
	CHECK(raw[94] == 0x01 and raw[95] == 0x02 and raw[96] == 0x40 and raw[99] == 200 and raw[100] == 7);
	memcpy(&i16, &raw[102], 2);
	CHECK(i16 == -5);
	memcpy(&i16, &raw[108], 2);
	CHECK(i16 == 32767);
	memcpy(&f32, &raw[120 + 16], 4);
	CHECK(f32 == 1 and raw[172] == 1);
	memcpy(&f32, &raw[244 + 16 + 8], 4);
	CHECK(f32 == 6 and raw[308] == 1 and raw[176 + 65] == 80);
	auto back = decode_tracking(raw);
	CHECK(back and back->frame_index == s.frame_index and back->latency_s == 0.25f and back->input.buttons == s.input.buttons and
	      back->input.thumb_y[1] == 32767 and back->head.tracked and back->controller[1].position.z == 6 and
	      back->controller[1].tracked == controller_tracked and back->size == 312);
	auto big = encode_tracking(s, frame_data_eye);
	CHECK(decode_tracking(big)->size == frame_data_eye);
	CHECK(not decode_tracking(std::span(raw.data(), 311)));
}

static void big_endian_framing()
{
	uint8_t payload[] = {0xaa, 0xbb};
	auto m = control_message(Msg::force_key_frame, payload);
	CHECK((m == std::vector<uint8_t>{24, 0, 0, 0, 2, 0xaa, 0xbb}));
	BeWriter w;
	w.u16(0x0102);
	w.u32(0x03040506);
	w.u64(0x0708090a0b0c0d0eull);
	w.str("hé");
	uint8_t a4[] = {192, 168, 1, 2};
	w.address(a4, 38810);
	CHECK(w.out.size() == 2 + 4 + 8 + 2 + 3 + 1 + 4 + 4);
	CHECK(w.out[0] == 1 and w.out[1] == 2 and w.out[14] == 0 and w.out[15] == 3);
	BeReader r(w.out);
	CHECK(r.u16() == 0x0102 and r.u32() == 0x03040506 and r.u64() == 0x0708090a0b0c0d0eull and r.str() == "hé");
	uint32_t port = 0;
	CHECK((r.address(port) == std::vector<uint8_t>{192, 168, 1, 2}) and port == 38810 and r.left() == 0);
	// VD-FACT(settings-payload): a change is a one-member JSON object
	CHECK(setting_changed_payload("UseSpacewarp", "true") == R"({"UseSpacewarp":true})");
	auto sc = control_message(Msg::mobile_setting_changed, setting_changed_payload("A", "1"));
	CHECK(sc[0] == 14 and sc[4] == 7 and std::string(sc.begin() + 5, sc.end()) == R"({"A":1})");

	std::vector<uint8_t> v;
	put_varint(v, 300);
	CHECK((v == std::vector<uint8_t>{0xac, 0x02}));
	size_t used = 0;
	CHECK(get_varint(v, used) == 300u and used == 2);
	uint8_t cut[] = {0x80};
	CHECK(not get_varint(cut, used));
	for (uint32_t x: {0u, 1u, 127u, 128u, 300u, 16383u, 16384u, 200'000u, 0xffffffffu})
	{
		std::vector<uint8_t> a;
		put_varint(a, x);
		uint8_t b[5];
		size_t n = put_varint(b, x);
		CHECK(n == a.size() and n == varint_size(x) and std::equal(a.begin(), a.end(), b));
	}
}

static void stream_wrapper()
{
	AesKey k = AesKey::random();
	for (bool enc: {false, true})
	{
		int sv[2];
		REQUIRE(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
		Channel a(sv[0]);
		int raw = sv[1];
		if (enc)
			a.encrypt(k);
		std::vector<uint8_t> msg(37, 0x5a);
		CHECK(a.send(msg) and a.send(msg));
		std::vector<uint8_t> wire(256);
		ssize_t n = recv(raw, wire.data(), enc ? 96 : 74, MSG_WAITALL);
		CHECK(recv(raw, wire.data() + n, 16, MSG_DONTWAIT) < 0); // nothing more
		if (not enc)
			CHECK(n == 74 and std::equal(msg.begin(), msg.end(), wire.begin())); // VD-FACT(plain-framing)
		else
		{
			// varint(37) + 37 = 38 -> 48 bytes per chunk; continuous CBC: equal messages, different ciphertext
			CHECK(n == 96);
			CHECK(not std::equal(wire.begin(), wire.begin() + 48, wire.begin() + 48));
			CbcStream d(k, false);
			auto plain = d.update(std::span(wire.data(), 96));
			CHECK(plain[0] == 37 and plain[1] == 0x5a and plain[48] == 37 and plain[49] == 0x5a);
			// the chain over pieces of any length is the chain over their concatenation
			std::vector<uint8_t> piecewise(96 + 16);
			CbcStream e(k, true);
			size_t pos = 0;
			size_t done = 0;
			for (size_t len: {1, 17, 5, 40, 33})
			{
				done += e.update(std::span(plain.data() + pos, len), std::span(piecewise).subspan(done));
				pos += len;
			}
			CHECK(pos == 96 and done == 96 and std::equal(wire.begin(), wire.begin() + 96, piecewise.begin()));
			close(raw);
			// a peer Channel reads what a Channel writes, across chunk boundaries (fresh chains on both sides)
			int sp[2];
			REQUIRE(socketpair(AF_UNIX, SOCK_STREAM, 0, sp) == 0);
			Channel w(sp[0]), b(sp[1]);
			w.encrypt(k);
			b.encrypt(k);
			std::vector<uint8_t> big(5000);
			for (size_t i = 0; i < big.size(); ++i)
				big[i] = uint8_t(i * 7);
			std::thread t([&] { w.send(big); w.send(msg); });
			std::vector<uint8_t> got(5000 + 37);
			CHECK(b.read_exact(got.data(), 100, 2000) and b.read_exact(got.data() + 100, got.size() - 100, 2000));
			t.join();
			CHECK(std::equal(big.begin(), big.end(), got.begin()) and got.back() == 0x5a);
			continue;
		}
		close(raw);
	}
}

// The video channel's frame on the wire (send_video_frame): plain = the frame message then slice 1 exactly as
// frame_message/slice_message build them; encrypted = one chunk per message (varint length + message + padding to
// the block), the padding drawn fresh for every chunk; a peer Channel reads the same bytes back.
static void video_frame_wire()
{
	std::vector<uint8_t> eye0(100 * 1024 + 3), eye1(77 * 1024 + 9);
	for (size_t i = 0; i < eye0.size(); ++i)
		eye0[i] = uint8_t(i * 13 + 1);
	for (size_t i = 0; i < eye1.size(); ++i)
		eye1[i] = uint8_t(i * 29 + 7);
	FrameMetadata md{};
	md.timestamp_us = 0x1122334455667788;
	md.frame_index = 4242;
	md.data_size = int32_t(eye0.size());
	auto frame = frame_message(md, eye0);
	auto slice = slice_message({.timestamp_us = md.timestamp_us, .stream_index = 1, .data_size = int32_t(eye1.size())}, eye1);
	std::vector<uint8_t> expect = frame;
	expect.insert(expect.end(), slice.begin(), slice.end());
	auto aligned = [](size_t msg) {
		std::vector<uint8_t> v;
		put_varint(v, uint32_t(msg));
		return (v.size() + msg + 15) / 16 * 16;
	};
	AesKey k = AesKey::random();
	for (bool enc: {false, true})
	{
		int sv[2];
		REQUIRE(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
		Channel a(sv[0]);
		if (enc)
			a.encrypt(k);
		size_t wire_size = enc ? aligned(frame.size()) + aligned(slice.size()) : expect.size();
		size_t n = 0;
		std::thread t([&] { n = send_video_frame(a, md, eye0, eye1); });
		std::vector<uint8_t> wire(wire_size);
		CHECK(recv(sv[1], wire.data(), wire.size(), MSG_WAITALL) == ssize_t(wire.size()));
		t.join();
		CHECK(n == expect.size() and a.bytes_sent() == wire_size);
		CHECK(recv(sv[1], wire.data(), 1, MSG_DONTWAIT) < 0); // nothing more
		if (not enc)
			CHECK(wire == expect);
		else
		{
			CbcStream d(k, false);
			auto plain = d.update(wire);
			size_t pos = 0;
			for (auto * m: {&frame, &slice})
			{
				size_t used = 0;
				CHECK(get_varint(std::span(plain).subspan(pos), used) == uint32_t(m->size()));
				CHECK(std::equal(m->begin(), m->end(), plain.begin() + pos + used));
				pos += aligned(m->size());
			}
			CHECK(pos == plain.size());
		}
		close(sv[1]);
	}

	// round trip through a peer Channel, several frames (the chain continues across frames and sends)
	int sp[2];
	REQUIRE(socketpair(AF_UNIX, SOCK_STREAM, 0, sp) == 0);
	{
		Channel w(sp[0]), r(sp[1]);
		w.encrypt(k);
		r.encrypt(k);
		std::thread t([&] {
			for (int f = 0; f < 3; ++f)
				send_video_frame(w, md, eye0, eye1);
		});
		for (int f = 0; f < 3; ++f)
		{
			std::vector<uint8_t> got(expect.size());
			CHECK(r.read_exact(got.data(), got.size(), 5000));
			CHECK(got == expect);
		}
		t.join();
		// a small message after the big ones (the channel's buffer is reused, not resized down)
		std::vector<uint8_t> hello{'h', 'i'}, got(2);
		CHECK(w.send(hello) and r.read_exact(got.data(), 2, 2000) and got == hello);
	}

	// random padding: a 2-byte message leaves 13 pad bytes per chunk, never repeated across many sends
	int pp[2];
	REQUIRE(socketpair(AF_UNIX, SOCK_STREAM, 0, pp) == 0);
	Channel pw(pp[0]);
	pw.encrypt(k);
	std::vector<uint8_t> tiny(2, 0xdd);
	constexpr int sends = 1000;
	std::thread ts([&] {
		for (int i = 0; i < sends; ++i)
			pw.send(tiny);
	});
	std::vector<uint8_t> all(sends * 16);
	CHECK(recv(pp[1], all.data(), all.size(), MSG_WAITALL) == ssize_t(all.size()));
	ts.join();
	CbcStream pd(k, false);
	auto plain = pd.update(all);
	std::set<std::vector<uint8_t>> pads;
	size_t zero = 0;
	for (int i = 0; i < sends; ++i)
	{
		CHECK(plain[i * 16] == 2 and plain[i * 16 + 1] == 0xdd and plain[i * 16 + 2] == 0xdd);
		std::vector<uint8_t> pad(plain.begin() + i * 16 + 3, plain.begin() + (i + 1) * 16);
		zero += std::count(pad.begin(), pad.end(), 0);
		pads.insert(pad);
	}
	CHECK(pads.size() == size_t(sends)); // 13 random bytes each: a repeat means reused randomness
	CHECK(zero < size_t(sends) * 13 / 64); // ~1/256 of the bytes expected
	close(pp[1]);
}

// send_messages edge cases: nothing to send leaves a live channel alive; an empty piece; a chunk that needs no
// padding (varint + 15 bytes = one block); more pieces than writev takes at once (IOV_MAX); then a normal message.
static void send_messages_edges()
{
	AesKey k = AesKey::random();
	for (bool enc: {false, true})
	{
		int sv[2];
		REQUIRE(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
		Channel a(sv[0]), b(sv[1]);
		if (enc)
			a.encrypt(k), b.encrypt(k);
		CHECK(a.send_messages({}) and a.bytes_sent() == 0 and not a.closed());

		std::vector<uint8_t> x(7, 0x11), y(8, 0x22);
		std::span<const uint8_t> parts[] = {x, {}, y};
		Channel::Parts no_pad[] = {parts};
		CHECK(a.send_messages(no_pad));
		CHECK(a.bytes_sent() == (enc ? 16u : 15u));

		std::vector<uint8_t> many(1100);
		std::vector<std::span<const uint8_t>> pieces;
		for (size_t i = 0; i < many.size(); ++i)
		{
			many[i] = uint8_t(i * 3);
			pieces.emplace_back(&many[i], 1);
		}
		static_assert(1100 > IOV_MAX);
		Channel::Parts big[] = {pieces};
		CHECK(a.send_messages(big));
		std::vector<uint8_t> hello{'o', 'k'};
		CHECK(a.send(hello));
		CHECK(a.bytes_sent() == (enc ? 16u + 1104u + 16u : 15u + 1100u + 2u));

		std::vector<uint8_t> got(15 + 1100 + 2), expect = x;
		expect.insert(expect.end(), y.begin(), y.end());
		expect.insert(expect.end(), many.begin(), many.end());
		expect.insert(expect.end(), hello.begin(), hello.end());
		CHECK(b.read_exact(got.data(), got.size(), 2000) and got == expect);
	}
}

static void discovery()
{
	AesKey disc = AesKey::random();
	RsaKeyPair rsa(1024);
	CHECK(rsa.public_xml().size() == offer_key_chars and rsa.size() == rsa_block_size);
	// VD-FACT(offer-layout)
	Offer o{.rsa_public_xml = rsa.public_xml(), .platform = 1, .account = "acc"};
	auto plain = encode_offer(o);
	CHECK(plain.size() == 243 + 2 + 3 and plain[243] == 0 and plain[244] == 1 and plain.back() == 'c');
	auto p = parse_offer(plain);
	CHECK(p and p->rsa_public_xml == o.rsa_public_xml and p->platform == 1 and p->account == "acc");
	auto bare = parse_offer(encode_offer({.rsa_public_xml = o.rsa_public_xml, .account = "x"}));
	CHECK(bare and not bare->platform and bare->account == "x");
	CHECK(not parse_offer(std::vector<uint8_t>(250, 'x')));
	// VD-FACT(discovery-cipher): chunk format, no PKCS#7; several chunks concatenate
	auto wrapped = wrap_offer(disc, o);
	CHECK(wrapped.size() == 256); // varint(248) = 2 bytes + 248 -> 250 -> 256
	CHECK(unwrap_offer(disc, wrapped)->account == "acc");
	CHECK(not unwrap_offer(AesKey::random(), wrapped));
	std::vector<uint8_t> parts[] = {std::vector<uint8_t>(plain.begin(), plain.begin() + 243),
	                                std::vector<uint8_t>(plain.begin() + 243, plain.end())};
	auto two = chunk_wrap(disc, parts);
	CHECK(two.size() == 256 + 16 and chunk_unwrap(disc, two) == plain and unwrap_offer(disc, two)->platform == 1);
	CHECK(not chunk_unwrap(disc, std::span(two.data(), 20)));

	// VD-FACT(connect-now): plain
	ConnectNow c;
	c.connection_id[0] = 9;
	c.platform = 3;
	auto cn = encode_connect_now(c);
	CHECK(cn.size() == 17 and cn[0] == 9 and cn[16] == 3 and parse_connect_now(cn)->connection_id[0] == 9);

	// VD-FACT(record-schema): the exact DataContract form (golden from the stock .NET serializer on our own mirror)
	ComputerRecord rec;
	rec.id = "id-1";
	rec.name = "Mac";
	rec.description = "desc";
	rec.adapters = {{.ip = "192.168.1.10", .mac = "AA-BB-CC-DD-EE-FF", .wireless = true}};
	rec.channel_key.key.fill(0);
	rec.channel_key.iv.fill(0);
	CHECK(encode_record(rec) ==
	      R"(<Computer xmlns="http://schemas.datacontract.org/2004/07/VirtualDesktop.Interfaces" xmlns:i="http://www.w3.org/2001/XMLSchema-instance">)"
	      R"(<AllowRemoteConnections>false</AllowRemoteConnections><ConnectionID>AAAAAAAAAAAAAAAAAAAAAA==</ConnectionID>)"
	      R"(<Description>desc</Description><EncryptLocalTraffic>true</EncryptLocalTraffic><EncryptRemoteTraffic>true</EncryptRemoteTraffic>)"
	      R"(<ID>id-1</ID><IV>AAAAAAAAAAAAAAAAAAAAAA==</IV><Key>AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=</Key><Name>Mac</Name>)"
	      R"(<OS>Windows</OS><PrivateAdapters><NetworkAdapter><IPAddresString>192.168.1.10</IPAddresString><IsGigabit>false</IsGigabit>)"
	      R"(<IsUsb>false</IsUsb><IsWireless>true</IsWireless><MACAddresString>AA-BB-CC-DD-EE-FF</MACAddresString></NetworkAdapter>)"
	      R"(</PrivateAdapters><Region>Europe</Region><StreamerVersion xmlns:a="http://schemas.datacontract.org/2004/07/System">)"
	      R"(<a:_Build>25</a:_Build><a:_Major>1</a:_Major><a:_Minor>34</a:_Minor><a:_Revision>0</a:_Revision></StreamerVersion></Computer>)");
	rec.name = "Mac <&>";
	rec.channel_key = AesKey::random();
	random_bytes(rec.connection_id);
	auto back = parse_record(encode_record(rec));
	CHECK(back and back->name == "Mac <&>" and back->adapters.size() == 1 and back->adapters[0].wireless and
	      back->channel_key.key == rec.channel_key.key and back->connection_id == rec.connection_id and
	      back->version[1] == 34 and back->os == "Windows");

	// VD-FACT(reply-layout, rsa-padding): OAEP block of a wrapper key, then the record under that key
	auto reply = encode_reply(rsa.public_xml(), rec);
	REQUIRE(reply);
	CHECK(reply->size() > 128 and (reply->size() - 128) % 16 == 0);
	auto r = parse_reply(*reply, [&](std::span<const uint8_t> b) { return rsa.decrypt(b); });
	CHECK(r and r->channel_key.iv == rec.channel_key.iv and r->name == rec.name);
	RsaKeyPair big(2048);
	CHECK(not encode_reply(big.public_xml(), rec)); // the Streamer copies exactly 128 bytes: 1024-bit keys only
	CHECK(not rsa_encrypt("<RSAKeyValue>junk</RSAKeyValue>", plain));
	CHECK(base64(std::vector<uint8_t>{1, 2, 3, 4}) == "AQIDBA==" and unbase64("AQIDBA==") == std::vector<uint8_t>({1, 2, 3, 4}));
	CHECK(unbase64("AQ==") == std::vector<uint8_t>({1}));
	CHECK(not unbase64("====") and not unbase64("=AAA") and not unbase64("A===") and not unbase64("AA=A") and
	      not unbase64("AA==AA==") and not unbase64("    ") and not unbase64("    AA==") and not unbase64("!!!!"));
}

static void settings()
{
	Settings s;
	CHECK(s.parse(R"( { "A" : 1.5, "B":"x\"y", "C": {"n":[1,{"z":"}"}]}, "D": true, "E": null } )"));
	CHECK(s.number("A") == 1.5 and s.string("B") == "x\"y" and s.boolean("D") == true and s.raw("E") == "null");
	CHECK(s.raw("C") == R"({"n":[1,{"z":"}"}]})");
	CHECK(not s.number("B") and not s.boolean("A"));
	s.set_raw("A", "2");
	s.set("F", std::string("q"));
	Settings t;
	CHECK(t.parse(s.to_json()) and t.number("A") == 2 and t.string("F") == "q" and t.raw("C") == s.raw("C"));
	CHECK(not t.parse("[1]") and not t.parse("{\"a\":}") and t.number("A") == 2);
	CHECK(t.parse("{}") and t.empty());
	Settings change;
	CHECK(change.parse(R"({"UseSpacewarp":true})"));
	t.merge(change);
	CHECK(t.boolean("UseSpacewarp") == true);
}

// A1: render divisor 2 -> wake-ups two display periods apart, display period stays the panel's.
static void pacing()
{
	for (auto mode: {VdConfig::Spacewarp::off, VdConfig::Spacewarp::on})
	{
		VdSession s({.spacewarp = mode});
		uint32_t d = mode == VdConfig::Spacewarp::on ? 2 : 1;
		CHECK(s.render_divisor() == d);
		std::vector<FrameTiming> t;
		for (int i = 0; i < 12; ++i)
			t.push_back(s.next_frame_timing());
		double period = 1e9 / 72; // VD-FACT(ssw-cadence): Quest-class default 72 Hz
		CHECK(std::abs(t[0].display_period - period) < 1000 and t[5].render_divisor == d);
		double mean = double(t.back().wake_up - t[1].wake_up) / (t.size() - 2);
		printf("pacing: divisor %u, mean frame interval %.2f ms (display period %.2f ms)\n", d, mean / 1e6, period / 1e6);
		CHECK(std::abs(mean - d * period) < 0.05 * d * period); // the grid itself, not sleep accuracy
		CHECK(t[3].frame_id == t[2].frame_id + 1 and t[3].predicted_display > t[3].wake_up);
		CHECK(now_ns() - t.back().wake_up < ns(d * period) + 5'000'000);
	}
}

static void malformed_wire()
{
	// varint bounds, overflow past 32 bits, truncation, and round-trip boundaries
	size_t used = 99;
	CHECK(not get_varint({}, used) and used == 0);
	for (uint32_t val: {0u, 1u, 0x7fu, 0x80u, 0x3fffu, 0x4000u, 0x7fffffffu, 0xffffffffu})
	{
		std::vector<uint8_t> enc;
		put_varint(enc, val);
		enc.push_back(0xee); // trailing byte must be ignored and reflected in used
		size_t u = 0;
		auto dec = get_varint(enc, u);
		CHECK(dec == val and u == enc.size() - 1);
	}
	// 5th byte carrying bits >= 32 (0x10..0x7f) must be rejected instead of truncating to uint32_t
	for (std::vector<uint8_t> bad: {
	             std::vector<uint8_t>{0x80, 0x80, 0x80, 0x80, 0x10},
	             std::vector<uint8_t>{0xff, 0xff, 0xff, 0xff, 0x7f},
	             std::vector<uint8_t>{0x81, 0x80, 0x80, 0x80, 0x70},
	             std::vector<uint8_t>{0x80, 0x80, 0x80, 0x80, 0x80},
	             std::vector<uint8_t>{0x80, 0x80, 0x80, 0x80, 0x80, 0x01},
	             std::vector<uint8_t>{0x80, 0x80, 0x80, 0x80},
	     })
	{
		used = 77;
		CHECK(not get_varint(bad, used) and used == 0);
	}

	// BeReader / BeWriter bounds and truncated payload checks
	auto throws = [](auto fn) {
		try
		{
			fn();
			return false;
		}
		catch (const std::runtime_error &)
		{
			return true;
		}
	};
	CHECK(throws([] { BeReader(std::span<const uint8_t>{}).u8(); }));
	CHECK(throws([] { uint8_t b[] = {1}; BeReader(b).u16(); }));
	CHECK(throws([] { uint8_t b[] = {1, 2, 3}; BeReader(b).u32(); }));
	CHECK(throws([] { uint8_t b[] = {1, 2, 3, 4, 5, 6, 7}; BeReader(b).u64(); }));
	CHECK(throws([] { uint8_t b[] = {1}; BeReader(b).raw(std::numeric_limits<size_t>::max()); }));
	// string claiming 65535 bytes on a 4-byte span throws before allocating
	CHECK(throws([] { uint8_t b[] = {0xff, 0xff, 'a', 'b'}; BeReader(b).str(); }));
	// bad address family, truncated address, truncated port
	CHECK(throws([] { uint8_t b[] = {5, 1, 2, 3, 4, 0, 0, 0, 1}; uint32_t p = 0; BeReader(b).address(p); }));
	CHECK(throws([] { uint8_t b[] = {4, 1, 2, 3}; uint32_t p = 0; BeReader(b).address(p); }));
	CHECK(throws([] { uint8_t b[] = {4, 1, 2, 3, 4, 0, 1, 2}; uint32_t p = 0; BeReader(b).address(p); }));
	CHECK(throws([] { uint8_t b[17] = {16}; uint32_t p = 0; BeReader(b).address(p); }));
	CHECK(throws([] { BeWriter w; w.str(std::string(0x10000, 'a')); }));
	CHECK(throws([] { BeWriter w; uint8_t a[5]{}; w.address(a, 1); }));

	// from_bytes short buffers
	CHECK(throws([] { std::vector<uint8_t> s(sizeof(FrameMetadata) - 1); (void)from_bytes<FrameMetadata>(s); }));
	CHECK(throws([] { std::vector<uint8_t> s(sizeof(SliceHeader) - 1); (void)from_bytes<SliceHeader>(s); }));
	CHECK(throws([] { std::vector<uint8_t> s(sizeof(VideoFormat) - 1); (void)from_bytes<VideoFormat>(s); }));

	// decode_tracking boundaries and non-finite/extreme fields
	CHECK(not decode_tracking({}));
	CHECK(not decode_tracking(std::vector<uint8_t>(frame_data_base - 1)));
	{
		TrackingSample s;
		s.frame_index = std::numeric_limits<int32_t>::min();
		s.latency_s = std::numeric_limits<float>::quiet_NaN();
		s.head.position = {std::numeric_limits<float>::infinity(), 0, -std::numeric_limits<float>::infinity()};
		auto raw = encode_tracking(s, 8192);
		auto dec = decode_tracking(raw);
		REQUIRE(dec);
		CHECK(dec->frame_index == std::numeric_limits<int32_t>::min());
		CHECK(std::isnan(dec->latency_s) and std::isinf(dec->head.position.x));
		CHECK(dec->size == 8192);
	}

	// parse_game_id & parse_games bounds
	for (size_t len = 0; len < 9; ++len)
		CHECK(not parse_game_id(std::vector<uint8_t>(len, 1)));
	{
		auto max_id = game_id_payload(GamePlatform::viveport, std::numeric_limits<uint64_t>::max());
		auto g = parse_game_id(max_id);
		CHECK(g and g->platform == GamePlatform::viveport and g->id == std::numeric_limits<uint64_t>::max());
	}
	CHECK(not parse_games({}));
	CHECK(not parse_games(std::vector<uint8_t>{0}));
	CHECK(parse_games(std::vector<uint8_t>{0, 0})->empty());
	CHECK(not parse_games(std::vector<uint8_t>{0, 1})); // missing entry
	CHECK(not parse_games(std::vector<uint8_t>{0xff, 0xff})); // claims 65535 entries in 2 bytes
	{
		auto valid = games_payload(std::vector<GameEntry>{{GamePlatform::steam, 438100, true}});
		REQUIRE(valid.size() == 12);
		CHECK(parse_games(valid)->size() == 1);
		CHECK(not parse_games(std::span(valid.data(), valid.size() - 1)));
		valid.push_back(0);
		CHECK(not parse_games(valid)); // trailing byte rejected
	}

	// encrypted chunk_unwrap with overflowing 5-byte varint or oversized chunk length must return nullopt
	{
		AesKey k = AesKey::random();
		CbcStream enc(k, true);
		std::vector<uint8_t> block(16, 0);
		// varint 2^32 (overflow)
		block[0] = 0x80;
		block[1] = 0x80;
		block[2] = 0x80;
		block[3] = 0x80;
		block[4] = 0x10;
		CHECK(not chunk_unwrap(k, enc.update(block)));
		// oversized chunk length (> available bytes and max_chunk_bytes)
		std::vector<uint8_t> oversized(16, 0);
		oversized[0] = 0xff;
		oversized[1] = 0xff;
		oversized[2] = 0xff;
		oversized[3] = 0xff;
		oversized[4] = 0x0f; // UINT32_MAX
		CbcStream enc2(k, true);
		CHECK(not chunk_unwrap(k, enc2.update(oversized)));
		// non-block-aligned or empty ciphertext
		CHECK(not chunk_unwrap(k, {}));
		CHECK(not chunk_unwrap(k, std::vector<uint8_t>(17, 0)));
	}

	// encrypted Channel::next_chunk must reject overflowing varint and >64 MiB chunk lengths and mark channel closed
	{
		auto check_reject = [](std::span<const uint8_t> hdr) {
			AesKey k = AesKey::random();
			int sv[2];
			REQUIRE(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
			Channel reader(sv[0]);
			reader.encrypt(k);
			std::vector<uint8_t> block(16, 0);
			std::copy(hdr.begin(), hdr.end(), block.begin());
			CbcStream enc(k, true);
			auto ct = enc.update(block);
			ssize_t wr = send(sv[1], ct.data(), ct.size(), 0);
			CHECK(wr == ssize_t(ct.size()));
			uint8_t byte = 0;
			CHECK(not reader.read_exact(&byte, 1, 500));
			CHECK(reader.closed());
			close(sv[1]);
		};
		const uint8_t ovf[] = {0x80, 0x80, 0x80, 0x80, 0x10};       // 2^32 (varint overflow)
		const uint8_t over64m[] = {0x81, 0x80, 0x80, 0x20};           // (64u << 20) + 1
		const uint8_t max32[] = {0xff, 0xff, 0xff, 0xff, 0x0f};       // UINT32_MAX
		check_reject(ovf);
		check_reject(over64m);
		check_reject(max32);
	}

	// LZ4_decompress_safe bounds on corrupt payload into fixed frame_data_face buffer
	{
		std::vector<uint8_t> out(frame_data_face);
		std::vector<uint8_t> junk{0xff, 0xff, 0xff, 0xff, 0x00};
		CHECK(LZ4_decompress_safe((const char *)junk.data(), (char *)out.data(), int(junk.size()), int(out.size())) < 0);
	}
}

int main()
{
	pinned_constants();
	pinned_layouts();
	big_endian_framing();
	stream_wrapper();
	video_frame_wire();
	send_messages_edges();
	discovery();
	settings();
	malformed_wire();
	pacing();
	// Zero-length encrypted chunk rejected cleanly without hanging (Bug #13)
	{
		int sv[2];
		REQUIRE(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
		AesKey k = AesKey::random();
		Channel reader(sv[0]);
		reader.encrypt(k);
		std::vector<uint8_t> zero_chunk(16, 0x77);
		zero_chunk[0] = 0; // varint length = 0
		CbcStream enc(k, true);
		auto ct = enc.update(zero_chunk);
		REQUIRE(send(sv[1], ct.data(), ct.size(), 0) == ssize_t(ct.size()));
		uint8_t byte = 0;
		CHECK(not reader.read_exact(&byte, 1, 200));
		CHECK(reader.closed());
		close(sv[1]);
	}
	// Settings rejects NaN/Inf and unescape advances search offset (Bug #13)
	{
		Settings st;
		st.set_raw("NaNKey", "NaN");
		st.set_raw("InfKey", "inf");
		st.set_raw("OkKey", "72");
		CHECK(not st.number("NaNKey").has_value());
		CHECK(not st.number("InfKey").has_value());
		CHECK(st.number("OkKey") == 72.0);
		ComputerRecord cr;
		cr.id = "1234";
		cr.name = "A&lt;B&C<D>E&amp;";
		cr.description = "d";
		cr.channel_key = AesKey::random();
		auto decoded = parse_record(encode_record(cr));
		CHECK(decoded and decoded->name == cr.name);
	}
	// Buffered Channel RX: coalesced multi-chunk arrivals across split/large reads + timeout with partial data
	{
		int sv[2];
		REQUIRE(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
		AesKey k = AesKey::random();
		Channel writer(sv[0]), reader(sv[1]);
		writer.encrypt(k);
		reader.encrypt(k);
		std::vector<uint8_t> small_msg(47, 0x3a);
		std::vector<uint8_t> big_msg(18000, 0x5c);
		for (size_t i = 0; i < big_msg.size(); ++i)
			big_msg[i] = uint8_t(i * 131 + 7);
		bool wr_ok = false;
		std::thread wt([&] {
			wr_ok = writer.send(small_msg) and writer.send(big_msg) and writer.send(small_msg);
		});
		std::vector<uint8_t> got_s1(small_msg.size()), got_big(big_msg.size()), got_s2(small_msg.size());
		CHECK(reader.read_exact(got_s1.data(), got_s1.size(), 1000));
		CHECK(reader.read_exact(got_big.data(), got_big.size(), 1000));
		CHECK(reader.read_exact(got_s2.data(), got_s2.size(), 1000));
		wt.join();
		CHECK(wr_ok);
		CHECK(got_s1 == small_msg and got_big == big_msg and got_s2 == small_msg);
		uint8_t extra = 0;
		CHECK(not reader.read_exact(&extra, 1, 30));
		CHECK(not reader.closed());
	}
	// VD 1.34.25 signed discovery offers + AccountStore resilience and migration
	{
		RsaKeyPair kp(1024);
		std::string xml = kp.public_xml();
		AesKey disc = AesKey::random();
		uint32_t rng = 0x13579BDFu;
		for (int iter = 0; iter < 16; ++iter)
		{
			std::vector<uint8_t> raw(xml.begin(), xml.end());
			raw.push_back(1);
			for (int i = 0; i < 256; ++i)
			{
				rng = rng * 1664525u + 1013904223u;
				uint8_t byte = uint8_t(rng >> 24);
				if (iter == 0 and i == 0)
					byte = 0x00;
				if (iter == 1 and i == 5)
					byte = '\n';
				if (iter == 2 and i == 7)
					byte = '\t';
				raw.push_back(byte);
			}
			raw.push_back(1);
			raw.push_back(34);
			uint8_t plat = uint8_t((iter % 4) + 1);
			raw.push_back(plat);
			std::string acct = "SignedUser_" + std::to_string(iter);
			raw.insert(raw.end(), acct.begin(), acct.end());
			if (iter % 2 == 0)
			{
				raw.push_back(' ');
				raw.push_back('\0');
			}
			auto parsed = parse_offer(raw);
			CHECK(parsed and parsed->platform == plat and parsed->account == acct);

			std::vector<uint8_t> parts[] = {raw};
			auto wrapped = chunk_wrap(disc, parts);
			auto unwrapped = unwrap_offer(disc, wrapped);
			CHECK(unwrapped and unwrapped->platform == plat and unwrapped->account == acct);
		}
		const std::string bad_offers[] = {
		        "", "bad\ruser", "bad\nuser", "bad\tuser", std::string("bad\0user", 8), std::string("   \0\r\n", 6),
		};
		for (const std::string & bad: bad_offers)
		{
			std::vector<uint8_t> raw(xml.begin(), xml.end());
			raw.push_back(0);
			raw.push_back(1);
			raw.insert(raw.end(), bad.begin(), bad.end());
			CHECK(not parse_offer(raw).has_value());
		}

		std::filesystem::path acct_path =
		        "/tmp/test_steamac_vd_accounts_" + std::to_string(getpid()) + ".tsv";
		::unlink(acct_path.c_str());
		{
			std::ofstream f(acct_path, std::ios::binary | std::ios::trunc);
			f << "not_a_num\t12345\tBadLine\n";
			f << "1\tnot_ts\tBadTs\n";
			f << "999999\t123\tOverflowPlat\n";
			f << "missing_tabs\n";
			f << "0\t1700000000\t";
			f.put(1);
			for (int i = 0; i < 256; ++i)
				f.put(char((i % 200) + 32));
			f.put(1);
			f.put(34);
			f.put(3);
			f << "MigratedUser\n";
			f << "0\t1700000001\t";
			f.put(1);
			for (int i = 0; i < 258; ++i)
				f.put(char(0x21));
			f.put(2);
			f << "\xFF\xFE" "BadUtf8\n";
			f << "2\t1700000002\tCleanUser\n";
		}
		AccountStore store(acct_path);
		auto all = store.list();
		CHECK(all.size() == 2);
		CHECK(store.allowed(3, "MigratedUser"));
		CHECK(store.allowed(2, "CleanUser"));
		auto all2 = store.list();
		CHECK(all2.size() == 2 and all2[0].platform == 3 and all2[0].name == "MigratedUser");

		store.allow(1, "");
		store.allow(1, "bad\tname");
		store.allow(1, "bad\nname");
		store.allow(1, "bad\rname");
		store.allow(1, std::string("bad\0name", 8));
		CHECK(store.list().size() == 2);
		::unlink(acct_path.c_str());
	}

	// Port conflict on listen_tcp / bind_udp names Virtual Desktop Streamer.
	{
		uint16_t tcp_port = 0, dummy = 0;
		int fd = listen_tcp(0, tcp_port);
		REQUIRE(fd >= 0 and tcp_port > 0);
		bool threw = false;
		try
		{
			(void)listen_tcp(tcp_port, dummy);
		}
		catch (const std::runtime_error & e)
		{
			threw = std::string(e.what()).find("Virtual Desktop Streamer") != std::string::npos;
		}
		close(fd);
		CHECK(threw);

		uint16_t udp_port = 0;
		int ufd = bind_udp(0, udp_port);
		REQUIRE(ufd >= 0 and udp_port > 0);
		bool udp_threw = false;
		try
		{
			(void)bind_udp(udp_port, dummy);
		}
		catch (const std::runtime_error & e)
		{
			udp_threw = std::string(e.what()).find("Virtual Desktop Streamer") != std::string::npos;
		}
		close(ufd);
		CHECK(udp_threw);
	}
	return test_result("vd_wire");
}
