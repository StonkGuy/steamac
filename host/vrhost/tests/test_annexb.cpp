// SPDX-License-Identifier: GPL-3.0-or-later
#include "check.h"
#include "wivrn/annexb.h"
#include <cstdint>
#include <random>
#include <string_view>
#include <vector>

using namespace vrhost;

namespace
{
// Exact original byte-by-byte reference scanner for differential testing.
std::vector<std::span<const uint8_t>> split_reference(std::span<const uint8_t> s)
{
	std::vector<std::span<const uint8_t>> nals;
	size_t i = 0, begin = std::string_view::npos;
	auto start_code_at = [&](size_t p) -> size_t {
		if (p + 3 <= s.size() and s[p] == 0 and s[p + 1] == 0 and s[p + 2] == 1)
			return 3;
		if (p + 4 <= s.size() and s[p] == 0 and s[p + 1] == 0 and s[p + 2] == 0 and s[p + 3] == 1)
			return 4;
		return 0;
	};
	while (i < s.size())
	{
		if (size_t n = start_code_at(i))
		{
			if (begin != std::string_view::npos)
				nals.push_back(s.subspan(begin, i - begin));
			i += n;
			begin = i;
		}
		else
			++i;
	}
	if (begin != std::string_view::npos and begin < s.size())
		nals.push_back(s.subspan(begin));
	return nals;
}

bool spans_identical(std::span<const uint8_t> a, std::span<const uint8_t> b)
{
	return a.data() == b.data() and a.size() == b.size();
}

void check_differential(std::span<const uint8_t> stream)
{
	auto got = annexb::split(stream);
	auto ref = split_reference(stream);
	if (got.size() != ref.size())
	{
		CHECK(got.size() == ref.size());
		return;
	}
	for (size_t i = 0; i < ref.size(); ++i)
	{
		if (not spans_identical(got[i], ref[i]))
		{
			CHECK(spans_identical(got[i], ref[i]));
			return;
		}
	}
}

void test_exhaustive_small()
{
	// Every combination over {0x00, 0x01, 0x42} for lengths 0..9 (29,524 inputs).
	constexpr uint8_t alpha[3] = {0x00, 0x01, 0x42};
	check_differential({});
	std::vector<uint8_t> buf;
	for (size_t len = 1; len <= 9; ++len)
	{
		buf.assign(len, 0);
		size_t total = 1;
		for (size_t k = 0; k < len; ++k)
			total *= 3;
		for (size_t code = 0; code < total; ++code)
		{
			size_t x = code;
			for (size_t p = 0; p < len; ++p)
			{
				buf[p] = alpha[x % 3];
				x /= 3;
			}
			check_differential(buf);
		}
	}
}

void test_edge_and_alignment_cases()
{
	const std::vector<std::vector<uint8_t>> cases = {
	        {},
	        {0},
	        {1},
	        {0, 0},
	        {0, 1},
	        {0, 0, 0},
	        {0, 0, 1},
	        {0, 0, 0, 0},
	        {0, 0, 0, 1},
	        {0, 0, 0, 0, 1},
	        {0, 0, 0, 0, 0, 1},
	        {0, 0, 1, 0, 0, 1},
	        {0, 0, 1, 0, 0, 0, 1},
	        {0, 0, 0, 1, 0, 0, 1},
	        {0, 0, 0, 1, 0, 0, 0, 1},
	        {0xff, 0xfe, 0, 0, 1, 0x40, 0, 0, 0, 0, 1, 0x42, 0, 0, 0, 0},
	        {0, 0, 0, 1, 0x40, 0, 0, 0},
	        {0, 0, 1, 0x40, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0x26, 0, 0, 1},
	};
	for (const auto & c: cases)
		check_differential(c);

	// Sweep start codes and zero runs across every offset around 16- and 64-byte SIMD boundaries.
	for (size_t len = 12; len <= 148; ++len)
	{
		for (size_t sc_off = 0; sc_off + 5 <= len; ++sc_off)
		{
			for (int zeros = 2; zeros <= 5; ++zeros)
			{
				if (sc_off + zeros + 1 >= len)
					continue;
				std::vector<uint8_t> buf(len, 0x55);
				for (int z = 0; z < zeros; ++z)
					buf[sc_off + z] = 0;
				buf[sc_off + zeros] = 1;
				check_differential(buf);

				// Also with a preceding start code at offset 0 and trailing zeros.
				buf[0] = 0;
				buf[1] = 0;
				buf[2] = 1;
				buf[len - 1] = 0;
				buf[len - 2] = 0;
				check_differential(buf);
			}
		}
	}

	// Test non-zero base alignment offsets (misaligned buffers via subspan).
	std::vector<uint8_t> base(200, 0x22);
	base[17] = 0;
	base[18] = 0;
	base[19] = 1;
	base[80] = 0;
	base[81] = 0;
	base[82] = 0;
	base[83] = 1;
	base[145] = 0;
	base[146] = 0;
	base[147] = 1;
	for (size_t skip = 0; skip < 32; ++skip)
		check_differential(std::span<const uint8_t>(base).subspan(skip));
}

void test_random_and_100kb()
{
	std::mt19937 rng(0x5eed1234u);
	// Heavy {0, 1, 2} streams to hit dense false-positive 0x01 and 0x00 runs.
	for (int iter = 0; iter < 200; ++iter)
	{
		size_t len = size_t(iter * 23 + (rng() % 97));
		std::vector<uint8_t> buf(len);
		for (auto & b: buf)
			b = uint8_t(rng() % 4); // 0, 1, 2, 3
		check_differential(buf);
	}
	// Realistic 100 KB HEVC Annex-B streams with mixed 3/4-byte start codes and sparse 0x00/0x01.
	for (int iter = 0; iter < 10; ++iter)
	{
		std::vector<uint8_t> buf(100 * 1024);
		for (auto & b: buf)
			b = uint8_t(rng() & 0xff);
		for (size_t p = 0; p + 8 < buf.size(); p += 4096 + (rng() % 8192))
		{
			buf[p] = 0;
			buf[p + 1] = 0;
			if (rng() & 1)
			{
				buf[p + 2] = 0;
				buf[p + 3] = 1;
				buf[p + 4] = 0x26;
			}
			else
			{
				buf[p + 2] = 1;
				buf[p + 3] = 0x02;
			}
		}
		check_differential(buf);
	}
}
} // namespace

