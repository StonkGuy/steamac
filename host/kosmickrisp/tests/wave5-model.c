/* Deterministic state-machine & regression model for Wave 5 patches 0112-0115.
 *
 * Models the exact guards and synchronization added across:
 *   0112: XFB counter range bounds + wraparound, sparse buffer view page-count
 *         clamp, full update-after-bind set scan in minmax_sets.
 *   0113: indirect-deref threshold (64 B scratch, 16-leaf function_temp bound,
 *         unbounded shader_in/out, trailing 0-threshold scratch catch-all).
 *   0114: double-checked lazy kk_shader_ensure_minmax outside dev->minmax_mtx
 *         and deterministic kk_shader_serialize across two-pass cache queries.
 *   0115: dirty & residency_requested tracking under dev->residency_set.mutex.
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

/* ---- 0112: XFB bounds & wraparound ---- */
static void
test_0112_xfb_bounds(void)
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
         fprintf(stderr, "FAIL 0112 xfb_bounds case %zu (copies=%u expected=%u)\n",
                 c, copies, cases[c].expect_writes);
         exit(1);
      }
   }
}

/* ---- 0112: sparse buffer view page-count clamp ---- */
static void
test_0112_sparse_view_clamp(void)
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
      fprintf(stderr, "FAIL 0112 sparse_view_clamp: got %llu pages\n",
              (unsigned long long)clamped);
      exit(1);
   }
}

/* ---- 0112: scan all minmax_sets bits for UAB descriptor sets ---- */
static void
test_0112_uab_full_scan(void)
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
      fprintf(stderr, "FAIL 0112 uab_full_scan: minmax=%d uab_sets=0x%x\n",
              minmax, uab_sets);
      exit(1);
   }
}

/* ---- 0113: indirect deref lowering thresholds & catch-all spill ---- */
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
test_0113_indirect_thresholds(void)
{
   /* Small vec4[4] (64 B, len 4 <= 16) stays an if-else tree */
   if (simulate_indirect_passes(MODE_FUNC_TEMP, 64u, 4u) != OUT_TREE) {
      fprintf(stderr, "FAIL 0113 vec4[4] should use tree\n");
      exit(1);
   }
   /* Large per-light vec4[20] (320 B) spills to scratch (O(1) branches) */
   if (simulate_indirect_passes(MODE_FUNC_TEMP, 320u, 20u) != OUT_SCRATCH) {
      fprintf(stderr, "FAIL 0113 vec4[20] should spill to scratch\n");
      exit(1);
   }
   /* Large shader_in/out array (>16 elements) always uses tree */
   if (simulate_indirect_passes(MODE_SHADER_IO, 512u, 32u) != OUT_TREE) {
      fprintf(stderr, "FAIL 0113 shader_in/out must use tree\n");
      exit(1);
   }
   /* Small-element uint8_t[24] (24 B <= 64 B, len 24 > 16) caught by 0-spill */
   if (simulate_indirect_passes(MODE_FUNC_TEMP, 24u, 24u) != OUT_SCRATCH) {
      fprintf(stderr, "FAIL 0113 uint8_t[24] was left unlowered\n");
      exit(1);
   }
}

/* ---- 0114: deferred minmax single-flight + deterministic serialize ---- */
struct sim_minmax_prog {
   uint32_t magic;
   char msl[32];
};

struct sim_shader {
   struct sim_minmax_prog * _Atomic minmax;
   void *minmax_nir_data;
   size_t minmax_nir_size;
   bool minmax_building;
   int minmax_build_result;
   atomic_uint build_calls;
   atomic_bool fail_build;
};

struct sim_dev {
   pthread_mutex_t minmax_mtx;
   pthread_cond_t minmax_cnd;
   atomic_bool probe_locked_during_build;
};

