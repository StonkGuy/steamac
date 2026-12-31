/* Deterministic state-machine & regression model for patches 0901-0903.
 *
 * Models the exact guards and synchronization added across:
 *   0901: XFB counter range bounds + wraparound, sparse buffer view page-count
 *         clamp, full update-after-bind set scan in minmax_sets.
 *   0902: indirect-deref threshold (64 B scratch, 16-leaf function_temp bound,
 *         unbounded shader_in/out, trailing 0-threshold scratch catch-all).
 *   0903: dirty & residency_requested tracking under dev->residency_set.mutex.
 *
 * Build & run:
 *   clang -std=gnu11 -Wall -Wextra -Werror -O2 -pthread wave5-model.c -o w5 && ./w5
 *   clang -std=gnu11 -Wall -Wextra -Werror -O2 -pthread -DOLD_WAVE5 wave5-model.c -o w5_old && ./w5_old
 */
#include <assert.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define POLY_MAX_SO_BUFFERS 4u
#define KK_MAX_SETS 8u
#define KK_SCRATCH_SPILL_SIZE 64u
#define KK_INDIRECT_DEREF_MAX_LEN 16u

/* ---- 0901: XFB bounds & wraparound ---- */
static void
test_0901_xfb_bounds(void)
{
   struct {
      uint64_t src[POLY_MAX_SO_BUFFERS];
      uint64_t sentinel_src;
      uint64_t dest[POLY_MAX_SO_BUFFERS];
      uint64_t sentinel_dest;
   } frame = {.sentinel_src = 0xdeadbeefcafebabeULL,
              .sentinel_dest = 0xfeedface12345678ULL};

   const struct {
      uint32_t first_counter;
      uint32_t count;
      uint32_t expect_writes;
   } cases[] = {
      {2u, 4u, 2u},
      {4u, 2u, 0u},
      {0xFFFFFFFEu, 4u, 0u},
   };

   for (size_t c = 0; c < sizeof(cases) / sizeof(cases[0]); c++) {
      memset(frame.src, 0, sizeof(frame.src));
      memset(frame.dest, 0, sizeof(frame.dest));
      uint32_t copies = 0;
      const uint32_t first_counter = cases[c].first_counter;
      const uint32_t counter_count = cases[c].count;

      for (uint32_t i = 0; i < counter_count; ++i) {
#ifndef OLD_WAVE5
         if (first_counter >= POLY_MAX_SO_BUFFERS ||
             i >= POLY_MAX_SO_BUFFERS - first_counter)
            break;
#endif
         uint32_t idx = first_counter + i;
         uint64_t addr = 0x1000ULL + i;
         if (idx < sizeof(frame.src) / sizeof(frame.src[0]) + 1)
            frame.src[idx] = addr;
         if (copies < sizeof(frame.dest) / sizeof(frame.dest[0]) + 1)
            frame.dest[copies++] = idx;
      }

      if (frame.sentinel_src != 0xdeadbeefcafebabeULL ||
          frame.sentinel_dest != 0xfeedface12345678ULL ||
          copies != cases[c].expect_writes) {
         fprintf(stderr, "FAIL 0901 xfb_bounds case %zu (copies=%u expected=%u)\n",
                 c, copies, cases[c].expect_writes);
         exit(1);
      }
   }
}

/* ---- 0901: sparse buffer view page-count clamp ---- */
static void
test_0901_sparse_view_clamp(void)
{
   const uint64_t buffer_pages = 8u;
   const uint64_t first_page = 12u;
   const uint64_t view_pages = 3u;
#ifdef OLD_WAVE5
   uint64_t diff = buffer_pages - first_page;
   uint64_t clamped = view_pages < diff ? view_pages : diff;
#else
   uint64_t clamped =
      first_page < buffer_pages
         ? (view_pages < (buffer_pages - first_page)
               ? view_pages
               : (buffer_pages - first_page))
         : 0u;
#endif
   if (clamped != 0u) {
      fprintf(stderr, "FAIL 0901 sparse_view_clamp: got %llu pages\n",
              (unsigned long long)clamped);
      exit(1);
   }
}

