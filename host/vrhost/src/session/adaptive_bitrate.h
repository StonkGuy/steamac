// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include "session/clock.h"

#include <algorithm>
#include <cstdint>
#include <optional>

namespace vrhost
{
// AIMD adaptive bitrate controller: multiplicative decrease on congestion (loss / queue drop / sustained encode
// budget overrun), additive increase after a quiet window without congestion.
class AdaptiveBitrate
{
public:
	explicit AdaptiveBitrate(uint32_t ceiling_bps = 50'000'000, bool enabled = false) :
	        ceiling_bps_(ceiling_bps), current_bps_(ceiling_bps), enabled_(enabled)
	{
	}

	bool enabled() const { return enabled_; }
	uint32_t ceiling_bps() const { return ceiling_bps_; }
	uint32_t current_bps() const { return current_bps_; }

	uint32_t floor_bps() const
	{
		return std::min(ceiling_bps_, std::max<uint32_t>(10'000'000u, uint32_t(uint64_t(ceiling_bps_) * 35 / 100)));
	}

	void set_ceiling(uint32_t new_ceiling_bps)
	{
		ceiling_bps_ = new_ceiling_bps;
		current_bps_ = ceiling_bps_;
		overshoot_streak_ = 0;
		last_decrease_ns_ = 0;
		last_congestion_ns_ = 0;
		last_increase_ns_ = 0;
	}

	std::optional<uint32_t> on_congestion(int64_t now)
	{
		if (not enabled_)
			return std::nullopt;
		if (last_decrease_ns_ > 0 and now - last_decrease_ns_ < 1'500'000'000LL)
		{
			last_congestion_ns_ = now;
			return std::nullopt;
		}
		uint32_t next = std::max(floor_bps(), uint32_t(uint64_t(current_bps_) * 80 / 100));
		last_decrease_ns_ = now;
		last_congestion_ns_ = now;
		if (next != current_bps_)
		{
			current_bps_ = next;
			return next;
		}
		return std::nullopt;
	}

	std::optional<uint32_t> on_frame_encoded(int64_t now, int64_t encode_ns, int64_t frame_budget_ns)
	{
		if (not enabled_)
			return std::nullopt;
		if (frame_budget_ns > 0 and encode_ns > frame_budget_ns * 85 / 100)
		{
			if (++overshoot_streak_ >= 3)
			{
				overshoot_streak_ = 0;
				return on_congestion(now);
			}
			return std::nullopt;
		}
		overshoot_streak_ = 0;
		if (current_bps_ < ceiling_bps_ and (last_congestion_ns_ == 0 or now - last_congestion_ns_ >= 3'000'000'000LL) and
		    (last_increase_ns_ == 0 or now - last_increase_ns_ >= 2'500'000'000LL))
		{
			uint32_t step = std::max<uint32_t>(1'000'000u, ceiling_bps_ / 20);
			uint32_t next = std::min(ceiling_bps_, current_bps_ + step);
			last_increase_ns_ = now;
			if (next != current_bps_)
			{
				current_bps_ = next;
				return next;
			}
		}
		return std::nullopt;
	}

private:
	uint32_t ceiling_bps_ = 50'000'000;
	uint32_t current_bps_ = 50'000'000;
	bool enabled_ = false;
	int overshoot_streak_ = 0;
	int64_t last_decrease_ns_ = 0;
	int64_t last_congestion_ns_ = 0;
	int64_t last_increase_ns_ = 0;
};
} // namespace vrhost