static struct sim_minmax_prog *
sim_ensure_minmax(struct sim_dev *dev, struct sim_shader *shader, int *res_out)
{
   struct sim_minmax_prog *mm =
      atomic_load_explicit(&shader->minmax, memory_order_acquire);
   if (mm != NULL) {
      if (res_out)
         *res_out = 0;
      return mm;
   }

   pthread_mutex_lock(&dev->minmax_mtx);
   while ((mm = atomic_load_explicit(&shader->minmax, memory_order_acquire)) ==
             NULL &&
          shader->minmax_building)
      pthread_cond_wait(&dev->minmax_cnd, &dev->minmax_mtx);

   if (mm != NULL) {
      pthread_mutex_unlock(&dev->minmax_mtx);
      if (res_out)
         *res_out = 0;
      return mm;
   }
   if (shader->minmax_nir_data == NULL || shader->minmax_build_result != 0) {
      if (res_out)
         *res_out = shader->minmax_build_result ? shader->minmax_build_result : -1;
      pthread_mutex_unlock(&dev->minmax_mtx);
      return NULL;
   }

   shader->minmax_building = true;
   pthread_mutex_unlock(&dev->minmax_mtx);

   /* Simulate NIR->MSL outside dev->minmax_mtx and verify mutex isn't held */
   atomic_fetch_add(&shader->build_calls, 1u);
   if (pthread_mutex_trylock(&dev->minmax_mtx) != 0) {
      atomic_store(&dev->probe_locked_during_build, true);
   } else {
      pthread_mutex_unlock(&dev->minmax_mtx);
   }
   usleep(3000);

   int build_res = 0;
   struct sim_minmax_prog *built = NULL;
   if (atomic_load(&shader->fail_build)) {
      build_res = -12; /* ENOMEM / OOM */
   } else {
      built = calloc(1, sizeof(*built));
      built->magic = 0x4d4d534cu;
      snprintf(built->msl, sizeof(built->msl), "kernel_minmax");
   }

   pthread_mutex_lock(&dev->minmax_mtx);
   shader->minmax_building = false;
   shader->minmax_build_result = build_res;
   if (built != NULL)
      atomic_store_explicit(&shader->minmax, built, memory_order_release);
   pthread_cond_broadcast(&dev->minmax_cnd);
   pthread_mutex_unlock(&dev->minmax_mtx);

   if (res_out)
      *res_out = build_res;
   return built;
}

static size_t
sim_serialize(struct sim_shader *shader, uint8_t *out, size_t cap)
{
#ifdef OLD_WAVE5
   struct sim_minmax_prog *mm =
      atomic_load_explicit(&shader->minmax, memory_order_acquire);
   if (mm != NULL) {
      if (cap >= sizeof(*mm))
         memcpy(out, mm, sizeof(*mm));
      return 1u + sizeof(*mm);
   }
#endif
   if (shader->minmax_nir_data != NULL) {
      size_t total = 1u + shader->minmax_nir_size;
      if (cap >= total) {
         out[0] = 2u; /* KK_MINMAX_SERIAL_NIR */
         memcpy(out + 1, shader->minmax_nir_data, shader->minmax_nir_size);
      }
      return total;
   }
   return 0;
}

struct worker_arg {
   struct sim_dev *dev;
   struct sim_shader *shader;
   atomic_int *ready_count;
   struct sim_minmax_prog *seen;
   int res;
};

static void *
minmax_waiter(void *p)
{
   struct worker_arg *a = p;
   atomic_fetch_add(a->ready_count, 1);
   while (atomic_load(a->ready_count) < 8)
      sched_yield();
   a->seen = sim_ensure_minmax(a->dev, a->shader, &a->res);
   return NULL;
}