/* ---- 0901: scan all minmax_sets bits for UAB descriptor sets ---- */
static void
test_0901_uab_full_scan(void)
{
   const uint32_t minmax_sets = (1u << 0) | (1u << 2);
   const bool set_reduction[KK_MAX_SETS] = {[0] = true, [2] = false};
   const bool set_uab[KK_MAX_SETS] = {[0] = false, [2] = true};

   bool minmax = false;
   uint32_t uab_sets = 0u;
   for (uint32_t s = 0; s < KK_MAX_SETS; s++) {
      if (!(minmax_sets & (1u << s)))
         continue;
      if (set_reduction[s]) {
         minmax = true;
      } else if (set_uab[s]) {
         uab_sets |= (1u << s);
      }
#ifdef OLD_WAVE5
      if (minmax)
         break;
#endif
   }

   if (!minmax || uab_sets != (1u << 2)) {
      fprintf(stderr, "FAIL 0901 uab_full_scan: minmax=%d uab_sets=0x%x\n",
              minmax, uab_sets);
      exit(1);
   }
}

/* ---- 0902: indirect deref lowering thresholds & catch-all spill ---- */
enum lower_outcome { OUT_TREE, OUT_SCRATCH, OUT_UNLOWERED };
enum var_mode { MODE_FUNC_TEMP, MODE_SHADER_IO };

static enum lower_outcome
simulate_indirect_passes(enum var_mode mode, uint32_t var_size_B,
                         uint32_t array_len)
{
#ifdef OLD_WAVE5
   if (var_size_B > 32u && mode == MODE_FUNC_TEMP)
      return OUT_SCRATCH;
   if (var_size_B > KK_SCRATCH_SPILL_SIZE && mode == MODE_FUNC_TEMP)
      return OUT_SCRATCH;
   if (mode == MODE_SHADER_IO)
      return OUT_TREE;
   if (array_len <= KK_INDIRECT_DEREF_MAX_LEN)
      return OUT_TREE;
   return OUT_UNLOWERED;
#else
   bool lowered = false;
   if (mode == MODE_FUNC_TEMP && var_size_B > KK_SCRATCH_SPILL_SIZE)
      return OUT_SCRATCH;
   if (mode == MODE_SHADER_IO)
      return OUT_TREE;
   if (mode == MODE_FUNC_TEMP && array_len <= KK_INDIRECT_DEREF_MAX_LEN)
      lowered = true;
   if (!lowered && mode == MODE_FUNC_TEMP && var_size_B > 0u)
      return OUT_SCRATCH;
   return lowered ? OUT_TREE : OUT_UNLOWERED;
#endif
}

static void
test_0902_indirect_thresholds(void)
{
   /* Small vec4[4] (64 B, len 4 <= 16) stays an if-else tree */
   if (simulate_indirect_passes(MODE_FUNC_TEMP, 64u, 4u) != OUT_TREE) {
      fprintf(stderr, "FAIL 0902 vec4[4] should use tree\n");
      exit(1);
   }
   /* Large per-light vec4[20] (320 B) spills to scratch (O(1) branches) */
   if (simulate_indirect_passes(MODE_FUNC_TEMP, 320u, 20u) != OUT_SCRATCH) {
      fprintf(stderr, "FAIL 0902 vec4[20] should spill to scratch\n");
      exit(1);
   }
   /* Large shader_in/out array (>16 elements) always uses tree */
   if (simulate_indirect_passes(MODE_SHADER_IO, 512u, 32u) != OUT_TREE) {
      fprintf(stderr, "FAIL 0902 shader_in/out must use tree\n");
      exit(1);
   }
   /* Small-element uint8_t[24] (24 B <= 64 B, len 24 > 16) caught by 0-spill */
   if (simulate_indirect_passes(MODE_FUNC_TEMP, 24u, 24u) != OUT_SCRATCH) {
      fprintf(stderr, "FAIL 0902 uint8_t[24] was left unlowered\n");
      exit(1);
   }
}

/* ---- 0903: dirty residency set tracking ---- */
struct sim_residency_set {
   pthread_mutex_t mutex;
   bool dirty;
   bool residency_requested;
   uint64_t mut_seq;
   uint64_t committed_seq;
   uint32_t commit_calls;
   uint32_t request_calls;
};

