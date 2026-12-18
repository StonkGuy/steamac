// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from WiVRn v26.9 (GPL-3.0-or-later) server/encoder/video_encoder.cpp (SendData sharding and timing).
#include "wivrn/video_shards.h"

#include <algorithm>
#include <limits>
#include <vector>

namespace vrhost
{
namespace th = wivrn::to_headset;

size_t send_video_shards(control_socket * control, stream_socket * stream, th::video_stream_data_shard & shard,
                         std::span<uint8_t> data, th::video_stream_data_shard::timing_info_t timing,
                         const std::function<XrTime()> & headset_now,
                         std::optional<th::video_stream_data_shard::view_info_t> * recycle_vi)
{
	bool on_control = stream == nullptr;
	ssize_t max_payload = on_control ? std::numeric_limits<uint32_t>::max() : th::video_stream_data_shard::max_payload_size;
	size_t sent = 0;
	auto begin = data.begin(), end = data.end();
	if (on_control)
	{
		thread_local wivrn::serialization_packet packet;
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
				control_socket::serialize(packet, shard);
				control->send_raw(std::move(packet));
			}
			catch (...)
			{
			}
			sent += size_t(next - begin);
			++shard.shard_idx;
			if (recycle_vi and shard.view_info)
				*recycle_vi = std::move(shard.view_info);
			shard.view_info.reset();
			begin = next;
		}
		return sent;
	}

	constexpr size_t kBatchSize = 32;
	thread_local std::vector<wivrn::serialization_packet> batch(kBatchSize);
	// serialization_packet holds non-owning spans into shard fields (including view_info vectors);
	// keep per-slot shard storage alive until send_many_raw finishes.
	thread_local std::vector<th::video_stream_data_shard> batch_shards(kBatchSize);
	while (begin != end)
	{
		size_t n = 0;
		size_t batch_bytes = 0;
		while (begin != end and n < kBatchSize)
		{
			size_t payload_size = std::max<ssize_t>(0, max_payload - ssize_t(wivrn::serialized_size(shard.view_info)));
			auto next = end - begin > ssize_t(payload_size) ? begin + payload_size : end;
			if (next == end)
			{
				timing.send_end = headset_now();
				shard.timing_info = timing;
			}
			shard.payload = {&*begin, size_t(next - begin)};
			batch_shards[n] = std::move(shard);
			stream_socket::serialize(batch[n], batch_shards[n]);
			batch_bytes += size_t(next - begin);
			++n;
			++shard.shard_idx;
			shard.view_info.reset();
			shard.timing_info.reset();
			begin = next;
		}
		try
		{
			stream->send_many_raw(std::span(batch.data(), n));
		}
		catch (...)
		{
		}
		for (size_t i = 0; i < n; ++i)
		{
			if (recycle_vi and not *recycle_vi and batch_shards[i].view_info)
				*recycle_vi = std::move(batch_shards[i].view_info);
			batch_shards[i].view_info.reset();
			batch_shards[i].timing_info.reset();
		}
		sent += batch_bytes;
	}
	return sent;
}
} // namespace vrhost
