// SPDX-License-Identifier: GPL-3.0-or-later
#include "session/pose_history.h"
#include <algorithm>
#include <cmath>

namespace vrhost
{
static std::array<float, 4> qmul(const std::array<float, 4> & a, const std::array<float, 4> & b)
{
	return {
	        a[3] * b[0] + a[0] * b[3] + a[1] * b[2] - a[2] * b[1],
	        a[3] * b[1] - a[0] * b[2] + a[1] * b[3] + a[2] * b[0],
	        a[3] * b[2] + a[0] * b[1] - a[1] * b[0] + a[2] * b[3],
	        a[3] * b[3] - a[0] * b[0] - a[1] * b[1] - a[2] * b[2],
	};
}

static std::array<float, 4> normalize(std::array<float, 4> q)
{
	float n2 = q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3];
	if (not std::isfinite(n2) or n2 <= 1e-24f)
		return {0, 0, 0, 1};
	float inv = 1.0f / std::sqrt(n2);
	for (auto & c: q)
		c *= inv;
	return q;
}

static std::array<float, 3> finite_vec(const std::array<float, 3> & v)
{
	if (std::isfinite(v[0]) and std::isfinite(v[1]) and std::isfinite(v[2]))
		return v;
	return {0.0f, 0.0f, 0.0f};
}

std::array<float, 3> rotate(const std::array<float, 4> & q_in, const std::array<float, 3> & v)
{
	auto q = normalize(q_in);
	float tx = 2.0f * (q[1] * v[2] - q[2] * v[1]);
	float ty = 2.0f * (q[2] * v[0] - q[0] * v[2]);
	float tz = 2.0f * (q[0] * v[1] - q[1] * v[0]);
	return {
	        v[0] + q[3] * tx + (q[1] * tz - q[2] * ty),
	        v[1] + q[3] * ty + (q[2] * tx - q[0] * tz),
	        v[2] + q[3] * tz + (q[0] * ty - q[1] * tx),
	};
}

Pose multiply(const Pose & a, const Pose & b)
{
	Pose r;
	r.orientation = normalize(qmul(normalize(a.orientation), normalize(b.orientation)));
	auto p = rotate(a.orientation, b.position);
	for (int i = 0; i < 3; ++i)
		r.position[i] = a.position[i] + p[i];
	return r;
}

std::array<float, 4> slerp(std::array<float, 4> a, std::array<float, 4> b, float t)
{
	a = normalize(a);
	b = normalize(b);
	if (not std::isfinite(t))
		t = 0.0f;
	float d = a[0] * b[0] + a[1] * b[1] + a[2] * b[2] + a[3] * b[3];
	if (d < 0)
	{
		for (auto & c: b)
			c = -c;
		d = -d;
	}
	d = std::min(d, 1.0f);
	if (d > 0.9995f)
	{
		std::array<float, 4> r;
		for (int i = 0; i < 4; ++i)
			r[i] = a[i] + t * (b[i] - a[i]);
		return normalize(r);
	}
	float theta = std::acos(d);
	float s = std::sin(theta);
	float wa = std::sin((1.0f - t) * theta) / s, wb = std::sin(t * theta) / s;
	std::array<float, 4> r;
	for (int i = 0; i < 4; ++i)
		r[i] = wa * a[i] + wb * b[i];
	return normalize(r);
}

// Integrate angular velocity (rad/s, world frame) for dt seconds.
static std::array<float, 4> integrate(const std::array<float, 4> & q, const std::array<float, 3> & w, float dt)
{
	auto qn = normalize(q);
	float w2 = w[0] * w[0] + w[1] * w[1] + w[2] * w[2];
	if (not std::isfinite(w2) or not std::isfinite(dt) or dt == 0.0f)
		return qn;
	float speed = std::sqrt(w2);
	float angle = speed * dt;
	if (not std::isfinite(angle) or std::abs(angle) < 1e-9f or speed == 0.0f)
		return qn;
	float half = angle * 0.5f;
	float s = std::sin(half) / speed;
	std::array<float, 4> dq{w[0] * s, w[1] * s, w[2] * s, std::cos(half)};
	return normalize(qmul(dq, qn));
}

void PoseHistoryBuffer::add(const TrackedPose & p)
{
	auto at_idx = [&](size_t i) -> TrackedPose & { return samples[(head + i) % max_samples]; };
	if (count == 0)
	{
		samples[0] = p;
		head = 0;
		count = 1;
		return;
	}
	TrackedPose & newest = at_idx(count - 1);
	if (p.time > newest.time)
	{
		if (count < max_samples)
		{
			at_idx(count) = p;
			++count;
		}
		else
		{
			samples[head] = p;
			head = (head + 1) % max_samples;
		}
		return;
	}
	if (p.time == newest.time)
	{
		newest = p;
		return;
	}

	// Out-of-order sample: p.time < newest.time. Find first index with time >= p.time.
	size_t lo = 0, hi = count - 1;
	while (lo < hi)
	{
		size_t mid = lo + (hi - lo) / 2;
		if (at_idx(mid).time < p.time)
			lo = mid + 1;
		else
			hi = mid;
	}
	if (at_idx(lo).time == p.time)
	{
		at_idx(lo) = p;
		return;
	}
	if (count == max_samples)
	{
		if (lo == 0)
			return; // older than all max_samples retained samples
		for (size_t k = 0; k + 1 < lo; ++k)
			at_idx(k) = at_idx(k + 1);
		at_idx(lo - 1) = p;
		return;
	}
	for (size_t k = count; k > lo; --k)
		at_idx(k) = at_idx(k - 1);
	at_idx(lo) = p;
	++count;
}

void PoseHistoryBuffer::clear()
{
	head = 0;
	count = 0;
}

