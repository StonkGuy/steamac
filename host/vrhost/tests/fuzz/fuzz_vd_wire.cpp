// SPDX-License-Identifier: GPL-3.0-or-later
// libFuzzer target: Virtual Desktop untrusted wire parsers (varint, BeReader, tracking, games, structs,
// discovery offer/reply/record, Settings JSON, encrypted chunk_unwrap, bounded LZ4 decompression).
// Build via CMake with -DVRHOST_FUZZ=ON or link against libvrhost-core.a + libvd-lz4.a.
#include "vd/vd_crypto.h"
#include "vd/vd_discovery.h"
#include "vd/vd_settings.h"
#include "vd/vd_wire.h"

#include <lz4.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <span>
#include <string>
#include <vector>

extern "C" int LLVMFuzzerTestOneInput(const uint8_t * data, size_t size)
{
	std::span<const uint8_t> b(data, size);

	size_t used = 0;
	(void)vrhost::vd::get_varint(b, used);
	(void)vrhost::vd::decode_tracking(b);
	(void)vrhost::vd::parse_game_id(b);
	(void)vrhost::vd::parse_games(b);
	(void)vrhost::vd::parse_offer(b);
	(void)vrhost::vd::parse_connect_now(b);

	try
	{
		(void)vrhost::vd::from_bytes<vrhost::vd::FrameMetadata>(b);
	}
	catch (const std::exception &)
	{
	}
	try
	{
		(void)vrhost::vd::from_bytes<vrhost::vd::SliceHeader>(b);
	}
	catch (const std::exception &)
	{
	}
	try
	{
		(void)vrhost::vd::from_bytes<vrhost::vd::VideoFormat>(b);
	}
	catch (const std::exception &)
	{
	}

	try
	{
		vrhost::vd::BeReader r(b);
		uint32_t port = 0;
		switch (size ? (data[0] & 3) : 0)
		{
			case 0:
				(void)r.u8();
				(void)r.u16();
				(void)r.u32();
				(void)r.u64();
				break;
			case 1:
				(void)r.str();
				break;
			case 2:
				(void)r.address(port);
				break;
			default:
				(void)r.raw(r.u16());
				break;
		}
	}
	catch (const std::exception &)
	{
	}

	std::string text(reinterpret_cast<const char *>(data), size);
	vrhost::vd::Settings settings;
	if (settings.parse(text))
	{
		(void)settings.to_json();
		for (auto & k: {vrhost::vd::key_hmd_type, vrhost::vd::key_ipd, vrhost::vd::key_spacewarp, vrhost::vd::key_fov_left})
		{
			(void)settings.number(k);
			(void)settings.boolean(k);
			(void)settings.string(k);
			(void)settings.raw(k);
		}
	}
	(void)vrhost::vd::parse_record(text);

	static const vrhost::vd::AesKey fixed_key{};
	(void)vrhost::vd::chunk_unwrap(fixed_key, b);

	if (size > 0 and size <= (1u << 20))
	{
		std::vector<uint8_t> out(vrhost::vd::frame_data_face);
		(void)LZ4_decompress_safe(reinterpret_cast<const char *>(data), reinterpret_cast<char *>(out.data()),
		                          int(size), int(out.size()));
	}
	return 0;
}