static void
sim_residency_mutate(struct sim_residency_set *rs)
{
   pthread_mutex_lock(&rs->mutex);
   rs->mut_seq++;
   rs->dirty = true;
   pthread_mutex_unlock(&rs->mutex);
}

static void
sim_make_resident(struct sim_residency_set *rs)
{
   pthread_mutex_lock(&rs->mutex);
#ifdef OLD_WAVE5
   rs->commit_calls++;
   rs->committed_seq = rs->mut_seq;
   rs->request_calls++;
#else
   if (rs->dirty) {
      rs->commit_calls++;
      rs->committed_seq = rs->mut_seq;
      rs->dirty = false;
   }
   if (!rs->residency_requested) {
      rs->request_calls++;
      rs->residency_requested = true;
   }
#endif
   pthread_mutex_unlock(&rs->mutex);
}

static void *
residency_mutator(void *p)
{
   struct sim_residency_set *rs = p;
   for (int i = 0; i < 200; i++) {
      sim_residency_mutate(rs);
      if ((i & 7) == 0)
         sched_yield();
   }
   return NULL;
}

static void
test_0903_dirty_residency(void)
{
   struct sim_residency_set rs = {.mutex = PTHREAD_MUTEX_INITIALIZER};

   /* Empty submit requests residency once, 0 commits */
   sim_make_resident(&rs);
   if (rs.commit_calls != 0u || rs.request_calls != 1u) {
      fprintf(stderr, "FAIL 0903 empty submit: commits=%u reqs=%u\n",
              rs.commit_calls, rs.request_calls);
      exit(1);
   }

   /* 100 clean submits: 0 extra commits, 0 extra requests */
   for (int i = 0; i < 100; i++)
      sim_make_resident(&rs);
   if (rs.commit_calls != 0u || rs.request_calls != 1u) {
      fprintf(stderr, "FAIL 0903 clean submits: commits=%u reqs=%u\n",
              rs.commit_calls, rs.request_calls);
      exit(1);
   }

   /* Add mutation -> commits once, still 1 request total */
   sim_residency_mutate(&rs);
   sim_make_resident(&rs);
   sim_make_resident(&rs);
   if (rs.commit_calls != 1u || rs.request_calls != 1u ||
       rs.committed_seq != rs.mut_seq) {
      fprintf(stderr, "FAIL 0903 add+submit: commits=%u reqs=%u seq=%llu/%llu\n",
              rs.commit_calls, rs.request_calls,
              (unsigned long long)rs.committed_seq,
              (unsigned long long)rs.mut_seq);
      exit(1);
   }

   /* Remove mutation -> commits once more */
   sim_residency_mutate(&rs);
   sim_make_resident(&rs);
   if (rs.commit_calls != 2u || rs.request_calls != 1u ||
       rs.committed_seq != rs.mut_seq) {
      fprintf(stderr, "FAIL 0903 remove+submit: commits=%u reqs=%u\n",
              rs.commit_calls, rs.request_calls);
      exit(1);
   }

   /* Concurrent mutations interleaved with submissions */
   pthread_t mut;
   pthread_create(&mut, NULL, residency_mutator, &rs);
   for (int i = 0; i < 100; i++) {
      sim_make_resident(&rs);
      if ((i & 7) == 0)
         sched_yield();
   }
   pthread_join(mut, NULL);
   sim_make_resident(&rs);
   if (rs.committed_seq != rs.mut_seq || rs.request_calls != 1u || rs.dirty) {
      fprintf(stderr, "FAIL 0903 concurrent residency: seq=%llu/%llu reqs=%u dirty=%d\n",
              (unsigned long long)rs.committed_seq,
              (unsigned long long)rs.mut_seq, rs.request_calls, rs.dirty);
      exit(1);
   }
}

int
main(void)
{
   test_0901_xfb_bounds();
   test_0901_sparse_view_clamp();
   test_0901_uab_full_scan();
   test_0902_indirect_thresholds();
   test_0903_dirty_residency();
   printf("RESULT: PASS wave5 0901-0903 invariants verified\n");
   return 0;
}
