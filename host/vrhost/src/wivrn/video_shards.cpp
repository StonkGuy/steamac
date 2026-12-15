// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from WiVRn v26.9 (GPL-3.0-or-later) server/encoder/video_encoder.cpp (SendData sharding and timing).
#include "wivrn/video_shards.h"

#include <algorithm>
#include <limits>

namespace vrhost
{
namespace th = wivrn::to_headset;

size_t send_video_shards(control_socket * control, stream_socket * stream, th::video_stream_data_shard & shard,
                         std::span<uint8_t> data, th::video_stream_data_shard::timing_info_t timing,
                         const std::function<XrTime()> & headset_now)
{
	bool on_control = stream == nullptr;
	ssize_t max_payload = on_control ? std::numeric_limits<uint32_t>::max() : th::video_stream_data_shard::max_payload_size;
	// Serialized in place, no copy of the shard per packet: the packet's buffers keep their capacity across shards and
	// frames (typed_socket::send does the same with its own thread_local packet; send_raw only reads it).
	thread_local wivrn::serialization_packet packet;
	size_t sent = 0;
	auto begin = data.begin(), end = data.end();
	while (begin != end)
	{
		size_t payload_size = std::max<ssize_t>(0, max_payload - ssize_t(wivrn::serialized_size(shard.view_info)));
		auto next = end - begin > ssize_t(payload_size) ? begin + payload_size : end;
		if (next == end)
		{
			timing.send_end = headset_now();
			shard.timing_info = timing;
		}
		shard.payload = {&*begin, size_t(next - begin)};
		try
		{
			if (on_control)
			{
				control_socket::serialize(packet, shard);
				control->send_raw(std::move(packet));
			}
			else
			{
				stream_socket::serialize(packet, shard);
				stream->send_raw(std::move(packet));
			}
		}
		catch (...)
		{
			// network errors are handled by the receive loop
		}
		sent += next - begin;
		++shard.shard_idx;
		shard.view_info.reset();
		begin = next;
	}
	return sent;
}
} // namespace vrhost
