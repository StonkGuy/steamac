// SPDX-License-Identifier: GPL-3.0-or-later
#include "check.h"
#include "session/pose_history.h"
#include <atomic>
#include <cmath>
#include <cstdlib>
#include <limits>
#include <new>
#include <thread>
#include <vector>

using namespace vrhost;

namespace
{
thread_local bool g_forbid_alloc = false;
thread_local int g_alloc_count = 0;

struct ForbidAllocGuard
{
	ForbidAllocGuard()
	{
		g_alloc_count = 0;
		g_forbid_alloc = true;
	}
	~ForbidAllocGuard() { g_forbid_alloc = false; }
};
} // namespace

void * operator new(std::size_t sz)
{
	if (g_forbid_alloc)
		++g_alloc_count;
	void * p = std::malloc(sz ? sz : 1);
	if (not p)
		throw std::bad_alloc();
	return p;
}

void operator delete(void * p) noexcept
{
	std::free(p);
}

void operator delete(void * p, std::size_t) noexcept
{
	std::free(p);
}

static bool near(float a, float b, float eps = 1e-3f)
{
	return std::isfinite(a) and std::abs(a - b) < eps;
}

static bool quat_unit_finite(const std::array<float, 4> & q)
{
	float n2 = q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3];
	return std::isfinite(n2) and std::abs(n2 - 1.0f) < 1e-4f;
}

static bool vec_finite(const std::array<float, 3> & v)
{
	return std::isfinite(v[0]) and std::isfinite(v[1]) and std::isfinite(v[2]);
}

static Pose yaw(float a, float x = 0)
{
	return Pose{.orientation = {0, std::sin(a / 2), 0, std::cos(a / 2)}, .position = {x, 0, 0}};
}