std::optional<TrackedPose> PoseHistoryBuffer::at(ns t) const
{
	enum class Mode
	{
		exact,
		before,
		interp,
		after
	};
	Mode mode;
	TrackedPose a{}, b{};
	if (count == 0)
		return std::nullopt;
	auto at_idx = [&](size_t i) -> const TrackedPose & { return samples[(head + i) % max_samples]; };
	const TrackedPose & first = at_idx(0);
	const TrackedPose & last = at_idx(count - 1);
	if (t == last.time)
	{
		a = last;
		mode = Mode::exact;
	}
	else if (t > last.time)
	{
		a = last;
		mode = Mode::after;
	}
	else if (t <= first.time)
	{
		a = first;
		mode = (t == first.time) ? Mode::exact : Mode::before;
	}
	else
	{
		size_t lo = 0, hi = count - 1;
		while (lo < hi)
		{
			size_t mid = lo + (hi - lo) / 2;
			if (at_idx(mid).time < t)
				lo = mid + 1;
			else
				hi = mid;
		}
		const TrackedPose & cur = at_idx(lo);
		if (cur.time == t)
		{
			a = cur;
			mode = Mode::exact;
		}
		else
		{
			a = at_idx(lo - 1);
			b = cur;
			mode = Mode::interp;
		}
	}

	if (mode == Mode::exact)
	{
		a.pose.orientation = normalize(a.pose.orientation);
		a.pose.position = finite_vec(a.pose.position);
		a.linear_velocity = finite_vec(a.linear_velocity);
		a.angular_velocity = finite_vec(a.angular_velocity);
		return a;
	}
	if (mode == Mode::before)
	{
		TrackedPose r = a;
		r.time = t;
		r.pose.orientation = normalize(a.pose.orientation);
		r.pose.position = finite_vec(a.pose.position);
		r.linear_velocity = {};
		r.angular_velocity = {};
		return r;
	}
	if (mode == Mode::after)
	{
		TrackedPose r = a;
		r.time = t;
		r.pose.orientation = normalize(a.pose.orientation);
		r.pose.position = finite_vec(a.pose.position);
		if (not a.orientation_valid and not a.position_valid)
		{
			r.linear_velocity = {};
			r.angular_velocity = {};
			return r;
		}
		uint64_t diff = uint64_t(t) - uint64_t(a.time);
		bool clamped = diff >= uint64_t(max_extrapolation);
		ns dt_ns = clamped ? max_extrapolation : ns(diff);
		float dt = float(double(dt_ns) * 1e-9);
		auto ang_vel = a.orientation_valid ? finite_vec(a.angular_velocity) : std::array<float, 3>{};
		auto lin_vel = a.position_valid ? finite_vec(a.linear_velocity) : std::array<float, 3>{};
		if (a.orientation_valid)
			r.pose.orientation = integrate(r.pose.orientation, ang_vel, dt);
		if (a.position_valid)
		{
			for (int i = 0; i < 3; ++i)
				r.pose.position[i] += lin_vel[i] * dt;
		}
		if (clamped)
		{
			r.linear_velocity = {};
			r.angular_velocity = {};
		}
		else
		{
			r.linear_velocity = lin_vel;
			r.angular_velocity = ang_vel;
		}
		return r;
	}

	uint64_t span = uint64_t(b.time) - uint64_t(a.time);
	float f = span ? std::clamp(float(double(uint64_t(t) - uint64_t(a.time)) / double(span)), 0.0f, 1.0f) : 0.0f;
	TrackedPose r = b;
	r.time = t;
	r.orientation_valid = a.orientation_valid and b.orientation_valid;
	r.position_valid = a.position_valid and b.position_valid;
	if (a.orientation_valid and b.orientation_valid)
		r.pose.orientation = slerp(a.pose.orientation, b.pose.orientation, f);
	else
		r.pose.orientation = normalize(a.orientation_valid ? a.pose.orientation : b.pose.orientation);
	auto pos_a = finite_vec(a.pose.position);
	auto pos_b = finite_vec(b.pose.position);
	auto lv_a = finite_vec(a.linear_velocity), lv_b = finite_vec(b.linear_velocity);
	auto av_a = finite_vec(a.angular_velocity), av_b = finite_vec(b.angular_velocity);
	for (int i = 0; i < 3; ++i)
	{
		r.pose.position[i] = pos_a[i] + f * (pos_b[i] - pos_a[i]);
		r.linear_velocity[i] = lv_a[i] + f * (lv_b[i] - lv_a[i]);
		r.angular_velocity[i] = av_a[i] + f * (av_b[i] - av_a[i]);
	}
	return r;
}

void PoseHistory::add(const TrackedPose & p)
{
	std::lock_guard lock(mutex);
	buf.add(p);
}

std::optional<TrackedPose> PoseHistory::at(ns t) const
{
	std::lock_guard lock(mutex);
	return buf.at(t);
}

void PoseHistory::clear()
{
	std::lock_guard lock(mutex);
	buf.clear();
}

void PoseHistorySet::push_all(std::span<const TrackedPose> poses)
{
	std::lock_guard lock(mutex);
	for (const auto & p: poses)
	{
		if (size_t(p.device) < devices.size())
			devices[size_t(p.device)].add(p);
	}
}

std::optional<TrackedPose> PoseHistorySet::at(Device d, ns t) const
{
	if (size_t(d) >= devices.size())
		return std::nullopt;
	std::lock_guard lock(mutex);
	return devices[size_t(d)].at(t);
}

void PoseHistorySet::clear()
{
	std::lock_guard lock(mutex);
	for (auto & d: devices)
		d.clear();
}
} // namespace vrhost
