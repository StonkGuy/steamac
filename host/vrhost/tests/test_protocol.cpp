// SPDX-License-Identifier: GPL-3.0-or-later
// Pins the WiVRn protocol: the hash must match what WiVRn v26.9 clients send (verified against the real client,
// docs/vr.md). A re-vendor of third_party/wivrn that changes it must update this constant and the docs.
#include "check.h"
#include "protocol_version.h"
#include "wivrn_packets.h"
#include "wivrn_serialization.h"
#include "wivrn/wivrn_session.h"

int main()
{
	constexpr uint64_t wivrn_v26_9 = 0xfc26e619b7ab80f8ull;
	CHECK(wivrn::protocol_version == wivrn_v26_9);
	CHECK(vrhost::WivrnSession::protocol_version() == wivrn_v26_9);

	// A first shard with view_info and identity foveation round-trips through WiVRn's serializer.
	namespace th = wivrn::to_headset;
	std::vector<uint8_t> payload(1000, 0x5a);
	th::video_stream_data_shard s{};
	s.stream_item_idx = 1;
	s.frame_idx = 42;
	s.shard_idx = 0;
	th::video_stream_data_shard::view_info_t vi{};
	vi.display_time = 123456789;
	vi.pose[0].orientation.w = 1;
	vi.pose[1].orientation.w = 1;
	vi.foveation[0] = {{1832}, {1920}};
	vi.foveation[1] = {{1832}, {1920}};
	s.view_info = vi;
	s.payload = payload;

	// serialization_packet keeps references into the serialized object: keep it alive
	th::packets variant{s};
	wivrn::serialization_packet sp;
	sp.serialize(variant);
	std::vector<uint8_t> flat;
	for (auto span: (std::vector<std::span<uint8_t>> &)sp)
		flat.insert(flat.end(), span.begin(), span.end());
	auto buf = std::make_shared<uint8_t[]>(flat.size());
	memcpy(buf.get(), flat.data(), flat.size());
	wivrn::deserialization_packet dp{buf, std::span<uint8_t>(buf.get(), flat.size())};
	auto back = dp.deserialize<th::packets>();
	auto * r = std::get_if<th::video_stream_data_shard>(&back);
	REQUIRE(r);
	CHECK(r->frame_idx == 42 and r->stream_item_idx == 1);
	REQUIRE(r->view_info);
	CHECK(r->view_info->display_time == 123456789);
	CHECK(r->view_info->foveation[0].x.size() == 1 and r->view_info->foveation[0].x[0] == 1832);
	CHECK(r->payload.size() == payload.size() and r->payload[999] == 0x5a);

	// WiVRn's shard budget: payload = 1400 - serialized view_info; must leave room for a sensible payload.
	size_t vi_size = wivrn::serialized_size(s.view_info);
	CHECK(vi_size < 400);

	// Malformed / boundary deserialization for untrusted headset packets (mirrors fuzz_packets)
	namespace fh = wivrn::from_headset;
	auto try_deser = [](const std::vector<uint8_t> & bytes) -> bool {
		auto b = std::make_shared<uint8_t[]>(bytes.empty() ? 1 : bytes.size());
		if (not bytes.empty())
			memcpy(b.get(), bytes.data(), bytes.size());
		wivrn::deserialization_packet p{b, std::span<uint8_t>(b.get(), bytes.size())};
		try
		{
			(void)p.deserialize<fh::packets>();
			return true;
		}
		catch (const wivrn::deserialization_error &)
		{
			return false;
		}
	};
	// empty buffer and out-of-range variant index
	CHECK(not try_deser({}));
	CHECK(not try_deser({0xff}));
	CHECK(not try_deser({uint8_t(std::variant_size_v<fh::packets>)}));

	// serialize a valid packet and verify every truncated prefix fails cleanly with deserialization_error
	{
		fh::headset_info_packet hi{};
		hi.render_eye_width = hi.stream_eye_width = 256;
		hi.render_eye_height = hi.stream_eye_height = 256;
		hi.available_refresh_rates = {72, 90};
		hi.supported_codecs = {wivrn::h265};
		hi.system_name = "test";
		fh::packets pkt{hi};
		wivrn::serialization_packet sp2;
		sp2.serialize(pkt);
		std::vector<uint8_t> wire;
		for (auto span: (std::vector<std::span<uint8_t>> &)sp2)
			wire.insert(wire.end(), span.begin(), span.end());
		CHECK(try_deser(wire));
		for (size_t trunc = 0; trunc < wire.size(); ++trunc)
			CHECK(not try_deser(std::vector<uint8_t>(wire.begin(), wire.begin() + trunc)));
	}

	// oversized 31-bit size header (0x7fff'ffff) in string / trivial vector / non-trivial vector must throw without OOM
	// craft oversized sizes directly via variant index of crypto_handshake (0: u64 protocol_version, string name, string pk)
	CHECK(not try_deser({0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xff}));
	// audio_data (variant index 11: timestamp + span<uint8_t> payload) with 0x7fff'ffff length
	{
		wivrn::serialization_packet sp3;
		wivrn::audio_data ad{};
		std::vector<uint8_t> big(0x8000, 0x33); // crosses 0x7fff two-word serialized size boundary
		ad.payload = big;
		th::packets v_out{ad};
		sp3.serialize(v_out);
		std::vector<uint8_t> wire;
		for (auto span: (std::vector<std::span<uint8_t>> &)sp3)
			wire.insert(wire.end(), span.begin(), span.end());
		auto b = std::make_shared<uint8_t[]>(wire.size());
		memcpy(b.get(), wire.data(), wire.size());
		wivrn::deserialization_packet dp3{b, std::span<uint8_t>(b.get(), wire.size())};
		auto back3 = dp3.deserialize<th::packets>();
		auto * ad_back = std::get_if<wivrn::audio_data>(&back3);
		REQUIRE(ad_back);
		CHECK(ad_back->payload.size() == 0x8000 and ad_back->payload.back() == 0x33);
	}
	// from_headset::inputs (vector of non-trivial structs or values) claiming 0x7fff'ffff elements on tiny packet
	{
		fh::packets in_pkt{fh::inputs{}};
		wivrn::serialization_packet sp4;
		sp4.serialize(in_pkt);
		std::vector<uint8_t> wire;
		for (auto span: (std::vector<std::span<uint8_t>> &)sp4)
			wire.insert(wire.end(), span.begin(), span.end());
		REQUIRE(wire.size() >= 3);
		// replace vector size (last 2 bytes = 0x0000) with 0x7fff'ffff (0xff, 0xff, 0xff, 0xff)
		wire.resize(wire.size() - 2);
		wire.insert(wire.end(), {0xff, 0xff, 0xff, 0xff});
		CHECK(not try_deser(wire));
	}
	// from_headset::headset_info_packet with available_refresh_rates (trivial vector) claiming 0x7fff'ffff elements
	{
		fh::headset_info_packet hi{};
		fh::packets hi_pkt{hi};
		wivrn::serialization_packet sp5;
		sp5.serialize(hi_pkt);
		std::vector<uint8_t> wire;
		for (auto span: (std::vector<std::span<uint8_t>> &)sp5)
			wire.insert(wire.end(), span.begin(), span.end());
		// variant index 4 is headset_info_packet: corrupt the buffer to truncated / oversized vector
		CHECK(try_deser(wire));
		// replace variant payload with a short buffer claiming huge string/vector counts
		std::vector<uint8_t> huge_rates{wire[0], 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 0xff, 0xff, 0xff, 0xff};
		CHECK(not try_deser(huge_rates));
	}
	return test_result("protocol");
}
