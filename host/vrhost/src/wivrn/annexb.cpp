// SPDX-License-Identifier: GPL-3.0-or-later
#include "wivrn/annexb.h"
#include <bit>
#include <cstring>
#include <string_view>

#if defined(__aarch64__) || defined(_M_ARM64)
#include <arm_neon.h>
#endif

namespace vrhost::annexb
{
void append_nal(std::vector<uint8_t> & out, std::span<const uint8_t> nal)
{
	static const uint8_t start[] = {0, 0, 0, 1};
	out.insert(out.end(), std::begin(start), std::end(start));
	out.insert(out.end(), nal.begin(), nal.end());
}

bool append_length_prefixed(std::vector<uint8_t> & out, std::span<const uint8_t> data, int length_size)
{
	if (length_size != 1 and length_size != 2 and length_size != 4)
		return false;
	size_t pos = 0;
	while (pos < data.size())
	{
		if (data.size() - pos < size_t(length_size))
			return false;
		size_t len = 0;
		for (int i = 0; i < length_size; ++i)
			len = (len << 8) | data[pos + i];
		pos += length_size;
		if (len == 0 or len > data.size() - pos)
			return false;
		append_nal(out, data.subspan(pos, len));
		pos += len;
	}
	return true;
}

static inline size_t find_start_code_01(const uint8_t * data, size_t size, size_t pos)
{
	if (size < 3 or pos + 2 >= size)
		return size;
	size_t k = pos + 2;

#if defined(__aarch64__) || defined(_M_ARM64)
	// Ensure k >= 16 so loading [k - 16, k) stays within `data`.
	while (k < size and k < 16)
	{
		if (data[k] == 1 and data[k - 1] == 0 and data[k - 2] == 0)
			return k;
		++k;
	}
	if (k + 16 <= size)
	{
		uint8x16_t v_prev = vld1q_u8(data + k - 16);
		const uint8x16_t one = vdupq_n_u8(1);
		auto check_chunk = [&](uint8x16_t prev, uint8x16_t cur) -> uint8x16_t {
			uint8x16_t m1 = vextq_u8(prev, cur, 15);
			uint8x16_t m2 = vextq_u8(prev, cur, 14);
			return vorrq_u8(vorrq_u8(m1, m2), veorq_u8(cur, one));
		};
		auto first_zero_lane = [](uint8x16_t d) -> unsigned {
			uint8x16_t eq = vceqzq_u8(d);
			uint8x8_t n8 = vshrn_n_u16(vreinterpretq_u16_u8(eq), 4);
			uint64_t mask = vget_lane_u64(vreinterpret_u64_u8(n8), 0);
			return mask ? unsigned(std::countr_zero(mask) >> 2) : 16u;
		};

		for (; k + 64 <= size; k += 64)
		{
			uint8x16_t v0 = vld1q_u8(data + k);
			uint8x16_t v1 = vld1q_u8(data + k + 16);
			uint8x16_t v2 = vld1q_u8(data + k + 32);
			uint8x16_t v3 = vld1q_u8(data + k + 48);

			uint8x16_t d0 = check_chunk(v_prev, v0);
			uint8x16_t d1 = check_chunk(v0, v1);
			uint8x16_t d2 = check_chunk(v1, v2);
			uint8x16_t d3 = check_chunk(v2, v3);
			v_prev = v3;

			uint8x16_t m = vminq_u8(vminq_u8(d0, d1), vminq_u8(d2, d3));
			if (vminvq_u8(m) == 0)
			{
				if (unsigned lane = first_zero_lane(d0); lane < 16)
					return k + lane;
				if (unsigned lane = first_zero_lane(d1); lane < 16)
					return k + 16 + lane;
				if (unsigned lane = first_zero_lane(d2); lane < 16)
					return k + 32 + lane;
				return k + 48 + first_zero_lane(d3);
			}
		}

		for (; k + 16 <= size; k += 16)
		{
			uint8x16_t v0 = vld1q_u8(data + k);
			uint8x16_t d0 = check_chunk(v_prev, v0);
			v_prev = v0;
			if (vminvq_u8(d0) == 0)
				return k + first_zero_lane(d0);
		}
	}
#else
	while (k < size)
	{
		const void * hit = std::memchr(data + k, 1, size - k);
		if (not hit)
			return size;
		size_t idx = size_t(static_cast<const uint8_t *>(hit) - data);
		if (data[idx - 1] == 0 and data[idx - 2] == 0)
			return idx;
		k = idx + 1;
	}
	return size;
#endif

	for (; k < size; ++k)
	{
		if (data[k] == 1 and data[k - 1] == 0 and data[k - 2] == 0)
			return k;
	}
	return size;
}

std::vector<std::span<const uint8_t>> split(std::span<const uint8_t> s)
{
	std::vector<std::span<const uint8_t>> nals;
	const uint8_t * data = s.data();
	const size_t size = s.size();
	if (size < 3)
		return nals;

	size_t pos = 0;
	size_t begin = std::string_view::npos;
	while (true)
	{
		size_t k = find_start_code_01(data, size, pos);
		if (k == size)
			break;
		size_t sc_start = (k >= pos + 3 and data[k - 3] == 0) ? (k - 3) : (k - 2);
		if (begin != std::string_view::npos)
		{
			if (nals.empty())
				nals.reserve(8);
			nals.emplace_back(data + begin, sc_start - begin);
		}
		pos = k + 1;
		begin = pos;
	}
	if (begin != std::string_view::npos and begin < size)
		nals.emplace_back(data + begin, size - begin);
	return nals;
}
} // namespace vrhost::annexb