int main()
{
	PoseHistory h;
	CHECK(not h.at(0));

	h.add({.device = Device::head, .time = 1000, .pose = yaw(0, 0), .orientation_valid = true});
	h.add({.device = Device::head, .time = 3000, .pose = yaw(1.0f, 2), .orientation_valid = true});

	// interpolation at the midpoint: yaw 0.5, x = 1
	auto m = h.at(2000);
	REQUIRE(m);
	CHECK(near(m->pose.orientation[1], std::sin(0.25f)));
	CHECK(near(m->pose.position[0], 1));

	// exact sample
	CHECK(near(h.at(3000)->pose.position[0], 2));
	// before the oldest: held, velocities zeroed so downstream does not extrapolate stationary hold
	auto before = h.at(0);
	REQUIRE(before);
	CHECK(near(before->pose.position[0], 0));
	CHECK(before->linear_velocity[0] == 0 and before->angular_velocity[1] == 0);

	// extrapolation with angular velocity 1 rad/s around +Y and linear 1 m/s on X, 50 ms ahead
	PoseHistory e;
	e.add({.device = Device::head, .time = 0, .pose = yaw(0), .linear_velocity = {1, 0, 0}, .angular_velocity = {0, 1, 0}, .orientation_valid = true, .position_valid = true});
	auto x = e.at(50'000'000);
	REQUIRE(x);
	CHECK(near(x->pose.position[0], 0.05f));
	CHECK(near(x->pose.orientation[1], std::sin(0.025f)));
	CHECK(near(x->linear_velocity[0], 1.0f));
	CHECK(near(x->angular_velocity[1], 1.0f));
	// bounded at max_extrapolation (100 ms) and velocities zeroed past clamp
	auto far = e.at(1'000'000'000);
	REQUIRE(far);
	CHECK(near(far->pose.position[0], 0.1f));
	CHECK(far->linear_velocity[0] == 0 and far->angular_velocity[1] == 0);

	// multiply: head yawed 90 degrees, eye offset +X in head space -> world -Z
	Pose head = yaw(float(M_PI / 2));
	Pose eye{.position = {0.032f, 0, 0}};
	Pose w = multiply(head, eye);
	CHECK(near(w.position[0], 0));
	CHECK(near(w.position[2], -0.032f));

	// history keeps at most max_samples, sorted
	PoseHistory big;
	for (int i = 0; i < 200; ++i)
		big.add({.device = Device::head, .time = 200 - i, .pose = yaw(0, float(200 - i)), .orientation_valid = true});
	CHECK(near(big.at(200)->pose.position[0], 200));
	// the oldest 200 - 64 samples were dropped, so querying t = 1 holds at sample 137 (200 - 64 + 1)
	CHECK(near(big.at(1)->pose.position[0], float(200 - PoseHistory::max_samples + 1)));

	// zero heap allocations across construction, ring wrap, out-of-order inserts, queries, and clear
	{
		ForbidAllocGuard guard;
		PoseHistory zero_alloc;
		for (int i = 1; i <= 300; ++i)
		{
			zero_alloc.add({.device = Device::head,
			                .time = ns(i) * 1'000'000,
			                .pose = yaw(0.01f * float(i), float(i)),
			                .linear_velocity = {1, 0, 0},
			                .angular_velocity = {0, 0.5f, 0},
			                .orientation_valid = true,
			                .position_valid = true});
			// out-of-order insert within window and stale insert older than oldest
			if (i > 10 and i % 10 == 0)
			{
				zero_alloc.add({.device = Device::head,
				                .time = ns(i - 3) * 1'000'000 + 500'000,
				                .pose = yaw(0, float(i) - 2.5f),
				                .orientation_valid = true,
				                .position_valid = true});
				zero_alloc.add({.device = Device::head,
				                .time = 1,
				                .pose = yaw(0, 999.0f),
				                .orientation_valid = true,
				                .position_valid = true});
			}
			auto q1 = zero_alloc.at(ns(i) * 1'000'000 + 5'000'000);
			auto q2 = zero_alloc.at(ns(std::max(1, i - 5)) * 1'000'000 + 250'000);
			CHECK(q1 and q2);
		}
		zero_alloc.clear();
		CHECK(not zero_alloc.at(0));
		CHECK(g_alloc_count == 0);
	}

	// out-of-order insertion into a full ring buffer + duplicate timestamps
	{
		PoseHistory ring;
		for (size_t i = 1; i <= PoseHistory::max_samples; ++i)
			ring.add({.device = Device::head, .time = ns(i * 10), .pose = yaw(0, float(i * 10)), .orientation_valid = true, .position_valid = true});
		// duplicate update on oldest and middle and newest
		ring.add({.device = Device::head, .time = 10, .pose = yaw(0, 11.0f), .orientation_valid = true, .position_valid = true});
		CHECK(near(ring.at(10)->pose.position[0], 11.0f));
		ring.add({.device = Device::head, .time = 320, .pose = yaw(0, 321.0f), .orientation_valid = true, .position_valid = true});
		CHECK(near(ring.at(320)->pose.position[0], 321.0f));
		// older than oldest (t = 5) is discarded when ring is full
		ring.add({.device = Device::head, .time = 5, .pose = yaw(0, -99.0f), .orientation_valid = true, .position_valid = true});
		CHECK(near(ring.at(5)->pose.position[0], 11.0f));
		// in-window out-of-order (t = 25) evicts oldest (10) and lands between 20 and 30
		ring.add({.device = Device::head, .time = 25, .pose = yaw(0, 25.0f), .orientation_valid = true, .position_valid = true});
		CHECK(near(ring.at(10)->pose.position[0], 20.0f)); // 10 was evicted, 20 is now oldest
		CHECK(near(ring.at(25)->pose.position[0], 25.0f));
		CHECK(near(ring.at(30)->pose.position[0], 30.0f));

		// wrapped-ring (head != 0) exact out-of-order ordering and eviction verification
		PoseHistory wrapped;
		const size_t n_total = PoseHistory::max_samples + 20;
		for (size_t i = 1; i <= n_total; ++i)
			wrapped.add({.device = Device::head, .time = ns(i * 100), .pose = yaw(0, float(i * 100)), .orientation_valid = true, .position_valid = true});
		// oldest retained is 2100, newest is 8400; insert 2250 and 8350 out of order, plus duplicate 5000 and stale 1000
		wrapped.add({.device = Device::head, .time = 1000, .pose = yaw(0, -1.0f), .orientation_valid = true, .position_valid = true});
		wrapped.add({.device = Device::head, .time = 2250, .pose = yaw(0, 2250.0f), .orientation_valid = true, .position_valid = true});
		wrapped.add({.device = Device::head, .time = 8350, .pose = yaw(0, 8350.0f), .orientation_valid = true, .position_valid = true});
		wrapped.add({.device = Device::head, .time = 5000, .pose = yaw(0, 5005.0f), .orientation_valid = true, .position_valid = true});
		CHECK(near(wrapped.at(1000)->pose.position[0], 2250.0f)); // 2100 and 2200 evicted by 2250 and 8350; 2250 is oldest
		CHECK(near(wrapped.at(2250)->pose.position[0], 2250.0f));
		CHECK(near(wrapped.at(5000)->pose.position[0], 5005.0f));
		CHECK(near(wrapped.at(8350)->pose.position[0], 8350.0f));
		CHECK(near(wrapped.at(8400)->pose.position[0], 8400.0f));
	}

	// large timestamp spans and negative timestamps (no float precision loss or signed overflow)
	{
		PoseHistory span;
		span.add({.device = Device::head, .time = -2'000'000'000LL, .pose = yaw(0, 0), .orientation_valid = true, .position_valid = true});
		span.add({.device = Device::head, .time = 8'000'000'000LL, .pose = yaw(0, 100.0f), .orientation_valid = true, .position_valid = true});
		auto mid = span.at(3'000'000'000LL);
		REQUIRE(mid);
		CHECK(near(mid->pose.position[0], 50.0f, 1e-4f));

		// extreme positive query against negative sample must clamp cleanly without UB
		PoseHistory neg;
		neg.add({.device = Device::head,
		         .time = std::numeric_limits<ns>::min() / 2,
		         .pose = yaw(0, 1.0f),
		         .linear_velocity = {2, 0, 0},
		         .orientation_valid = true,
		         .position_valid = true});
		auto ext = neg.at(std::numeric_limits<ns>::max() / 2);
		REQUIRE(ext);
		CHECK(near(ext->pose.position[0], 1.2f));
		CHECK(ext->linear_velocity[0] == 0);
	}

	// untracked pose is not extrapolated; mixed validity marks interpolated result invalid on lost channel
	{
		PoseHistory u;
		u.add({.device = Device::left_grip,
		       .time = 1000,
		       .pose = {.position = {3, 4, 5}},
		       .linear_velocity = {10, 20, 30},
		       .angular_velocity = {1, 2, 3},
		       .orientation_valid = false,
		       .position_valid = false});
		auto p = u.at(50'000'000);
		REQUIRE(p);
		CHECK(near(p->pose.position[0], 3.0f) and near(p->pose.position[1], 4.0f) and near(p->pose.position[2], 5.0f));
		CHECK(p->linear_velocity[0] == 0 and p->angular_velocity[1] == 0);

		PoseHistory mixed;
		mixed.add({.device = Device::left_grip, .time = 0, .pose = yaw(0, 1), .orientation_valid = true, .position_valid = true});
		mixed.add({.device = Device::left_grip, .time = 1000, .pose = yaw(0, 2), .orientation_valid = true, .position_valid = false});
		auto mp = mixed.at(500);
		REQUIRE(mp);
		CHECK(mp->orientation_valid and not mp->position_valid);

		// Mode::after mixed validity: orientation_valid=true + position_valid=false must not extrapolate position or keep linear_velocity
		PoseHistory rot_only;
		rot_only.add({.device = Device::head,
		              .time = 0,
		              .pose = yaw(0, 2.0f),
		              .linear_velocity = {5, 0, 0},
		              .angular_velocity = {0, 1, 0},
		              .orientation_valid = true,
		              .position_valid = false});
		auto ro = rot_only.at(50'000'000);
		REQUIRE(ro);
		CHECK(ro->orientation_valid and not ro->position_valid);
		CHECK(near(ro->pose.orientation[1], std::sin(0.025f)));
		CHECK(near(ro->pose.position[0], 2.0f));
		CHECK(ro->linear_velocity[0] == 0 and near(ro->angular_velocity[1], 1.0f));

		// Mode::after mixed validity: orientation_valid=false + position_valid=true must not integrate orientation or keep angular_velocity
		PoseHistory pos_only;
		pos_only.add({.device = Device::left_grip,
		              .time = 0,
		              .pose = yaw(0, 2.0f),
		              .linear_velocity = {2, 0, 0},
		              .angular_velocity = {0, 5, 0},
		              .orientation_valid = false,
		              .position_valid = true});
		auto po = pos_only.at(50'000'000);
		REQUIRE(po);
		CHECK(not po->orientation_valid and po->position_valid);
		CHECK(near(po->pose.orientation[1], 0.0f) and near(po->pose.orientation[3], 1.0f));
		CHECK(near(po->pose.position[0], 2.1f));
		CHECK(near(po->linear_velocity[0], 2.0f) and po->angular_velocity[1] == 0);
	}

	// NaN / Inf / degenerate zero quaternion resilience
	{
		float nan = std::numeric_limits<float>::quiet_NaN();
		float inf = std::numeric_limits<float>::infinity();
		auto s1 = slerp({0, 0, 0, 0}, {0, 0, 0, 1}, 0.5f);
		CHECK(quat_unit_finite(s1));
		auto s2 = slerp({nan, 0, 0, 1}, {0, 0, 0, 2}, nan);
		CHECK(quat_unit_finite(s2));
		auto s3 = slerp({0, 0, 0, 0.5f}, {0, 0, 0, 0.5f}, 0.5f);
		CHECK(near(s3[3], 1.0f));
		auto rot = rotate({0, 0, 0, 0}, {1, 2, 3});
		CHECK(near(rot[0], 1) and near(rot[1], 2) and near(rot[2], 3));

		PoseHistory bad;
		bad.add({.device = Device::head,
		         .time = 0,
		         .pose = {.orientation = {0, 0, 0, 0}, .position = {nan, 1, 2}},
		         .linear_velocity = {inf, nan, 1},
		         .angular_velocity = {nan, 1, inf},
		         .orientation_valid = true,
		         .position_valid = true});
		auto bp = bad.at(10'000'000);
		REQUIRE(bp);
		CHECK(quat_unit_finite(bp->pose.orientation));
		CHECK(vec_finite(bp->pose.position));
		CHECK(vec_finite(bp->linear_velocity));
		CHECK(vec_finite(bp->angular_velocity));
	}

	// concurrent writer + multiple reader stress test
	{
		PoseHistory shared;
		std::atomic<bool> stop{false};
		std::atomic<int> reader_bad{0};
		std::thread writer([&] {
			for (int i = 1; i <= 10000; ++i)
			{
				ns t = ns(i) * 1'000'000;
				shared.add({.device = Device::head,
				            .time = t,
				            .pose = yaw(0.001f * float(i), float(i) * 0.01f),
				            .linear_velocity = {1, 0, 0},
				            .angular_velocity = {0, 0.5f, 0},
				            .orientation_valid = true,
				            .position_valid = true});
				if (i % 50 == 0)
					shared.add({.device = Device::head,
					            .time = t - 1'500'000,
					            .pose = yaw(0.001f * float(i), float(i) * 0.01f),
					            .orientation_valid = true,
					            .position_valid = true});
			}
			stop = true;
		});
		std::vector<std::thread> readers;
		for (int r = 0; r < 4; ++r)
		{
			readers.emplace_back([&, r] {
				ns offset = ns(r - 1) * 10'000'000;
				for (int iter = 0; not stop or iter < 100; ++iter)
				{
					auto p = shared.at(ns((iter % 10000) + 1) * 1'000'000 + offset);
					if (p and (not quat_unit_finite(p->pose.orientation) or not vec_finite(p->pose.position)))
						reader_bad++;
				}
			});
		}
		writer.join();
		for (auto & rd: readers)
			rd.join();
		CHECK(reader_bad == 0);
	}

	// Mode::exact sanitizes NaN/Inf/zero-norm orientation & velocities (Bug #12)
	{
		PoseHistory dirty;
		float nan = std::numeric_limits<float>::quiet_NaN();
		dirty.add({.device = Device::head,
		           .time = 5000,
		           .pose = {.orientation = {0, 0, 0, 0}, .position = {nan, 1.0f, -nan}},
		           .linear_velocity = {nan, 2.0f, 3.0f},
		           .angular_velocity = {0.1f, nan, 0.2f},
		           .orientation_valid = true,
		           .position_valid = true});
		auto ex = dirty.at(5000);
		REQUIRE(ex);
		CHECK(quat_unit_finite(ex->pose.orientation));
		CHECK(vec_finite(ex->pose.position) and near(ex->pose.position[1], 0.0f));
		CHECK(vec_finite(ex->linear_velocity) and near(ex->linear_velocity[1], 0.0f));
		CHECK(vec_finite(ex->angular_velocity) and near(ex->angular_velocity[0], 0.0f));
	}
	return test_result("pose_history");
}
