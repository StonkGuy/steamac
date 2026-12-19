// SPDX-License-Identifier: GPL-3.0-or-later
#include "check.h"
#include "session/adaptive_bitrate.h"

using namespace vrhost;

int main()
{
	// Disabled controller never alters bitrate
	{
		AdaptiveBitrate abr(50'000'000, false);
		CHECK(not abr.enabled());
		CHECK(abr.current_bps() == 50'000'000);
		CHECK(not abr.on_congestion(1'000'000'000LL).has_value());
		CHECK(not abr.on_frame_encoded(1'000'000'000LL, 50'000'000, 11'000'000).has_value());
		CHECK(not abr.on_frame_encoded(1'100'000'000LL, 50'000'000, 11'000'000).has_value());
		CHECK(not abr.on_frame_encoded(1'200'000'000LL, 50'000'000, 11'000'000).has_value());
		CHECK(abr.current_bps() == 50'000'000);
	}

	// Floor calculation
	{
		AdaptiveBitrate a50(50'000'000, true);
		CHECK(a50.floor_bps() == 17'500'000);
		AdaptiveBitrate a20(20'000'000, true);
		CHECK(a20.floor_bps() == 10'000'000);
		AdaptiveBitrate a5(5'000'000, true);
		CHECK(a5.floor_bps() == 5'000'000);
	}

	// Multiplicative decrease, 1.5s cooldown, floor clamp, and additive increase
	{
		AdaptiveBitrate abr(50'000'000, true);
		int64_t t = 10'000'000'000LL;

		auto d1 = abr.on_congestion(t);
		CHECK(d1.has_value() and *d1 == 40'000'000);

		// Within 1.5 s cooldown: ignored, but refreshes last_congestion_ns
		CHECK(not abr.on_congestion(t + 1'000'000'000LL).has_value());
		CHECK(abr.current_bps() == 40'000'000);

		// 1.5 s after first decrease: steps down again
		auto d2 = abr.on_congestion(t + 1'500'000'000LL);
		CHECK(d2.has_value() and *d2 == 32'000'000);

		// Ramp down to floor (17.5 M)
		t += 3'000'000'000LL;
		auto d3 = abr.on_congestion(t);
		CHECK(d3.has_value() and *d3 == 25'600'000);
		t += 1'500'000'000LL;
		auto d4 = abr.on_congestion(t);
		CHECK(d4.has_value() and *d4 == 20'480'000);
		t += 1'500'000'000LL;
		auto d5 = abr.on_congestion(t);
		CHECK(d5.has_value() and *d5 == 17'500'000);
		t += 1'500'000'000LL;
		CHECK(not abr.on_congestion(t).has_value()); // at floor

		// Additive increase requires 3 s quiet after last congestion
		CHECK(not abr.on_frame_encoded(t + 2'900'000'000LL, 5'000'000, 11'111'111).has_value());
		auto u1 = abr.on_frame_encoded(t + 3'000'000'000LL, 5'000'000, 11'111'111);
		CHECK(u1.has_value() and *u1 == 20'000'000); // + 50M/20 = 2.5M

		// Next increase requires 2.5 s interval
		CHECK(not abr.on_frame_encoded(t + 5'400'000'000LL, 5'000'000, 11'111'111).has_value());
		auto u2 = abr.on_frame_encoded(t + 5'500'000'000LL, 5'000'000, 11'111'111);
		CHECK(u2.has_value() and *u2 == 22'500'000);
	}

	// Sustained encode overshoot (3 consecutive frames > 85% budget) triggers congestion
	{
		AdaptiveBitrate abr(50'000'000, true);
		int64_t t = 10'000'000'000LL;
		int64_t budget = 10'000'000; // 10 ms -> 85% = 8.5 ms
		CHECK(not abr.on_frame_encoded(t, 9'000'000, budget).has_value());
		CHECK(not abr.on_frame_encoded(t + 10'000'000, 9'000'000, budget).has_value());
		// Clean frame resets streak
		CHECK(not abr.on_frame_encoded(t + 20'000'000, 5'000'000, budget).has_value());
		CHECK(abr.current_bps() == 50'000'000);
		// Now 3 consecutive overshoots
		CHECK(not abr.on_frame_encoded(t + 30'000'000, 9'000'000, budget).has_value());
		CHECK(not abr.on_frame_encoded(t + 40'000'000, 9'000'000, budget).has_value());
		auto d = abr.on_frame_encoded(t + 50'000'000, 9'000'000, budget);
		CHECK(d.has_value() and *d == 40'000'000);

		// set_ceiling resets current bitrate and timers
		abr.set_ceiling(80'000'000);
		CHECK(abr.ceiling_bps() == 80'000'000);
		CHECK(abr.current_bps() == 80'000'000);
	}

	return test_result("adaptive_bitrate");
}