int main()
{
	// two NALs, 4-byte lengths: VPS-like (type 32) and IDR slice (type 19)
	std::vector<uint8_t> avcc = {0, 0, 0, 3, 0x40, 0x01, 0xaa, 0, 0, 0, 2, 0x26, 0x01};
	std::vector<uint8_t> out;
	CHECK(annexb::append_length_prefixed(out, avcc, 4));
	std::vector<uint8_t> want = {0, 0, 0, 1, 0x40, 0x01, 0xaa, 0, 0, 0, 1, 0x26, 0x01};
	CHECK(out == want);

	auto nals = annexb::split(out);
	REQUIRE(nals.size() == 2);
	CHECK(annexb::hevc_nal_type(nals[0]) == annexb::hevc_vps);
	CHECK(annexb::hevc_nal_type(nals[1]) == annexb::hevc_idr_w_radl);
	CHECK(annexb::hevc_is_irap(annexb::hevc_nal_type(nals[1])));

	// 2-byte lengths
	out.clear();
	CHECK(annexb::append_length_prefixed(out, std::vector<uint8_t>{0, 2, 0x42, 0x01}, 2));
	CHECK(out.size() == 6);

	// malformed: length past the end, zero length, bad length size
	out.clear();
	CHECK(not annexb::append_length_prefixed(out, std::vector<uint8_t>{0, 0, 0, 9, 1}, 4));
	CHECK(not annexb::append_length_prefixed(out, std::vector<uint8_t>{0, 0, 0, 0}, 4));
	CHECK(not annexb::append_length_prefixed(out, std::vector<uint8_t>{0, 1, 1}, 3));

	// 3-byte start codes are accepted by split
	std::vector<uint8_t> three = {0, 0, 1, 0x44, 0x01, 0, 0, 1, 0x02, 0x01};
	auto n3 = annexb::split(three);
	REQUIRE(n3.size() == 2);
	CHECK(annexb::hevc_nal_type(n3[0]) == annexb::hevc_pps);
	CHECK(annexb::hevc_nal_type(n3[1]) == 1);

	test_exhaustive_small();
	test_edge_and_alignment_cases();
	test_random_and_100kb();
	return test_result("annexb");
}
