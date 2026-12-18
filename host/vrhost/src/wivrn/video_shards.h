// SPDX-License-Identifier: GPL-3.0-or-later
// One encoded eye on the wire as WiVRn video_stream_data_shard packets (adapted from WiVRn v26.9
// server/encoder/video_encoder.cpp SendData): view info on the first shard, timing info on the last, payloads of at
// most max_payload_size bytes per datagram on the stream (UDP) socket, the whole eye in one packet on the control
// (TCP) socket. Split out of WivrnSession so the wire bytes can be tested and timed without an encoder.
#pragma once

#include "wivrn_packets.h"
#include "wivrn_sockets.h"

#include <cstdint>
#include <functional>
#include <optional>
#include <span>

namespace vrhost
{
using control_socket = wivrn::typed_socket<wivrn::TCP, wivrn::from_headset::packets, wivrn::to_headset::packets>;
using stream_socket = wivrn::typed_socket<wivrn::UDP, wivrn::from_headset::packets, wivrn::to_headset::packets>;

// Sends `data` on `stream`, or on `control` when stream is null. `shard` carries the eye, the frame index and the
// view info (sent on the first shard; it is left reset). `timing` goes on the last shard with send_end =
// headset_now() taken just before that shard. Network errors are swallowed (the receive loop handles a lost
// headset). With AES on, `data` is encrypted in place (UDP::send_raw encrypts the payload it references).
// Returns the payload bytes handed to the socket.
size_t send_video_shards(control_socket * control, stream_socket * stream, wivrn::to_headset::video_stream_data_shard & shard,
                         std::span<uint8_t> data, wivrn::to_headset::video_stream_data_shard::timing_info_t timing,
                         const std::function<XrTime()> & headset_now,
                         std::optional<wivrn::to_headset::video_stream_data_shard::view_info_t> * recycle_vi = nullptr);
} // namespace vrhost