static void
test_0114_deferred_minmax(void)
{
   struct sim_dev dev = {
      .minmax_mtx = PTHREAD_MUTEX_INITIALIZER,
      .minmax_cnd = PTHREAD_COND_INITIALIZER,
   };
   const char payload[] = "serialized_stripped_nir_payload";
   struct sim_shader sh = {
      .minmax_nir_data = malloc(sizeof(payload)),
      .minmax_nir_size = sizeof(payload),
   };
   memcpy(sh.minmax_nir_data, payload, sizeof(payload));

   uint8_t buf_before[64] = {0}, buf_after[64] = {0};
   size_t sz_before = sim_serialize(&sh, buf_before, sizeof(buf_before));

   atomic_int ready = 0;
   pthread_t th[8];
   struct worker_arg args[8];
   for (int i = 0; i < 8; i++) {
      args[i] = (struct worker_arg){.dev = &dev, .shader = &sh, .ready_count = &ready};
      pthread_create(&th[i], NULL, minmax_waiter, &args[i]);
   }
   for (int i = 0; i < 8; i++)
      pthread_join(th[i], NULL);

   if (atomic_load(&sh.build_calls) != 1u ||
       atomic_load(&dev.probe_locked_during_build)) {
      fprintf(stderr, "FAIL 0114 single-flight/unlock check\n");
      exit(1);
   }
   for (int i = 0; i < 8; i++) {
      if (args[i].res != 0 || args[i].seen == NULL ||
          args[i].seen != args[0].seen || args[i].seen->magic != 0x4d4d534cu) {
         fprintf(stderr, "FAIL 0114 thread %d saw inconsistent result\n", i);
         exit(1);
      }
   }

   /* Two-pass vkGetPipelineCacheData determinism before vs after lazy build */
   size_t sz_after = sim_serialize(&sh, buf_after, sizeof(buf_after));
   if (sz_before != sz_after || memcmp(buf_before, buf_after, sz_before) != 0) {
      fprintf(stderr, "FAIL 0114 serialize changed size/bytes after lazy build\n");
      exit(1);
   }

   /* Failure propagation path */
   struct sim_shader fail_sh = {
      .minmax_nir_data = malloc(4),
      .minmax_nir_size = 4,
      .fail_build = true,
   };
   int err = 0;
   if (sim_ensure_minmax(&dev, &fail_sh, &err) != NULL || err != -12 ||
       sim_ensure_minmax(&dev, &fail_sh, &err) != NULL || err != -12) {
      fprintf(stderr, "FAIL 0114 failed build did not propagate error\n");
      exit(1);
   }

   free(atomic_load(&sh.minmax));
   free(sh.minmax_nir_data);
   free(fail_sh.minmax_nir_data);
}

/* ---- 0115: dirty residency set tracking ---- */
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
test_0115_dirty_residency(void)
{
   struct sim_residency_set rs = {.mutex = PTHREAD_MUTEX_INITIALIZER};

   /* Empty submit requests residency once, 0 commits */
   sim_make_resident(&rs);
   if (rs.commit_calls != 0u || rs.request_calls != 1u) {
      fprintf(stderr, "FAIL 0115 empty submit: commits=%u reqs=%u\n",
              rs.commit_calls, rs.request_calls);
      exit(1);
   }

   /* 100 clean submits: 0 extra commits, 0 extra requests */
   for (int i = 0; i < 100; i++)
      sim_make_resident(&rs);
   if (rs.commit_calls != 0u || rs.request_calls != 1u) {
      fprintf(stderr, "FAIL 0115 clean submits: commits=%u reqs=%u\n",
              rs.commit_calls, rs.request_calls);
      exit(1);
   }

   /* Add mutation -> commits once, still 1 request total */
   sim_residency_mutate(&rs);
   sim_make_resident(&rs);
   sim_make_resident(&rs);
   if (rs.commit_calls != 1u || rs.request_calls != 1u ||
       rs.committed_seq != rs.mut_seq) {
      fprintf(stderr, "FAIL 0115 add+submit: commits=%u reqs=%u seq=%llu/%llu\n",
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
      fprintf(stderr, "FAIL 0115 remove+submit: commits=%u reqs=%u\n",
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
      fprintf(stderr, "FAIL 0115 concurrent residency: seq=%llu/%llu reqs=%u dirty=%d\n",
              (unsigned long long)rs.committed_seq,
              (unsigned long long)rs.mut_seq, rs.request_calls, rs.dirty);
      exit(1);
   }
}

int
main(void)
{
   test_0112_xfb_bounds();
   test_0112_sparse_view_clamp();
   test_0112_uab_full_scan();
   test_0113_indirect_thresholds();
   test_0114_deferred_minmax();
   test_0115_dirty_residency();
   printf("RESULT: PASS wave5 0112-0115 invariants verified\n");
   return 0;
}
