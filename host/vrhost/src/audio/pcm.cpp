// SPDX-License-Identifier: GPL-3.0-or-later
#include "audio/pcm.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>

#if defined(__aarch64__) || defined(_M_ARM64)
#include <arm_neon.h>
#endif

namespace vrhost::pcm
{
[[gnu::noinline]] static void remix_fallback(const int16_t * in, uint32_t in_ch, int16_t * out, uint32_t out_ch,
                                           size_t frames)
{
	if (in_ch == 1)
	{
		for (size_t f = 0; f < frames; ++f)
			std::fill_n(out + f * out_ch, out_ch, in[f]);
	}
	else if (out_ch == 1)
	{
		for (size_t f = 0; f < frames; ++f)
		{
			const int16_t * i = in + f * in_ch;
			out[f] = int16_t((int32_t(i[0]) + int32_t(i[1])) / 2);
		}
	}
	else
	{
		const uint32_t copy_ch = std::min(in_ch, out_ch);
		for (size_t f = 0; f < frames; ++f)
		{
			const int16_t * i = in + f * in_ch;
			int16_t * o = out + f * out_ch;
			for (uint32_t c = 0; c < copy_ch; ++c)
				o[c] = i[c];
			for (uint32_t c = copy_ch; c < out_ch; ++c)
				o[c] = 0;
		}
	}
}

void remix(const int16_t * in, uint32_t in_ch, int16_t * out, uint32_t out_ch, size_t frames)
{
	if (frames == 0)
		return;
	if (in_ch == out_ch)
	{
		memmove(out, in, frames * in_ch * sizeof(int16_t));
		return;
	}
	if (in_ch == 0 or out_ch == 0)
		return;

#if defined(__aarch64__) || defined(_M_ARM64)
	const bool non_overlap = (out + frames * out_ch <= in) or (in + frames * in_ch <= out);
	if (in_ch == 2 and out_ch == 1 and (non_overlap or out == in))
	{
		auto avg8 = [](int16x8x2_t st) -> int16x8_t {
			int32x4_t sum_lo = vaddl_s16(vget_low_s16(st.val[0]), vget_low_s16(st.val[1]));
			int32x4_t sum_hi = vaddl_high_s16(st.val[0], st.val[1]);
			// Match C++ integer division truncation toward zero: (sum + ((uint32_t)sum >> 31)) >> 1.
			sum_lo = vaddq_s32(sum_lo, vreinterpretq_s32_u32(vshrq_n_u32(vreinterpretq_u32_s32(sum_lo), 31)));
			sum_hi = vaddq_s32(sum_hi, vreinterpretq_s32_u32(vshrq_n_u32(vreinterpretq_u32_s32(sum_hi), 31)));
			return vshrn_high_n_s32(vshrn_n_s32(sum_lo, 1), sum_hi, 1);
		};
		size_t f = 0;
		for (; f + 32 <= frames; f += 32)
		{
			int16x8x2_t s0 = vld2q_s16(in + f * 2);
			int16x8x2_t s1 = vld2q_s16(in + f * 2 + 16);
			int16x8x2_t s2 = vld2q_s16(in + f * 2 + 32);
			int16x8x2_t s3 = vld2q_s16(in + f * 2 + 48);
			vst1q_s16(out + f, avg8(s0));
			vst1q_s16(out + f + 8, avg8(s1));
			vst1q_s16(out + f + 16, avg8(s2));
			vst1q_s16(out + f + 24, avg8(s3));
		}
		for (; f + 8 <= frames; f += 8)
			vst1q_s16(out + f, avg8(vld2q_s16(in + f * 2)));
		for (; f < frames; ++f)
			out[f] = int16_t((int32_t(in[f * 2]) + int32_t(in[f * 2 + 1])) / 2);
		return;
	}
	if (in_ch == 1 and out_ch == 2 and non_overlap)
	{
		size_t f = 0;
		for (; f + 32 <= frames; f += 32)
		{
			int16x8_t v0 = vld1q_s16(in + f);
			int16x8_t v1 = vld1q_s16(in + f + 8);
			int16x8_t v2 = vld1q_s16(in + f + 16);
			int16x8_t v3 = vld1q_s16(in + f + 24);
			const int16x8x2_t st0{{v0, v0}}, st1{{v1, v1}}, st2{{v2, v2}}, st3{{v3, v3}};
			vst2q_s16(out + f * 2, st0);
			vst2q_s16(out + f * 2 + 16, st1);
			vst2q_s16(out + f * 2 + 32, st2);
			vst2q_s16(out + f * 2 + 48, st3);
		}
		for (; f + 8 <= frames; f += 8)
		{
			int16x8_t v = vld1q_s16(in + f);
			const int16x8x2_t st{{v, v}};
			vst2q_s16(out + f * 2, st);
		}
		for (; f < frames; ++f)
			out[f * 2] = out[f * 2 + 1] = in[f];
		return;
	}
#endif

	remix_fallback(in, in_ch, out, out_ch, frames);
}

void Resampler::configure(uint32_t in, uint32_t out, uint32_t ch)
{
	if (in == in_rate and out == out_rate and ch == channels)
		return;
	in_rate = in ? in : 48000;
	out_rate = out ? out : 48000;
	channels = ch;
	reset();
}

void Resampler::reset()
{
	pos = 0;
	prev.assign(channels, 0);
}

void Resampler::process(std::span<const int16_t> in, std::vector<int16_t> & out)
{
	if (channels == 0)
		return;
	const size_t n = in.size() / channels;
	if (n == 0)
		return;
	if (passthrough())
	{
		out.insert(out.end(), in.begin(), in.begin() + n * channels);
		return;
	}
	const uint32_t ch = channels;
	const double step = double(in_rate) / out_rate;
	const double limit = double(n - 1);
	double p = pos;
	if (p <= limit)
	{
		const int16_t * const in_ptr = in.data();
		const int16_t * const prev_ptr = prev.data();
		auto clamp_round = [](double v) -> int16_t {
			return int16_t(std::lround(std::clamp(v, -32768.0, 32767.0)));
		};

		const size_t old_size = out.size();
		const size_t est_frames = size_t((limit - p) / (step * (1.0 - 1e-9))) + 8;
		out.resize(old_size + est_frames * ch);
		int16_t * dst = out.data() + old_size;
		int16_t * out_end = out.data() + out.size();

		auto ensure_space = [&](size_t needed_samples) {
			if (size_t(out_end - dst) < needed_samples) [[unlikely]]
			{
				size_t used = size_t(dst - out.data());
				out.resize(used + std::max(needed_samples, size_t(64) * ch));
				dst = out.data() + used;
				out_end = out.data() + out.size();
			}
		};

		// Peel any frames where floor(p) < 0 (i == -1, blending `prev` into `in[0]`).
		while (p < 0.0 and p <= limit)
		{
			ensure_space(ch);
			double f = p + 1.0;
			for (uint32_t c = 0; c < ch; ++c)
			{
				double a = prev_ptr[c], b = f > 0 ? double(in_ptr[c]) : a;
				*dst++ = clamp_round(std::fma(b - a, f, a));
			}
			p += step;
		}

		// Hot loop: 0 <= p < limit, so i = floor(p) satisfies 0 <= i < n - 1 and i + 1 is in-bounds.
		if (p < limit)
		{
			if (ch == 2)
			{
#if defined(__aarch64__) || defined(_M_ARM64)
				const float64x2_t vmin = vdupq_n_f64(-32768.0);
				const float64x2_t vmax = vdupq_n_f64(32767.0);
				while (p < limit)
				{
					size_t cap = size_t(out_end - dst) / 2;
					if (cap == 0) [[unlikely]]
					{
						ensure_space(2);
						cap = size_t(out_end - dst) / 2;
					}
					int16_t * local_dst = dst;
					size_t k = 0;
					for (; k + 4 <= cap; k += 4)
					{
						double p0 = p, p1 = p0 + step, p2 = p1 + step, p3 = p2 + step;
						if (!(p3 < limit))
							break;
						p = p3 + step;
						auto interp_stereo = [&](double pt) -> int32x2_t {
							double id = std::floor(pt);
							ptrdiff_t idx = ptrdiff_t(id);
							int16x4_t ab16 = vld1_s16(in_ptr + idx * 2);
							int32x4_t ab32 = vmovl_s16(ab16);
							float64x2_t va = vcvtq_f64_s64(vmovl_s32(vget_low_s32(ab32)));
							float64x2_t vb = vcvtq_f64_s64(vmovl_high_s32(ab32));
							float64x2_t vy = vfmaq_n_f64(va, vsubq_f64(vb, va), pt - id);
							vy = vmaxq_f64(vminq_f64(vy, vmax), vmin);
							return vmovn_s64(vcvtaq_s64_f64(vy));
						};
						int32x4_t lo32 = vcombine_s32(interp_stereo(p0), interp_stereo(p1));
						int32x4_t hi32 = vcombine_s32(interp_stereo(p2), interp_stereo(p3));
						int16x8_t q16 = vcombine_s16(vmovn_s32(lo32), vmovn_s32(hi32));
						vst1q_s16(local_dst, q16);
						local_dst += 8;
					}
					for (; k < cap and p < limit; ++k)
					{
						double id = std::floor(p);
						ptrdiff_t i = ptrdiff_t(id);
						double f = p - id;
						int16x4_t ab16 = vld1_s16(in_ptr + i * 2);
						int32x4_t ab32 = vmovl_s16(ab16);
						float64x2_t va = vcvtq_f64_s64(vmovl_s32(vget_low_s32(ab32)));
						float64x2_t vb = vcvtq_f64_s64(vmovl_high_s32(ab32));
						float64x2_t vy = vfmaq_n_f64(va, vsubq_f64(vb, va), f);
						vy = vmaxq_f64(vminq_f64(vy, vmax), vmin);
						int64x2_t iy = vcvtaq_s64_f64(vy);
						int32x2_t iy32 = vmovn_s64(iy);
						int16x4_t iy16 = vmovn_s32(vcombine_s32(iy32, iy32));
						uint32_t packed = vget_lane_u32(vreinterpret_u32_s16(iy16), 0);
						memcpy(local_dst, &packed, sizeof(packed));
						local_dst += 2;
						p += step;
					}
					dst = local_dst;
				}
#else
				while (p < limit)
				{
					size_t cap = size_t(out_end - dst) / 2;
					if (cap == 0) [[unlikely]]
					{
						ensure_space(2);
						cap = size_t(out_end - dst) / 2;
					}
					int16_t * local_dst = dst;
					for (size_t k = 0; k < cap and p < limit; ++k)
					{
						double id = std::floor(p);
						ptrdiff_t i = ptrdiff_t(id);
						double f = p - id;
						const int16_t * row = in_ptr + i * 2;
						double a0 = row[0], b0 = row[2];
						double a1 = row[1], b1 = row[3];
						local_dst[0] = clamp_round(std::fma(b0 - a0, f, a0));
						local_dst[1] = clamp_round(std::fma(b1 - a1, f, a1));
						local_dst += 2;
						p += step;
					}
					dst = local_dst;
				}
#endif
			}
			else if (ch == 1)
			{
				while (p < limit)
				{
					size_t cap = size_t(out_end - dst);
					if (cap == 0) [[unlikely]]
					{
						ensure_space(1);
						cap = size_t(out_end - dst);
					}
					int16_t * local_dst = dst;
					for (size_t k = 0; k < cap and p < limit; ++k)
					{
						double id = std::floor(p);
						ptrdiff_t i = ptrdiff_t(id);
						double f = p - id;
						double a = in_ptr[i], b = in_ptr[i + 1];
						*local_dst++ = clamp_round(std::fma(b - a, f, a));
						p += step;
					}
					dst = local_dst;
				}
			}
			else
			{
				while (p < limit)
				{
					ensure_space(ch);
					double id = std::floor(p);
					ptrdiff_t i = ptrdiff_t(id);
					double f = p - id;
					const int16_t * row0 = in_ptr + size_t(i) * ch;
					const int16_t * row1 = row0 + ch;
					for (uint32_t c = 0; c < ch; ++c)
					{
						double a = row0[c], b = row1[c];
						*dst++ = clamp_round(std::fma(b - a, f, a));
					}
					p += step;
				}
			}
		}

		// Exact boundary frame p == limit (f == 0).
		if (p == limit)
		{
			ensure_space(ch);
			memcpy(dst, in_ptr + (n - 1) * ch, ch * sizeof(int16_t));
			dst += ch;
			p += step;
		}

		out.resize(size_t(dst - out.data()));
	}
	pos = p - double(n);
	memcpy(prev.data(), in.data() + (n - 1) * ch, ch * sizeof(int16_t));
}

static uint64_t load(const uint64_t & v, std::memory_order o)
{
	return std::atomic_ref<uint64_t>(const_cast<uint64_t &>(v)).load(o);
}
static void store(uint64_t & v, uint64_t x)
{
	std::atomic_ref<uint64_t>(v).store(x, std::memory_order_release);
}

size_t ring_available(const vra_ring & r)
{
	uint64_t diff = load(r.write, std::memory_order_acquire) - load(r.read, std::memory_order_acquire);
	return size_t(std::min<uint64_t>(diff, r.capacity));
}

size_t ring_read(vra_ring & r, const int16_t * data, int16_t * dst, size_t max_frames)
{
	uint64_t rd = load(r.read, std::memory_order_relaxed);
	const uint32_t cap = r.capacity, ch = r.channels;
	size_t avail = size_t(std::min<uint64_t>(load(r.write, std::memory_order_acquire) - rd, cap));
	size_t n = std::min(max_frames, avail);
	size_t done = 0;
	while (done < n)
	{
		size_t off = (rd + done) & (cap - 1);
		size_t k = std::min<size_t>(n - done, cap - off);
		memcpy(dst + done * ch, data + off * ch, k * ch * sizeof(int16_t));
		done += k;
	}
	store(r.read, rd + n);
	return n;
}

size_t ring_skip(vra_ring & r, size_t frames)
{
	uint64_t rd = load(r.read, std::memory_order_relaxed);
	size_t avail = size_t(std::min<uint64_t>(load(r.write, std::memory_order_acquire) - rd, r.capacity));
	size_t n = std::min(frames, avail);
	store(r.read, rd + n);
	return n;
}

size_t ring_write(vra_ring & r, int16_t * data, const int16_t * src, size_t frames)
{
	uint64_t wr = load(r.write, std::memory_order_relaxed);
	const uint32_t cap = r.capacity, ch = r.channels;
	uint64_t used = wr - load(r.read, std::memory_order_acquire);
	size_t free_frames = used >= cap ? 0 : size_t(cap - used);
	size_t n = std::min(frames, free_frames);
	size_t done = 0;
	while (done < n)
	{
		size_t off = (wr + done) & (cap - 1);
		size_t k = std::min<size_t>(n - done, cap - off);
		memcpy(data + off * ch, src + done * ch, k * ch * sizeof(int16_t));
		done += k;
	}
	store(r.write, wr + n);
	if (n < frames)
		std::atomic_ref<uint64_t>(r.overruns).fetch_add(frames - n, std::memory_order_relaxed);
	return n;
}
} // namespace vrhost::pcm
