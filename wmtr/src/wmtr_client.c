/* wmtr client: a drop-in winemetal unixlib (exports __wine_unix_call_funcs) that forwards every
 * DXMT winemetal unix call to a host executor over shared memory instead of calling Metal.
 * Built as winemetal.so for the Wine side (x86-64 Linux, or AArch64 Linux for native ARM64EC
 * Wine; x86-64 macOS for the two-process prototype). The transport is pluggable. */
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>

#include "winemetal_thunks.h"
#include "airconv_thunks.h"
#include "wmtr_wire.h"
#include "wmtr_transport.h"
#include "wmtr_spin.h"

typedef int32_t NTSTATUS;
#define STATUS_SUCCESS 0
#define STATUS_UNSUCCESSFUL ((NTSTATUS)0xC0000001)
#define STATUS_NOT_SUPPORTED ((NTSTATUS)0xC00000BB)

#define INLINE_IN_MAX (256u << 10) /* larger inputs go through an arena staging block */
#define INLINE_OUT_MAX (48u << 10) /* reply-slot budget for outputs */
#define ASYNC_STAGE_MAX (8u << 20)
#define ASYNC_STAGE_INFLIGHT_CAP (48u << 20)

static int wmtr_log_level = 1;
/* WMTR_CLIENT_HANDLES=0 turns off client-assigned handles (wmtr_proto.h): pool and encoder creations wait for
 * the host's result again */
static int client_handles = 1;
/* WMTR_PUBLISHED_STATE=0 turns off the use of the state the host publishes in the ring (wmtr_proto.h: command
 * buffer state, display setting): every question is a request again */
static int published_on = 1;
/* WMTR_ASYNC_DRAWABLE=0 turns off client-assigned handles for MetalLayer_nextDrawable / MetalDrawable_texture */
static int async_drawable = 1;
static int async_batch_on = 1;
/* WMTUpdateDisplaySetting calls sent: the published display setting is only current once the host has executed
 * as many (wmtr_display_state.updates). A host older than that field never counts: after the first update every
 * question goes to it, as without the published state */
static uint32_t display_updates;

/* small decimal parser: libc's atoi binds to a glibc 2.38 symbol in new headers (see wmtr_glibc_compat.h) */
static int
env_int(const char *s) {
  int v = 0, neg = s && *s == '-';
  for (s += neg; s && *s >= '0' && *s <= '9'; s++) v = v * 10 + (*s - '0');
  return neg ? -v : v;
}
#define LOG(lvl, ...) do { if (wmtr_log_level >= (lvl)) { fprintf(stderr, "wmtr: " __VA_ARGS__); } } while (0)

/* ---------------------------------------------------------------------------------------------
 * shared state */
static struct wmtr_transport *T;
static struct wmtr_ring *R;
static uint8_t *ring_data;
static struct wmtr_slot *slots;
static pthread_mutex_t ring_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_once_t init_once = PTHREAD_ONCE_INIT;
static int init_ok;
static _Atomic uint64_t slot_bitmap;
static pthread_key_t slot_key;

/* arena */
struct arena_blob { uint8_t *base; uint64_t size; uint32_t id; };
#define BLOB_KIND_POOL 1
#define BLOB_KIND_STAGE 2
static uint8_t blob_kind[WMTR_MAX_BLOBS];
struct range { uint64_t off, size; };
struct arena_free { struct range *r; int n, cap; };
static struct arena_blob blobs[WMTR_MAX_BLOBS];
static struct arena_free blob_free[WMTR_MAX_BLOBS];
static uint32_t blob_pinned[WMTR_MAX_BLOBS];
static uint32_t nblobs = 1; /* blob 0 is the ring */
static pthread_mutex_t arena_lock = PTHREAD_MUTEX_INITIALIZER;
static _Atomic uint64_t async_stage_inflight;
/* Trim after a peak: a blob with no live range is "idle". Idle blobs beyond a warm reserve
 * (WMTR_ARENA_KEEP_MB, default 48) that stay idle for WMTR_ARENA_TRIM_MS (default 1000) go back
 * to the host (transport release_blob), so the Mac stops paying for them. Idle staging blobs
 * above 16 MiB trim after 500 ms. The steady-state cost is one compare per sync call; the clock
 * is read only while idle bytes exceed the reserve. */
static uint64_t blob_idle_since[WMTR_MAX_BLOBS]; /* CLOCK_MONOTONIC ns; 0 = in use */
static _Atomic uint64_t arena_idle_bytes;
static _Atomic uint64_t arena_idle_stage_bytes;
static uint64_t arena_keep_bytes = UINT64_MAX; /* UINT64_MAX: never release (no transport support) */
static uint64_t arena_trim_ns = 1000000000ull;
uint64_t wmtr_arena_released_blobs, wmtr_arena_released_bytes; /* tests */

static void batch_flush_locked(void);
static void batch_flush(void);
static void b_thread_cleanup(void);

static void
slot_release(void *p) {
  batch_flush();
  b_thread_cleanup();
  int s = (int)(intptr_t)p - 1;
  if (s >= 0) atomic_fetch_and(&slot_bitmap, ~(1ull << s));
}

/* WMTR_TRACE=<path> (debugging): one line per call before and after, with the first parameter words */
#include <sys/syscall.h>
#include <unistd.h>
static FILE *trace_f;
static pthread_mutex_t trace_lock = PTHREAD_MUTEX_INITIALIZER;
static void
trace_call(char tag, uint16_t call, const void *params, uint32_t size, NTSTATUS st) {
  uint64_t q[4] = {0, 0, 0, 0};
  if (call <= 1) q[0] = params ? *(const obj_handle_t *)params : 0;
  else memcpy(q, params, size < sizeof q ? size : sizeof q);
  pthread_mutex_lock(&trace_lock);
  fprintf(trace_f, "%c %ld %u %x %llx %llx %llx %llx\n", tag, (long)syscall(SYS_gettid), call, (unsigned)st,
          (unsigned long long)q[0], (unsigned long long)q[1], (unsigned long long)q[2], (unsigned long long)q[3]);
  pthread_mutex_unlock(&trace_lock);
}

static void
wmtr_init(void) {
  const char *l = getenv("WMTR_LOG");
  if (l) wmtr_log_level = env_int(l);
  const char *ch = getenv("WMTR_CLIENT_HANDLES");
  if (ch && *ch) client_handles = env_int(ch) != 0;
  const char *ps = getenv("WMTR_PUBLISHED_STATE");
  if (ps && *ps) published_on = env_int(ps) != 0;
  const char *ad = getenv("WMTR_ASYNC_DRAWABLE");
  if (ad && *ad) async_drawable = env_int(ad) != 0;
  const char *ab = getenv("WMTR_ASYNC_BATCH");
  if (ab && *ab) async_batch_on = env_int(ab) != 0;
  const char *tp = getenv("WMTR_TRACE");
  if (tp && *tp) {
    char path[512];
    snprintf(path, sizeof path, "%s.%d", tp, (int)getpid());
    if ((trace_f = fopen(path, "w"))) setvbuf(trace_f, NULL, _IOLBF, 0);
  }
  pthread_key_create(&slot_key, slot_release);
  T = wmtr_transport_create();
  if (!T) { LOG(0, "no transport\n"); return; }
  uint8_t *base = T->open_ring(T, WMTR_RING_BLOB_BYTES);
  if (!base) { LOG(0, "open_ring failed\n"); return; }
  R = (struct wmtr_ring *)base;
  ring_data = base + WMTR_RING_DATA_OFFSET;
  slots = (struct wmtr_slot *)(base + WMTR_SLOTS_OFFSET);
  blobs[0].base = base; blobs[0].size = WMTR_RING_BLOB_BYTES; blobs[0].id = 0;
  if (T->release_blob) {
    const char *k = getenv("WMTR_ARENA_KEEP_MB"), *tm = getenv("WMTR_ARENA_TRIM_MS");
    int keep_mb = k && *k ? env_int(k) : 48, trim_ms = tm && *tm ? env_int(tm) : 1000;
    if (keep_mb >= 0) arena_keep_bytes = (uint64_t)keep_mb << 20;
    if (trim_ms >= 0) arena_trim_ns = (uint64_t)trim_ms * 1000000ull;
  }
  init_ok = 1;
  LOG(1, "connected: ring %llu bytes, %d slots\n", (unsigned long long)WMTR_RING_BLOB_BYTES, WMTR_SLOTS);
}

static int
my_slot(void) {
  intptr_t v = (intptr_t)pthread_getspecific(slot_key);
  if (v) return (int)v - 1;
  const uint64_t mask = (WMTR_CLIENT_SLOTS >= 64) ? ~0ull : ((1ull << WMTR_CLIENT_SLOTS) - 1ull);
  for (;;) {
    uint64_t m = atomic_load(&slot_bitmap);
    if ((m & mask) == mask) { sched_yield(); continue; }
    int s = __builtin_ctzll((~m) & mask);
    if (atomic_compare_exchange_weak(&slot_bitmap, &m, m | (1ull << s))) {
      pthread_setspecific(slot_key, (void *)(intptr_t)(s + 1));
      return s;
    }
  }
}

/* ---------------------------------------------------------------------------------------------
 * arena allocator: page-granular first fit per blob; freed ranges also come back from the host
 * (NoCopy MTLBuffer deallocator) through the ring's free queue. */
static int
range_add(struct arena_free *f, uint64_t off, uint64_t size, uint64_t *prev_sz_out) {
  int i = 0;
  while (i < f->n && f->r[i].off < off) i++;
  /* merge with neighbours */
  if (i > 0 && f->r[i - 1].off + f->r[i - 1].size == off) {
    uint64_t prev_sz = f->r[i - 1].size;
    f->r[i - 1].size += size;
    if (i < f->n && f->r[i - 1].off + f->r[i - 1].size == f->r[i].off) {
      if (f->r[i].size > prev_sz) prev_sz = f->r[i].size;
      f->r[i - 1].size += f->r[i].size;
      memmove(&f->r[i], &f->r[i + 1], (f->n - i - 1) * sizeof(*f->r));
      f->n--;
    }
    if (prev_sz_out) *prev_sz_out = prev_sz;
    return i - 1;
  }
  if (i < f->n && off + size == f->r[i].off) {
    if (prev_sz_out) *prev_sz_out = f->r[i].size;
    f->r[i].off = off; f->r[i].size += size;
    return i;
  }
  if (prev_sz_out) *prev_sz_out = 0;
  if (f->n == f->cap) { f->cap = f->cap ? f->cap * 2 : 16; f->r = realloc(f->r, f->cap * sizeof(*f->r)); }
  memmove(&f->r[i + 1], &f->r[i], (f->n - i) * sizeof(*f->r));
  f->r[i].off = off; f->r[i].size = size; f->n++;
  return i;
}

static uint64_t now_ns(void);

static void
arena_advise_free(void *addr, uint64_t size) {
  if (!addr || size < (64u << 10)) return;
#ifdef __APPLE__
  madvise(addr, (size_t)size, MADV_FREE);
#elif defined(MADV_REMOVE)
  madvise(addr, (size_t)size, MADV_REMOVE);
#endif
}

/* returns a range to blob `b`; a blob whose whole size is free becomes idle.
 * When `adv_out` is non-NULL and the range crosses 64 KiB via coalescing, returns the
 * coalesced range in `*adv_out` (without leaving it in `blob_free`) so caller can madvise
 * outside `arena_lock` and re-insert afterwards. */
static void
arena_put_locked(uint32_t b, uint64_t off, uint64_t size, int pre_advised, struct range *adv_out) {
  if (!size) return;
  struct arena_free *f = &blob_free[b];
  uint64_t prev_max = 0;
  int idx = range_add(f, off, size, &prev_max);
  if (!pre_advised && blobs[b].base && f->r[idx].size >= (64u << 10)) {
    if (prev_max < (64u << 10)) {
      if (adv_out) {
        *adv_out = f->r[idx];
        memmove(&f->r[idx], &f->r[idx + 1], (f->n - idx - 1) * sizeof(*f->r));
        f->n--;
        return;
      }
      arena_advise_free(blobs[b].base + f->r[idx].off, f->r[idx].size);
    } else if (size >= (64u << 10) && !adv_out) {
      arena_advise_free(blobs[b].base + off, size);
    }
  }
  if (!blob_idle_since[b] && f->n == 1 && f->r[0].off == 0 && f->r[0].size == blobs[b].size) {
    blob_idle_since[b] = arena_keep_bytes == UINT64_MAX ? 1 : now_ns();
    atomic_fetch_add_explicit(&arena_idle_bytes, blobs[b].size, memory_order_relaxed);
    if (blob_kind[b] == BLOB_KIND_STAGE)
      atomic_fetch_add_explicit(&arena_idle_stage_bytes, blobs[b].size, memory_order_relaxed);
  }
}

static void
drain_host_frees_locked(void) {
  for (;;) {
    uint64_t h = __atomic_load_n(&R->free_head, __ATOMIC_ACQUIRE), t = __atomic_load_n(&R->free_tail, __ATOMIC_RELAXED);
    if (t >= h) break;
    struct wmtr_free_entry batch[64];
    int nb = 0, need_advise = 0;
    for (; t < h && nb < 64; t++) {
      struct wmtr_free_entry e = R->free_ring[t % WMTR_FREE_RING];
      if (!e.blob || e.blob >= nblobs || !blobs[e.blob].base || !e.size) continue;
      if (blob_kind[e.blob] == BLOB_KIND_STAGE)
        atomic_fetch_sub_explicit(&async_stage_inflight, e.size, memory_order_relaxed);
      if (e.size >= (64u << 10)) {
        blob_pinned[e.blob]++;
        need_advise = 1;
        batch[nb++] = e;
      } else {
        struct range adv = {0, 0};
        arena_put_locked(e.blob, e.offset, e.size, 0, &adv);
        if (adv.size >= (64u << 10)) {
          blob_pinned[e.blob]++;
          need_advise = 1;
          batch[nb++] = (struct wmtr_free_entry){e.blob, (uint32_t)adv.off, (uint32_t)adv.size, 0};
        }
      }
    }
    __atomic_store_n(&R->free_tail, t, __ATOMIC_RELEASE);
    if (!need_advise) continue;
    uint8_t *adv_ptrs[64];
    for (int i = 0; i < nb; i++) adv_ptrs[i] = blobs[batch[i].blob].base + batch[i].offset;
    pthread_mutex_unlock(&arena_lock);
    for (int i = 0; i < nb; i++) arena_advise_free(adv_ptrs[i], batch[i].size);
    pthread_mutex_lock(&arena_lock);
    for (int i = 0; i < nb; i++) {
      uint32_t b = batch[i].blob;
      if (blob_pinned[b]) blob_pinned[b]--;
      if (blobs[b].base) arena_put_locked(b, batch[i].offset, batch[i].size, 1, NULL);
    }
  }
}

static uint64_t
now_ns(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static inline uint64_t
arena_stage_keep_bytes(void) {
  uint64_t cap = 16ull << 20;
  return arena_keep_bytes < cap ? arena_keep_bytes : cap;
}

/* releases blobs that have been idle for arena_trim_ns while idle bytes exceed the reserve,
 * highest blob number first (low blobs stay as the warm pool) */
static void
arena_trim_locked(void) {
  if (arena_keep_bytes == UINT64_MAX) return;
  uint64_t stage_keep = arena_stage_keep_bytes();
  uint64_t stage_trim_ns = arena_trim_ns < 500000000ull ? arena_trim_ns : 500000000ull;
  uint64_t idle_all = atomic_load_explicit(&arena_idle_bytes, memory_order_relaxed);
  uint64_t idle_stage = atomic_load_explicit(&arena_idle_stage_bytes, memory_order_relaxed);
  if (idle_all <= arena_keep_bytes && idle_stage <= stage_keep) return;
  uint64_t now = now_ns();
  for (uint32_t b = nblobs - 1; b >= 1; b--) {
    idle_all = atomic_load_explicit(&arena_idle_bytes, memory_order_relaxed);
    idle_stage = atomic_load_explicit(&arena_idle_stage_bytes, memory_order_relaxed);
    int over_total = idle_all > arena_keep_bytes;
    int is_stage = blob_kind[b] == BLOB_KIND_STAGE;
    int over_stage = is_stage && idle_stage > stage_keep;
    if (!over_total && !over_stage) {
      if (idle_all <= arena_keep_bytes && idle_stage <= stage_keep) break;
      continue;
    }
    if (blob_pinned[b] || !blob_idle_since[b]) continue;
    uint64_t age = now - blob_idle_since[b];
    if (!((over_stage && age >= stage_trim_ns) || (over_total && age >= arena_trim_ns))) continue;
    uint64_t size = blobs[b].size;
    T->release_blob(T, b, blobs[b].base, size);
    blobs[b].base = NULL; blobs[b].size = 0; blob_kind[b] = 0;
    blob_free[b].n = 0;
    blob_idle_since[b] = 0;
    atomic_fetch_sub_explicit(&arena_idle_bytes, size, memory_order_relaxed);
    if (is_stage) atomic_fetch_sub_explicit(&arena_idle_stage_bytes, size, memory_order_relaxed);
    wmtr_arena_released_blobs++; wmtr_arena_released_bytes += size;
    LOG(2, "arena blob %u released: %llu MiB\n", b, (unsigned long long)(size >> 20));
  }
}

/* zero: the memory must read as zeros (a new MTLBuffer). A new blob is zero-filled by the kernel; a reused
 * range holds a freed buffer's or a staged payload's bytes */
static void *
arena_alloc(uint64_t size, uint32_t *blob_out, uint32_t *off_out, int zero, uint8_t kind) {
  if (!size) return NULL;
  size = (size + WMTR_PAGE - 1) & ~(uint64_t)(WMTR_PAGE - 1);
  pthread_mutex_lock(&arena_lock);
  drain_host_frees_locked();
  for (uint32_t b = 1; b < nblobs; b++) {
    if (blob_kind[b] != kind) continue;
    struct arena_free *f = &blob_free[b];
    for (int i = 0; i < f->n; i++) {
      if (f->r[i].size >= size) {
        if (blob_idle_since[b]) {
          blob_idle_since[b] = 0;
          atomic_fetch_sub_explicit(&arena_idle_bytes, blobs[b].size, memory_order_relaxed);
          if (blob_kind[b] == BLOB_KIND_STAGE)
            atomic_fetch_sub_explicit(&arena_idle_stage_bytes, blobs[b].size, memory_order_relaxed);
        }
        uint64_t off = f->r[i].off;
        f->r[i].off += size; f->r[i].size -= size;
        if (!f->r[i].size) { memmove(&f->r[i], &f->r[i + 1], (f->n - i - 1) * sizeof(*f->r)); f->n--; }
        uint8_t *p = blobs[b].base + off;
        pthread_mutex_unlock(&arena_lock);
        if (zero) memset(p, 0, size);
        *blob_out = b; *off_out = (uint32_t)off;
        return p;
      }
    }
  }
  uint32_t b = 1;
  while (b < nblobs && blobs[b].base) b++; /* reuse the number of a released blob */
  if (b == WMTR_MAX_BLOBS) { pthread_mutex_unlock(&arena_lock); return NULL; }
  uint64_t bsize = size > WMTR_ARENA_BLOB_BYTES ? size : WMTR_ARENA_BLOB_BYTES;
  uint8_t *p = T->add_blob(T, b, bsize);
  if (!p) { pthread_mutex_unlock(&arena_lock); LOG(0, "add_blob %u (%llu bytes) failed\n", b, (unsigned long long)bsize); return NULL; }
  blobs[b].base = p; blobs[b].size = bsize; blobs[b].id = b; blob_kind[b] = kind;
  if (b == nblobs) nblobs++;
  if (bsize > size) range_add(&blob_free[b], size, bsize - size, NULL);
  pthread_mutex_unlock(&arena_lock);
  LOG(2, "arena blob %u (kind %u): %llu MiB\n", b, kind, (unsigned long long)(bsize >> 20));
  *blob_out = b; *off_out = 0;
  return p;
}

static void
arena_free(uint32_t blob, uint32_t off, uint64_t size) {
  if (!blob || !size) return;
  size = (size + WMTR_PAGE - 1) & ~(uint64_t)(WMTR_PAGE - 1);
  pthread_mutex_lock(&arena_lock);
  if (blob >= nblobs || !blobs[blob].base) { pthread_mutex_unlock(&arena_lock); return; }
  if (size >= (64u << 10)) {
    uint8_t *addr = blobs[blob].base + off;
    blob_pinned[blob]++;
    pthread_mutex_unlock(&arena_lock);
    arena_advise_free(addr, size);
    pthread_mutex_lock(&arena_lock);
    if (blob_pinned[blob]) blob_pinned[blob]--;
    if (blobs[blob].base) {
      arena_put_locked(blob, off, size, 1, NULL);
      arena_trim_locked();
    }
    pthread_mutex_unlock(&arena_lock);
    return;
  }
  struct range adv = {0, 0};
  arena_put_locked(blob, off, size, 0, &adv);
  if (adv.size >= (64u << 10)) {
    uint8_t *addr = blobs[blob].base + adv.off;
    blob_pinned[blob]++;
    pthread_mutex_unlock(&arena_lock);
    arena_advise_free(addr, adv.size);
    pthread_mutex_lock(&arena_lock);
    if (blob_pinned[blob]) blob_pinned[blob]--;
    if (blobs[blob].base) arena_put_locked(blob, adv.off, adv.size, 1, NULL);
  }
  arena_trim_locked();
  pthread_mutex_unlock(&arena_lock);
}

/* after a sync call: take the host's frees and trim, only when there is something to do */
static void
arena_maintain(void) {
  if (__atomic_load_n(&R->free_head, __ATOMIC_RELAXED) == __atomic_load_n(&R->free_tail, __ATOMIC_RELAXED) &&
      atomic_load_explicit(&arena_idle_bytes, memory_order_relaxed) <= arena_keep_bytes &&
      atomic_load_explicit(&arena_idle_stage_bytes, memory_order_relaxed) <= arena_stage_keep_bytes())
    return;
  pthread_mutex_lock(&arena_lock);
  drain_host_frees_locked();
  arena_trim_locked();
  pthread_mutex_unlock(&arena_lock);
}

/* ---------------------------------------------------------------------------------------------
 * request builder (thread-local scratch) */
#define MAX_OUT 32
#define MAX_STAGE 8
struct out_dst { void *dst; uint32_t size; uint8_t *arena; /* non-NULL: output landed in arena */ };
struct stage { uint32_t blob, off, field_off; uint64_t size, aligned_size; };
struct builder {
  uint8_t *buf; uint32_t cap, len; /* payload */
  uint32_t params_size;
  uint32_t *relocs; int n_reloc, cap_reloc;
  struct wmtr_out outs[MAX_OUT]; struct out_dst dsts[MAX_OUT]; int n_out;
  struct stage stages[MAX_STAGE]; int n_stage;
  int force_sync;
  int low_priority;
  int error;
};
static __thread struct builder B;
static __thread int tls_low_priority;

__attribute__((visibility("default"))) void
wmtr_set_low_priority(int low) {
  tls_low_priority = low ? 1 : 0;
}

static void
b_thread_cleanup(void) {
  free(B.buf); B.buf = NULL; B.cap = B.len = 0;
  free(B.relocs); B.relocs = NULL; B.n_reloc = B.cap_reloc = 0;
}

static uint32_t
b_grow(uint32_t need) {
  if (B.len + need > B.cap) {
    uint32_t nc = B.cap ? B.cap : 65536;
    while (nc < B.len + need) nc *= 2;
    B.buf = realloc(B.buf, nc);
    B.cap = nc;
  }
  uint32_t o = B.len;
  B.len += WMTR_ALIGN8(need);
  return o;
}

static void
b_begin(const void *params, uint32_t size) {
  B.len = 0; B.n_reloc = 0; B.n_out = 0; B.n_stage = 0; B.force_sync = 0; B.low_priority = 0; B.error = 0;
  B.params_size = size;
  uint32_t o = b_grow(size ? size : 8);
  memset(B.buf + o, 0, WMTR_ALIGN8(size ? size : 8));
  if (size) memcpy(B.buf + o, params, size);
}

static void
b_reloc(uint32_t field_off, uint64_t value) {
  memcpy(B.buf + field_off, &value, 8);
  if (B.n_reloc == B.cap_reloc) {
    if (B.n_reloc == 65535) { B.error = 1; return; } /* the header counts relocations in 16 bits */
    B.cap_reloc = B.cap_reloc ? B.cap_reloc * 2 : 256;
    if (B.cap_reloc > 65535) B.cap_reloc = 65535;
    B.relocs = realloc(B.relocs, B.cap_reloc * sizeof *B.relocs);
  }
  B.relocs[B.n_reloc++] = field_off;
}

/* copy `size` input bytes the field at `field_off` points to; returns the payload offset of the copy
 * (inline) or UINT32_MAX when staged in the arena */
static uint32_t
b_in(uint32_t field_off, const void *src, uint64_t size) {
  if (!src) { uint64_t z = 0; memcpy(B.buf + field_off, &z, 8); return UINT32_MAX; }
  if (size > INLINE_IN_MAX && B.n_stage < MAX_STAGE) {
    uint32_t blob, off;
    uint64_t rounded = (size + WMTR_PAGE - 1) & ~(uint64_t)(WMTR_PAGE - 1);
    uint8_t *p = arena_alloc(size, &blob, &off, 0, BLOB_KIND_STAGE);
    if (p) {
      memcpy(p, src, size);
      B.stages[B.n_stage++] = (struct stage){blob, off, field_off, size, rounded};
      if (size > ASYNC_STAGE_MAX) {
        B.force_sync = 1;
      } else if (atomic_load_explicit(&async_stage_inflight, memory_order_relaxed) + rounded > ASYNC_STAGE_INFLIGHT_CAP) {
        arena_maintain();
        if (atomic_load_explicit(&async_stage_inflight, memory_order_relaxed) + rounded > ASYNC_STAGE_INFLIGHT_CAP)
          B.force_sync = 1;
      }
      b_reloc(field_off, WMTR_REF_ARENA | ((uint64_t)blob << 32) | off);
      return UINT32_MAX;
    }
  }
  uint32_t o = b_grow((uint32_t)size ? (uint32_t)size : 1);
  memcpy(B.buf + o, src, size);
  b_reloc(field_off, WMTR_REF_EXTRA | o);
  return o;
}

static void
b_out(uint32_t field_off, void *dst, uint64_t size, int inout) {
  if (!dst) { uint64_t z = 0; memcpy(B.buf + field_off, &z, 8); return; }
  if (B.n_out == MAX_OUT) { B.error = 1; return; }
  B.force_sync = 1;
  uint32_t used = WMTR_ALIGN8(B.params_size);
  for (int i = 0; i < B.n_out; i++) if (!B.dsts[i].arena && B.outs[i].size) used += WMTR_ALIGN8(B.outs[i].size);
  if (size > INLINE_OUT_MAX || used + WMTR_ALIGN8(size) > WMTR_SLOT_BYTES) {
    uint32_t blob, off;
    uint8_t *p = (B.n_stage < MAX_STAGE) ? arena_alloc(size, &blob, &off, 0, BLOB_KIND_STAGE) : NULL;
    if (!p) { B.error = 1; return; }
    if (inout) memcpy(p, dst, size);
    B.stages[B.n_stage++] = (struct stage){blob, off, field_off, size,
                                           (size + WMTR_PAGE - 1) & ~(uint64_t)(WMTR_PAGE - 1)};
    B.dsts[B.n_out] = (struct out_dst){dst, (uint32_t)size, p};
    B.outs[B.n_out++] = (struct wmtr_out){0, 0}; /* not copied through the slot */
    b_reloc(field_off, WMTR_REF_ARENA | ((uint64_t)blob << 32) | off);
    return;
  }
  uint32_t o = b_grow(size ? (uint32_t)size : 8); /* a zero-length output still needs an in-bounds address */
  if (inout) memcpy(B.buf + o, dst, size);
  else memset(B.buf + o, 0, WMTR_ALIGN8((uint32_t)size));
  B.dsts[B.n_out] = (struct out_dst){dst, (uint32_t)size, NULL};
  B.outs[B.n_out++] = (struct wmtr_out){o, (uint32_t)size};
  b_reloc(field_off, WMTR_REF_EXTRA | o);
}

static void
b_cstr(uint32_t field_off, const char *s) {
  if (!s) { uint64_t z = 0; memcpy(B.buf + field_off, &z, 8); return; }
  b_in(field_off, s, strlen(s) + 1);
}

/* ---------------------------------------------------------------------------------------------
 * ring */
static uint64_t
ring_space(void) {
  return WMTR_RING_BYTES - (R->head - __atomic_load_n(&R->tail, __ATOMIC_ACQUIRE));
}

_Static_assert(offsetof(struct wmtr_slot, data) == 64 &&
               sizeof(struct wmtr_slot) == 64 + WMTR_SLOT_BYTES, "wmtr_slot layout");

static NTSTATUS send_built_flags_aux(uint16_t call, uint16_t extra_flags, void *params, uint32_t params_size,
                                     uint64_t aux[2]);

/* how a call runs on the host (wmtr_calls.inc): picks the reply wait's spin budget (wmtr_spin.h) */
#define WMTR_CLS_A 0
#define WMTR_CLS_S 1
#define WMTR_CLS_B 2
#define WMTR_CLS_C 3
#define WMTR_CLS_N 1
static const uint8_t call_cls[WMTR_NCALLS] = {
#define X(i, n, t, c) [i] = WMTR_CLS_##c,
#include "wmtr_calls.inc"
#undef X
};

static NTSTATUS
send_built_aux(uint16_t call, int sync, void *params, uint32_t params_size, uint64_t aux[2]) {
  if (sync) B.force_sync = 1;
  return send_built_flags_aux(call, 0, params, params_size, aux);
}

static NTSTATUS
send_built(uint16_t call, int sync, void *params, uint32_t params_size) {
  return send_built_aux(call, sync, params, params_size, NULL);
}

static NTSTATUS
send_built_flags(uint16_t call, uint16_t extra_flags, void *params, uint32_t params_size) {
  return send_built_flags_aux(call, extra_flags, params, params_size, NULL);
}

#define ASYNC_BATCH_CAP 65536u
#define ASYNC_BATCH_WATERMARK 20480u
struct async_batch { uint8_t buf[ASYNC_BATCH_CAP]; uint32_t len; };
static __thread struct async_batch AB;

static int
is_batchable_async(uint16_t call, uint16_t extra_flags) {
  if (!async_batch_on || (extra_flags & WMTR_F_CONTROL) || B.n_stage) return 0;
  switch (call) {
  case 30: case 31: case 32:
    return client_handles && (extra_flags & WMTR_F_CLIENT_HANDLE);
  case 17: case 102:
  case 33:
  case 36: case 37: case 38:
  case 58: case 59:
  case 86: case 87:
    return 1;
  default:
    return 0;
  }
}

static uint64_t
ring_write_bytes_locked(const void *src, uint32_t total, uint64_t head) {
  uint32_t pos = (uint32_t)(head % WMTR_RING_BYTES);
  uint32_t to_end = WMTR_RING_BYTES - pos;
  uint64_t need = total + (to_end < total ? to_end : 0);
  for (int spins = 0; ring_space() < need; spins++) {
    if (__atomic_load_n(&R->host_idle, __ATOMIC_SEQ_CST) && wmtr_claim_kick(&R->host_idle)) {
      pthread_mutex_unlock(&ring_lock);
      T->kick(T);
      pthread_mutex_lock(&ring_lock);
      head = R->head;
      pos = (uint32_t)(head % WMTR_RING_BYTES);
      to_end = WMTR_RING_BYTES - pos;
      need = total + (to_end < total ? to_end : 0);
      continue;
    }
    if (spins > 64) {
      pthread_mutex_unlock(&ring_lock);
      sched_yield();
      pthread_mutex_lock(&ring_lock);
      head = R->head;
      pos = (uint32_t)(head % WMTR_RING_BYTES);
      to_end = WMTR_RING_BYTES - pos;
      need = total + (to_end < total ? to_end : 0);
    }
  }
  if (to_end < total) {
    if (to_end >= sizeof(struct wmtr_req)) {
      struct wmtr_req w = {0};
      w.size = to_end; w.flags = WMTR_F_WRAP;
      memcpy(ring_data + pos, &w, sizeof w);
    }
    head += to_end; pos = 0;
  }
  memcpy(ring_data + pos, src, total);
  return head + total;
}

static void
batch_flush_locked(void) {
  if (!AB.len) return;
  uint64_t head = ring_write_bytes_locked(AB.buf, AB.len, R->head);
  __atomic_store_n(&R->head, head, __ATOMIC_RELEASE);
  AB.len = 0;
}

static void
batch_flush(void) {
  if (!AB.len) return;
  pthread_mutex_lock(&ring_lock);
  batch_flush_locked();
  __atomic_thread_fence(__ATOMIC_SEQ_CST);
  int kick = wmtr_claim_kick(&R->host_idle);
  pthread_mutex_unlock(&ring_lock);
  if (kick) T->kick(T);
}

static void
b_free_stages(void) {
  for (int i = 0; i < B.n_stage; i++) arena_free(B.stages[i].blob, B.stages[i].off, B.stages[i].size);
  B.n_stage = 0;
}

static NTSTATUS
send_built_flags_aux(uint16_t call, uint16_t extra_flags, void *params, uint32_t params_size, uint64_t aux[2]) {
  int sync = 0;
  if (B.error) { LOG(0, "call %u: request too complex\n", call); b_free_stages(); return STATUS_UNSUCCESSFUL; }
  sync |= B.force_sync;
  uint64_t async_stage_bytes = 0;
  if (!sync && B.n_stage > 0) {
    if ((extra_flags & WMTR_F_CONTROL) || call == 18 || B.n_out > 0 || B.n_stage > MAX_OUT) {
      sync = 1;
    } else {
      for (int i = 0; i < B.n_stage; i++) {
        B.outs[B.n_out++] = (struct wmtr_out){B.stages[i].field_off, (uint32_t)B.stages[i].aligned_size};
        async_stage_bytes += B.stages[i].aligned_size;
      }
    }
  }
  int slot = my_slot(); /* async requests carry it too: the host keeps per-thread autorelease state */
  struct wmtr_req_ext hdr = {0};
  hdr.h.call = call;
  uint16_t prio = ((B.low_priority || (tls_low_priority && call != 29)) && !(extra_flags & WMTR_F_CONTROL) &&
                   call < WMTR_NCALLS && call_cls[call] == WMTR_CLS_C) ? WMTR_F_LOW_PRIORITY : 0;
  hdr.h.flags = (sync ? WMTR_F_SYNC : 0) | extra_flags | prio;
  hdr.h.slot = slot;
  hdr.h.params_size = params_size;
  hdr.n_reloc = (uint16_t)B.n_reloc;
  hdr.n_out = (uint16_t)B.n_out;
  hdr.payload_size = B.len;
  uint32_t poff = wmtr_req_payload_offset(&hdr);
  uint32_t total = WMTR_ALIGN8(poff + B.len);
  hdr.h.size = total;
  if (total > WMTR_RING_BYTES / 2) { LOG(0, "call %u: request %u bytes too large\n", call, total); b_free_stages(); return STATUS_UNSUCCESSFUL; }
  if (!sync && async_stage_bytes) {
    atomic_fetch_add_explicit(&async_stage_inflight, async_stage_bytes, memory_order_relaxed);
    B.n_stage = 0;
  }

  if (!sync && !async_stage_bytes && is_batchable_async(call, extra_flags) && total <= ASYNC_BATCH_CAP) {
    if (AB.len + total > ASYNC_BATCH_CAP) batch_flush();
    uint8_t *bdst = AB.buf + AB.len;
    uint32_t hdr_end = (uint32_t)(sizeof hdr + 4u * B.n_reloc + sizeof(struct wmtr_out) * B.n_out);
    if (poff > hdr_end) memset(bdst + hdr_end, 0, poff - hdr_end);
    if (total > poff + B.len) memset(bdst + poff + B.len, 0, total - (poff + B.len));
    memcpy(bdst, &hdr, sizeof hdr);
    if (B.n_reloc) memcpy(bdst + sizeof hdr, B.relocs, 4u * B.n_reloc);
    if (B.n_out) memcpy(bdst + sizeof hdr + 4u * B.n_reloc, B.outs, sizeof(struct wmtr_out) * B.n_out);
    memcpy(bdst + poff, B.buf, B.len);
    AB.len += total;
    if (AB.len >= ASYNC_BATCH_WATERMARK) batch_flush();
    return STATUS_SUCCESS;
  }

  pthread_mutex_lock(&ring_lock);
  if (AB.len) batch_flush_locked();
  uint64_t seq = 0;
  if (sync) seq = slots[slot].done_seq + 1;
  hdr.h.seq = seq;
  uint64_t head = R->head;
  uint32_t pos = (uint32_t)(head % WMTR_RING_BYTES);
  uint32_t to_end = WMTR_RING_BYTES - pos;
  uint64_t need = total + (to_end < total ? to_end : 0);
  for (int spins = 0; ring_space() < need; spins++) {
    if (__atomic_load_n(&R->host_idle, __ATOMIC_SEQ_CST) && wmtr_claim_kick(&R->host_idle)) {
      pthread_mutex_unlock(&ring_lock);
      T->kick(T);
      pthread_mutex_lock(&ring_lock);
      head = R->head;
      pos = (uint32_t)(head % WMTR_RING_BYTES);
      to_end = WMTR_RING_BYTES - pos;
      need = total + (to_end < total ? to_end : 0);
      continue;
    }
    if (spins > 64) {
      pthread_mutex_unlock(&ring_lock);
      sched_yield();
      pthread_mutex_lock(&ring_lock);
      head = R->head;
      pos = (uint32_t)(head % WMTR_RING_BYTES);
      to_end = WMTR_RING_BYTES - pos;
      need = total + (to_end < total ? to_end : 0);
    }
  }
  if (to_end < total) {
    if (to_end >= sizeof(struct wmtr_req)) {
      struct wmtr_req w = {0};
      w.size = to_end; w.flags = WMTR_F_WRAP;
      memcpy(ring_data + pos, &w, sizeof w);
    }
    head += to_end; pos = 0;
  }
  uint8_t *dst = ring_data + pos;
  memcpy(dst, &hdr, sizeof hdr);
  if (B.n_reloc) memcpy(dst + sizeof hdr, B.relocs, 4u * B.n_reloc);
  if (B.n_out) memcpy(dst + sizeof hdr + 4u * B.n_reloc, B.outs, sizeof(struct wmtr_out) * B.n_out);
  memcpy(dst + poff, B.buf, B.len);
  __atomic_store_n(&R->head, head + total, __ATOMIC_RELEASE);
  __atomic_thread_fence(__ATOMIC_SEQ_CST);
  int need_kick = wmtr_claim_kick(&R->host_idle);
  pthread_mutex_unlock(&ring_lock);
  if (need_kick) T->kick(T);

  if (!sync) return STATUS_SUCCESS;
  struct wmtr_slot *s = &slots[slot];
  if (__atomic_load_n(&s->done_seq, __ATOMIC_ACQUIRE) < seq) {
    int cls = (extra_flags & WMTR_F_CONTROL) || call >= WMTR_NCALLS ? WMTR_CLS_S : call_cls[call];
    uint64_t spin_ns = wmtr_spin_budget_ns(cls);
    if (!wmtr_spin_wait(&s->done_seq, seq, spin_ns)) {
      __atomic_store_n(&s->waiting, 1, __ATOMIC_SEQ_CST);
      if (__atomic_load_n(&s->done_seq, __ATOMIC_SEQ_CST) < seq)
        T->wait(T, &s->done_seq, seq, slot, 0);
      __atomic_store_n(&s->waiting, 0, __ATOMIC_RELAXED);
      (void)__atomic_load_n(&s->done_seq, __ATOMIC_ACQUIRE);
    }
  }
  if (aux) { aux[0] = s->aux[0]; aux[1] = s->aux[1]; }
  NTSTATUS st = (NTSTATUS)s->status;
  uint32_t slot_out = s->out_size;
  if (slot_out > WMTR_SLOT_BYTES) slot_out = WMTR_SLOT_BYTES;
  /* copy back: params, restoring the caller's pointer fields, then outputs in order */
  if (params && params_size && params_size <= slot_out) {
    uint8_t saved[1024];
    uint32_t n = params_size < sizeof saved ? params_size : sizeof saved;
    memcpy(saved, params, n);
    memcpy(params, (const void *)s->data, params_size);
    for (int i = 0; i < B.n_reloc; i++)
      if (B.relocs[i] + 8 <= n) memcpy((uint8_t *)params + B.relocs[i], saved + B.relocs[i], 8);
  }
  uint32_t o = WMTR_ALIGN8(params_size);
  for (int i = 0; i < B.n_out; i++) {
    if (B.dsts[i].arena) { memcpy(B.dsts[i].dst, B.dsts[i].arena, B.dsts[i].size); continue; }
    if (B.outs[i].size && o <= slot_out && B.outs[i].size <= slot_out - o)
      memcpy(B.dsts[i].dst, (const void *)(s->data + o), B.outs[i].size);
    o += WMTR_ALIGN8(B.outs[i].size);
  }
  b_free_stages();
  arena_maintain();
  return st;
}

/* ---------------------------------------------------------------------------------------------
 * per-object client knowledge */
struct kv { uint64_t k, v; };
struct dyn_map { struct kv *slots; uint32_t cap, count, tombs; };
static struct dyn_map shader_counts;      /* sm50 shader -> NumConstantBuffers | NumArguments << 32 */
static struct dyn_map host_blobs;         /* compiled bitcode host pointers (key) -> size */
static struct dyn_map bitcode_data;       /* sm50_bitcode_t -> Data host pointer (cleaned on case 78) */
static pthread_mutex_t map_lock = PTHREAD_MUTEX_INITIALIZER;

static inline uint32_t
map_hash(uint64_t k) {
  uint64_t x = k * 0x9e3779b97f4a7c15ull;
  return (uint32_t)(x ^ (x >> 32));
}

static void
map_rehash(struct dyn_map *d, uint32_t new_cap) {
  struct kv *ns = calloc(new_cap, sizeof *ns);
  if (!ns) return;
  uint32_t nc = 0;
  for (uint32_t i = 0; i < d->cap; i++) {
    uint64_t k = d->slots[i].k;
    if (!k || k == ~0ull) continue;
    uint32_t pos = map_hash(k) & (new_cap - 1);
    while (ns[pos].k) pos = (pos + 1) & (new_cap - 1);
    ns[pos] = d->slots[i];
    nc++;
  }
  free(d->slots);
  d->slots = ns;
  d->cap = new_cap;
  d->count = nc;
  d->tombs = 0;
}

static void
map_put(struct dyn_map *d, uint64_t k, uint64_t v) {
  if (!k || k == ~0ull) return;
  pthread_mutex_lock(&map_lock);
  if (!d->cap) map_rehash(d, 4096);
  else if ((d->count + d->tombs + 1) * 10 >= d->cap * 7)
    map_rehash(d, d->count * 2 >= d->cap ? d->cap * 2 : d->cap);
  struct kv *m = d->slots;
  uint32_t n = d->cap, i = map_hash(k) & (n - 1);
  int32_t tomb = -1;
  for (uint32_t c = 0; c < n; c++, i = (i + 1) & (n - 1)) {
    if (m[i].k == k) { m[i].v = v; pthread_mutex_unlock(&map_lock); return; }
    if (m[i].k == ~0ull) { if (tomb < 0) tomb = (int32_t)i; }
    else if (m[i].k == 0) {
      uint32_t ins = tomb >= 0 ? (uint32_t)tomb : i;
      if (tomb >= 0) d->tombs--;
      m[ins].k = k; m[ins].v = v; d->count++;
      pthread_mutex_unlock(&map_lock);
      return;
    }
  }
  if (tomb >= 0) {
    m[tomb].k = k; m[tomb].v = v; d->tombs--; d->count++;
  }
  pthread_mutex_unlock(&map_lock);
}

static int
map_get(struct dyn_map *d, uint64_t k, uint64_t *v) {
  if (!k || k == ~0ull) return 0;
  int found = 0;
  pthread_mutex_lock(&map_lock);
  if (d->cap) {
    struct kv *m = d->slots;
    uint32_t n = d->cap, i = map_hash(k) & (n - 1);
    for (uint32_t c = 0; c < n; c++, i = (i + 1) & (n - 1)) {
      if (m[i].k == k) { *v = m[i].v; found = 1; break; }
      if (m[i].k == 0) break;
    }
  }
  pthread_mutex_unlock(&map_lock);
  return found;
}

static int
map_del(struct dyn_map *d, uint64_t k, uint64_t *old_v) {
  if (!k || k == ~0ull) return 0;
  int found = 0;
  pthread_mutex_lock(&map_lock);
  if (d->cap) {
    struct kv *m = d->slots;
    uint32_t n = d->cap, i = map_hash(k) & (n - 1);
    for (uint32_t c = 0; c < n; c++, i = (i + 1) & (n - 1)) {
      if (m[i].k == k) {
        if (old_v) *old_v = m[i].v;
        m[i].k = ~0ull; m[i].v = 0;
        if (d->count) d->count--;
        d->tombs++;
        found = 1;
        break;
      }
      if (m[i].k == 0) break;
    }
  }
  pthread_mutex_unlock(&map_lock);
  return found;
}

/* Answers that never change while the object lives, kept so the call does not wait for the host:
 * - MTLTexture width/height (calls 40, 41): DXMT's presenter asks for the backbuffer's size every frame. Direct-mapped by
 *   handle; an entry is dropped when the handle is released (call 1) or handed out again by a creation (or 66), because
 *   the host reuses addresses.
 * - minimumLinearTextureAlignmentForPixelFormat (call 24): a function of (device, pixel format). Dropped with the
 *   device (call 1). */
#define DIMS_N 1024
struct dims_ent { _Atomic uint64_t h; uint32_t w, ht; /* dimension + 1, 0: not known yet */ };
static struct dims_ent tex_dims[DIMS_N];
#define TEX_FMT_N 1024
struct tex_fmt_ent { _Atomic uint64_t h; uint32_t fmt; };
static struct tex_fmt_ent tex_fmt_cache[TEX_FMT_N];
#define ALIGN_N 32
#define ALIGN_DEVS 4
struct align_ent { uint64_t dev, fmt, val; };
static struct align_ent align_cache[ALIGN_N];
static _Atomic uint64_t align_dev[ALIGN_DEVS]; /* devices with entries in align_cache */
#define DRAWABLE_N 64
struct drawable_ent { _Atomic uint64_t d; uint64_t tex, layer; };
static struct drawable_ent drawable_tex[DRAWABLE_N]; /* drawable -> texture/layer from nextDrawable sideband */
#define LAYER_PROPS_N 16
struct layer_prop_ent { uint64_t layer; uint32_t w, h, fmt; int valid; };
static struct layer_prop_ent layer_props[LAYER_PROPS_N];
static _Atomic uint32_t layer_props_count;
static _Atomic uint64_t layer_props_bloom;
static pthread_mutex_t cache_lock = PTHREAD_MUTEX_INITIALIZER;

static inline uint64_t
layer_bloom_bit(uint64_t layer) {
  return layer ? (1ull << (((uint32_t)((layer >> 4) * 0x9E3779B1u)) & 63u)) : 0ull;
}

static void
layer_props_sync_meta_locked(void) {
  uint32_t cnt = 0;
  uint64_t bloom = 0;
  for (int i = 0; i < LAYER_PROPS_N; i++) {
    if (layer_props[i].layer) {
      cnt++;
      bloom |= layer_bloom_bit(layer_props[i].layer);
    }
  }
  atomic_store_explicit(&layer_props_bloom, bloom, memory_order_release);
  atomic_store_explicit(&layer_props_count, cnt, memory_order_release);
}

static inline struct drawable_ent *
drawable_slot(obj_handle_t d) {
  return &drawable_tex[(uint32_t)((d >> 4) * 0x9E3779B1u) & (DRAWABLE_N - 1)];
}

static int
drawable_get(obj_handle_t d, uint64_t *tex) {
  struct drawable_ent *e = drawable_slot(d);
  int found = 0;
  pthread_mutex_lock(&cache_lock);
  if (atomic_load_explicit(&e->d, memory_order_relaxed) == d && e->tex) { *tex = e->tex; found = 1; }
  pthread_mutex_unlock(&cache_lock);
  return found;
}

static void
drawable_put(obj_handle_t d, uint64_t tex, uint64_t layer) {
  if (!d) return;
  struct drawable_ent *e = drawable_slot(d);
  pthread_mutex_lock(&cache_lock);
  if (tex || layer) {
    atomic_store_explicit(&e->d, d, memory_order_relaxed);
    e->tex = tex;
    e->layer = layer;
  } else if (atomic_load_explicit(&e->d, memory_order_relaxed) == d) {
    atomic_store_explicit(&e->d, 0, memory_order_relaxed);
    e->tex = 0;
    e->layer = 0;
  }
  pthread_mutex_unlock(&cache_lock);
}

static void
layer_props_set(uint64_t layer, uint32_t w, uint32_t h, uint32_t fmt) {
  if (!layer) return;
  pthread_mutex_lock(&cache_lock);
  int empty = -1;
  for (int i = 0; i < LAYER_PROPS_N; i++) {
    if (layer_props[i].layer == layer) {
      layer_props[i] = (struct layer_prop_ent){layer, w, h, fmt, w && h};
      layer_props_sync_meta_locked();
      pthread_mutex_unlock(&cache_lock);
      return;
    }
    if (!layer_props[i].layer && empty < 0) empty = i;
  }
  int slot = empty >= 0 ? empty : (int)(layer % LAYER_PROPS_N);
  layer_props[slot] = (struct layer_prop_ent){layer, w, h, fmt, w && h};
  layer_props_sync_meta_locked();
  pthread_mutex_unlock(&cache_lock);
}

static int
layer_props_for_drawable(uint64_t d, uint32_t *w, uint32_t *h, uint32_t *fmt) {
  if (!d) return 0;
  int ok = 0;
  pthread_mutex_lock(&cache_lock);
  struct drawable_ent *de = drawable_slot(d);
  uint64_t layer = (atomic_load_explicit(&de->d, memory_order_relaxed) == d) ? de->layer : 0;
  if (layer) {
    for (int i = 0; i < LAYER_PROPS_N; i++) {
      if (layer_props[i].layer == layer && layer_props[i].valid) {
        *w = layer_props[i].w; *h = layer_props[i].h; *fmt = layer_props[i].fmt;
        ok = 1;
        break;
      }
    }
  }
  pthread_mutex_unlock(&cache_lock);
  return ok;
}

static inline struct dims_ent *
dims_slot(obj_handle_t h) {
  return &tex_dims[(uint32_t)((h >> 4) * 0x9E3779B1u) & (DIMS_N - 1)];
}

static inline struct tex_fmt_ent *
tex_fmt_slot(obj_handle_t h) {
  return &tex_fmt_cache[(uint32_t)((h >> 4) * 0x9E3779B1u) & (TEX_FMT_N - 1)];
}

static int
tex_fmt_get(obj_handle_t tex, uint32_t *fmt) {
  if (!tex) return 0;
  struct tex_fmt_ent *e = tex_fmt_slot(tex);
  uint32_t f = 0;
  int found = 0;
  pthread_mutex_lock(&cache_lock);
  if (atomic_load_explicit(&e->h, memory_order_relaxed) == tex && e->fmt) { f = e->fmt; found = 1; }
  pthread_mutex_unlock(&cache_lock);
  if (found) *fmt = f;
  return found;
}

static void
tex_fmt_put(obj_handle_t tex, uint32_t fmt) {
  if (!tex || !fmt) return;
  struct tex_fmt_ent *e = tex_fmt_slot(tex);
  pthread_mutex_lock(&cache_lock);
  atomic_store_explicit(&e->h, tex, memory_order_relaxed);
  e->fmt = fmt;
  pthread_mutex_unlock(&cache_lock);
}

static int
dims_get(obj_handle_t tex, int height, uint64_t *v) {
  struct dims_ent *e = dims_slot(tex);
  uint32_t d = 0;
  pthread_mutex_lock(&cache_lock);
  if (atomic_load_explicit(&e->h, memory_order_relaxed) == tex) d = height ? e->ht : e->w;
  pthread_mutex_unlock(&cache_lock);
  if (d) *v = d - 1;
  return d != 0;
}

static void
dims_put(obj_handle_t tex, int height, uint64_t v) {
  if (!tex || v >= 0xffffffffull) return;
  struct dims_ent *e = dims_slot(tex);
  pthread_mutex_lock(&cache_lock);
  if (atomic_load_explicit(&e->h, memory_order_relaxed) != tex) {
    atomic_store_explicit(&e->h, tex, memory_order_relaxed);
    e->w = e->ht = 0;
  }
  if (height) e->ht = (uint32_t)v + 1; else e->w = (uint32_t)v + 1;
  pthread_mutex_unlock(&cache_lock);
}

/* the handle is dead or new: forget what was known about it. One relaxed compare per slot on the release path. */
static void
cache_forget(obj_handle_t h) {
  if (!h) return;
  struct dims_ent *e = dims_slot(h);
  struct tex_fmt_ent *fe = tex_fmt_slot(h);
  struct drawable_ent *de = drawable_slot(h);
  int lp_hit = atomic_load_explicit(&layer_props_count, memory_order_acquire) &&
               (atomic_load_explicit(&layer_props_bloom, memory_order_acquire) & layer_bloom_bit(h));
  int hit = (atomic_load_explicit(&e->h, memory_order_relaxed) == h) ||
            (atomic_load_explicit(&fe->h, memory_order_relaxed) == h) ||
            (atomic_load_explicit(&de->d, memory_order_relaxed) == h) || lp_hit;
  int dev = 0;
  for (int i = 0; i < ALIGN_DEVS; i++) dev |= atomic_load_explicit(&align_dev[i], memory_order_relaxed) == h;
  if (!hit && !dev) return;
  int lp = 0;
  pthread_mutex_lock(&cache_lock);
  if (atomic_load_explicit(&e->h, memory_order_relaxed) == h) { atomic_store_explicit(&e->h, 0, memory_order_relaxed); e->w = e->ht = 0; }
  if (atomic_load_explicit(&fe->h, memory_order_relaxed) == h) { atomic_store_explicit(&fe->h, 0, memory_order_relaxed); fe->fmt = 0; }
  if (atomic_load_explicit(&de->d, memory_order_relaxed) == h) { atomic_store_explicit(&de->d, 0, memory_order_relaxed); de->tex = 0; de->layer = 0; }
  if (atomic_load_explicit(&layer_props_count, memory_order_relaxed)) {
    for (int i = 0; i < LAYER_PROPS_N; i++) if (layer_props[i].layer == h) { layer_props[i].valid = 0; layer_props[i].layer = 0; lp = 1; }
    if (lp) layer_props_sync_meta_locked();
  }
  if (dev) {
    for (int i = 0; i < ALIGN_N; i++) if (align_cache[i].dev == h) align_cache[i].dev = 0;
    for (int i = 0; i < ALIGN_DEVS; i++) if (atomic_load_explicit(&align_dev[i], memory_order_relaxed) == h) atomic_store_explicit(&align_dev[i], 0, memory_order_relaxed);
  }
  pthread_mutex_unlock(&cache_lock);
}

static int
align_get(uint64_t dev, uint64_t fmt, uint64_t *v) {
  int found = 0;
  pthread_mutex_lock(&cache_lock);
  for (int i = 0; i < ALIGN_N; i++)
    if (align_cache[i].dev == dev && align_cache[i].fmt == fmt) { *v = align_cache[i].val; found = 1; break; }
  pthread_mutex_unlock(&cache_lock);
  return found;
}

static void
align_put(uint64_t dev, uint64_t fmt, uint64_t v) {
  static unsigned next;
  if (!dev) return;
  pthread_mutex_lock(&cache_lock);
  int slot = -1;
  for (int i = 0; i < ALIGN_DEVS && slot < 0; i++)
    if (atomic_load_explicit(&align_dev[i], memory_order_relaxed) == dev) slot = i;
  for (int i = 0; i < ALIGN_DEVS && slot < 0; i++)
    if (!atomic_load_explicit(&align_dev[i], memory_order_relaxed)) { atomic_store_explicit(&align_dev[i], dev, memory_order_relaxed); slot = i; }
  if (slot >= 0) { /* more devices than ALIGN_DEVS: not cached */
    struct align_ent *e = &align_cache[next++ % ALIGN_N];
    *e = (struct align_ent){dev, fmt, v};
  }
  pthread_mutex_unlock(&cache_lock);
}

static int
is_block_compressed(uint32_t fmt) {
  uint32_t base = fmt & 0xfff;
  return (base >= 130 && base <= 143) || (base >= 150 && base <= 153); /* MTLPixelFormatBC1..BC5, BC6H, BC7 */
}

static uint32_t texture_format(obj_handle_t tex);

static uint64_t
region_bytes(obj_handle_t texture, struct WMTSize size, uint64_t bytes_per_row, uint64_t bytes_per_image) {
  uint64_t rows = size.height;
  if (is_block_compressed(texture_format(texture))) rows = (size.height + 3) / 4;
  uint64_t depth = size.depth ? size.depth : 1;
  uint64_t last = rows * bytes_per_row;
  if (depth > 1 && bytes_per_image) return (depth - 1) * bytes_per_image + last;
  return last;
}

/* ---------------------------------------------------------------------------------------------
 * shared-event listener: the host queues (listener, Win32 event handle) when an MTLSharedEvent
 * reaches a value; the thread DXMT parks in SharedEventListener_start sets the events here, in the
 * Wine process, with ntdll's NtSetEvent. */
#include <dlfcn.h>
typedef NTSTATUS (*pNtSetEvent)(void *handle, void *prev);
static pthread_mutex_t event_lock = PTHREAD_MUTEX_INITIALIZER;

#ifdef __linux__
#include <link.h>
/* Wine on Linux loads ntdll.so RTLD_LOCAL, so its symbols are not in the global scope: find the
 * loaded ntdll.so and look the symbol up in it (RTLD_NOLOAD: never loads a second copy). */
static int
find_ntdll(struct dl_phdr_info *info, size_t size, void *out) {
  (void)size;
  const char *n = info->dlpi_name;
  size_t l = n ? strlen(n) : 0;
  if (l < 9 || strcmp(n + l - 9, "/ntdll.so")) return 0;
  *(void **)out = dlopen(n, RTLD_NOW | RTLD_NOLOAD);
  return *(void **)out != NULL;
}
#endif

/* ntdll's NtSetEvent in this process (exported for tests) */
__attribute__((visibility("default"))) void *
wmtr_find_nt_set_event(void) {
  void *f = dlsym(RTLD_DEFAULT, "NtSetEvent");
#ifdef __linux__
  void *h = NULL;
  if (!f && dl_iterate_phdr(find_ntdll, &h) && h) f = dlsym(h, "NtSetEvent");
#endif
  return f;
}

/* Stop markers read by another device's listener thread, until their own thread takes them (under event_lock).
 * Never dropped: a lost marker leaves its thread waiting for good. */
static uint64_t *stopped_listeners;
static unsigned n_stopped, cap_stopped;

static void
keep_stopped(uint64_t listener) {
  if (n_stopped == cap_stopped) {
    unsigned cap = cap_stopped ? 2 * cap_stopped : 8;
    uint64_t *a = realloc(stopped_listeners, cap * sizeof *a);
    if (!a) abort(); /* out of memory for 8+ bytes: nothing sensible is left to do */
    stopped_listeners = a;
    cap_stopped = cap;
  }
  stopped_listeners[n_stopped++] = listener;
}

static int
take_stopped(uint64_t listener) {
  for (unsigned i = 0; i < n_stopped; i++)
    if (stopped_listeners[i] == listener) { stopped_listeners[i] = stopped_listeners[--n_stopped]; return 1; }
  return 0;
}

static NTSTATUS
listener_run(uint64_t listener) {
  static _Atomic(pNtSetEvent) set_event_fn;
  pNtSetEvent set_event = atomic_load_explicit(&set_event_fn, memory_order_acquire);
  if (!set_event) {
    set_event = (pNtSetEvent)wmtr_find_nt_set_event();
    if (set_event) atomic_store_explicit(&set_event_fn, set_event, memory_order_release);
  }
  if (!set_event) { LOG(0, "NtSetEvent not found\n"); return STATUS_UNSUCCESSFUL; }
  LOG(2, "listener %llx running\n", (unsigned long long)listener);
  for (;;) {
    pthread_mutex_lock(&event_lock);
    uint64_t t = R->event_tail;
    uint64_t h = __atomic_load_n(&R->event_head, __ATOMIC_ACQUIRE);
    /* All listener threads (one per DXMT device; games can have several) drain the one ring. Every event is a
     * Win32 event of this process, so whichever thread reads it sets it; a stop marker for another device is
     * kept for that device's thread instead of being dropped (dropping it left that thread waiting forever and
     * hung ~CommandQueue's join at exit). */
    for (; t < h; t++) {
      struct wmtr_event e = R->event_ring[t % WMTR_EVENT_RING];
      if (e.event_handle) { set_event((void *)(uintptr_t)e.event_handle, NULL); continue; }
      keep_stopped(e.listener);
    }
    __atomic_store_n(&R->event_tail, t, __ATOMIC_RELEASE);
    int stop = take_stopped(listener);
    pthread_mutex_unlock(&event_lock);
    if (stop) return STATUS_SUCCESS;
    /* A stop marker taken by another thread advanced event_head past every waiter's t, so its owner wakes here
     * (v_wait rechecks at least every 100 ms) and finds it in stopped_listeners. */
    T->wait(T, &R->event_head, t + 1, WMTR_EVENT_SLOT, 0);
  }
}

/* ---------------------------------------------------------------------------------------------
 * call marshalling */
#define OFF(type, field) ((uint32_t)offsetof(type, field))

static uint32_t
cmd_size(int kind, uint16_t type) {
#define CMD(k, e, s) if (kind == WMTR_KIND_##k && type == e) return sizeof(struct s);
  enum { WMTR_KIND_BLIT, WMTR_KIND_COMPUTE, WMTR_KIND_RENDER };
#include "wmtr_cmds.inc"
#undef CMD
  if (type == 0) return sizeof(struct wmtcmd_base);
  return 0;
}

/* copy a command list into extra; `next` and the embedded data pointers become relocations */
static void
marshal_cmds(int kind, uint32_t head_field_off, const struct wmtcmd_base *c) {
  uint32_t link = head_field_off;
  for (; c; c = (const struct wmtcmd_base *)c->next.ptr) {
    uint32_t sz = cmd_size(kind, c->type);
    if (!sz) { LOG(0, "unknown command kind %d type %u\n", kind, c->type); B.error = 1; return; }
    uint32_t o = b_grow(sz);
    memcpy(B.buf + o, c, sz);
    b_reloc(link, WMTR_REF_EXTRA | o);
    link = o + OFF(struct wmtcmd_base, next);
    uint64_t z = 0; memcpy(B.buf + link, &z, 8);
    if (kind == 1 && c->type == WMTComputeCommandSetBytes) {
      const struct wmtcmd_compute_setbytes *b = (const void *)c;
      b_in(o + OFF(struct wmtcmd_compute_setbytes, bytes), b->bytes.ptr, b->length);
    } else if (kind == 2 && c->type == WMTRenderCommandSetFragmentBytes) {
      const struct wmtcmd_render_setbytes *b = (const void *)c;
      b_in(o + OFF(struct wmtcmd_render_setbytes, bytes), b->bytes.ptr, b->length);
    } else if (kind == 2 && c->type == WMTRenderCommandSetViewports) {
      const struct wmtcmd_render_setviewports *b = (const void *)c;
      b_in(o + OFF(struct wmtcmd_render_setviewports, viewports), b->viewports.ptr,
           (uint64_t)b->viewport_count * sizeof(struct WMTViewport));
    } else if (kind == 2 && c->type == WMTRenderCommandSetScissorRects) {
      const struct wmtcmd_render_setscissorrects *b = (const void *)c;
      b_in(o + OFF(struct wmtcmd_render_setscissorrects, scissor_rects), b->scissor_rects.ptr,
           (uint64_t)b->rect_count * sizeof(struct WMTScissorRect));
    }
  }
}

static int
sm50_args_low_prio(const struct SM50_SHADER_COMPILATION_ARGUMENT_DATA *a) {
  for (; a; a = a->next) {
    if (a->type == SM50_SHADER_COMMON) {
      const struct SM50_SHADER_COMMON_DATA *c = (const void *)a;
#ifdef SM50_SHADER_FLAG_LOW_PRIORITY
      if (c->flags & SM50_SHADER_FLAG_LOW_PRIORITY) return 1;
#else
      if ((uint32_t)c->flags & (1u << 30)) return 1;
#endif
    }
  }
  return 0;
}

/* SM50 compile-argument linked list (airconv_public.h) */
static void
marshal_sm50_args(uint32_t field_off, const struct SM50_SHADER_COMPILATION_ARGUMENT_DATA *a) {
  uint32_t link = field_off;
  if (!a) { uint64_t z = 0; memcpy(B.buf + field_off, &z, 8); return; }
  for (; a; a = a->next) {
    uint32_t sz;
    switch (a->type) {
    case SM50_SHADER_EMULATE_VERTEX_STREAM_OUTPUT: sz = sizeof(struct SM50_SHADER_EMULATE_VERTEX_STREAM_OUTPUT_DATA); break;
    case SM50_SHADER_COMMON: sz = sizeof(struct SM50_SHADER_COMMON_DATA); break;
    case SM50_SHADER_PSO_PIXEL_SHADER: sz = sizeof(struct SM50_SHADER_PSO_PIXEL_SHADER_DATA); break;
    case SM50_SHADER_IA_INPUT_LAYOUT: sz = sizeof(struct SM50_SHADER_IA_INPUT_LAYOUT_DATA); break;
    case SM50_SHADER_GS_PASS_THROUGH: sz = sizeof(struct SM50_SHADER_GS_PASS_THROUGH_DATA); break;
    case SM50_SHADER_PSO_GEOMETRY_SHADER: sz = sizeof(struct SM50_SHADER_PSO_GEOMETRY_SHADER_DATA); break;
    case SM50_SHADER_PSO_TESSELLATOR: sz = sizeof(struct SM50_SHADER_PSO_TESSELLATOR_DATA); break;
    /* D3D12: the serialized root signature (ROOT_SIGNATURE2: the vertex stage's, for tessellation) */
    case SM50_SHADER_ROOT_SIGNATURE: case SM50_SHADER_ROOT_SIGNATURE2: sz = sizeof(struct SM50_SHADER_ROOT_SIGNATURE_DATA); break;
    default: LOG(0, "sm50 arg type %u not remotable\n", a->type); B.error = 1; return;
    }
    uint32_t o = b_grow(sz);
    memcpy(B.buf + o, a, sz);
    b_reloc(link, WMTR_REF_EXTRA | o);
    link = o; /* next is the first member */
    uint64_t z = 0; memcpy(B.buf + link, &z, 8);
    if (a->type == SM50_SHADER_EMULATE_VERTEX_STREAM_OUTPUT) {
      const struct SM50_SHADER_EMULATE_VERTEX_STREAM_OUTPUT_DATA *d = (const void *)a;
      b_in(o + OFF(struct SM50_SHADER_EMULATE_VERTEX_STREAM_OUTPUT_DATA, elements), d->elements,
           (uint64_t)d->num_elements * sizeof(struct SM50_STREAM_OUTPUT_ELEMENT));
    } else if (a->type == SM50_SHADER_ROOT_SIGNATURE || a->type == SM50_SHADER_ROOT_SIGNATURE2) {
      const struct SM50_SHADER_ROOT_SIGNATURE_DATA *d = (const void *)a;
      b_in(o + OFF(struct SM50_SHADER_ROOT_SIGNATURE_DATA, bytecode), d->bytecode, (uint64_t)d->bytecode_length);
    } else if (a->type == SM50_SHADER_IA_INPUT_LAYOUT) {
      const struct SM50_SHADER_IA_INPUT_LAYOUT_DATA *d = (const void *)a;
      b_in(o + OFF(struct SM50_SHADER_IA_INPUT_LAYOUT_DATA, elements), d->elements,
           (uint64_t)d->num_elements * sizeof(struct SM50_IA_INPUT_ELEMENT));
    }
  }
}

static uint32_t
data_type_size(uint32_t t) {
  /* MTLDataType values used for function constants (bool/int/uint/float families) */
  switch (t) {
  case 53: case 45: case 49: return 1;           /* bool, char, uchar */
  case 54: case 46: case 50: return 2;           /* bool2, char2, uchar2 */
  case 55: case 47: case 51: return 3;
  case 56: case 48: case 52: return 4;
  case 41: case 37: case 16: return 2;           /* short, ushort, half */
  case 42: case 38: case 17: return 4;
  case 43: case 39: case 18: return 6;
  case 44: case 40: case 19: return 8;
  case 29: case 33: case 3: return 4;            /* int, uint, float */
  case 30: case 34: case 4: return 8;
  case 31: case 35: case 5: return 12;
  case 32: case 36: case 6: return 16;
  case 81: case 85: return 8;                    /* long, ulong */
  default: return 16;
  }
}

static uint32_t
texture_format(obj_handle_t tex) {
  uint32_t f;
  if (tex_fmt_get(tex, &f)) return f;
  struct unixcall_generic_obj_uint64_ret p = {tex, 0};
  b_begin(&p, sizeof p);
  send_built(39, 1, &p, sizeof p);
  tex_fmt_put(tex, (uint32_t)p.ret);
  return (uint32_t)p.ret;
}

/* NSAutoreleasePool_alloc_init, MTLCommandQueue_commandBuffer and the command encoder creations: the client assigns the handle and does not
 * wait (WMTR_F_CLIENT_HANDLE). DXMT only passes these results back to later calls, which the ring orders after
 * the creation; a failed creation is reported by the host and the calls using its handle fail there. */
static _Atomic uint64_t next_handle, next_cb_handle;
static _Atomic uint32_t next_pool[WMTR_SLOTS];
static _Atomic uint64_t layer_gen, layer_clean_gen;

static int
layer_is_ready(uint64_t layer) {
  if (!layer) return 0;
  for (uint32_t i = 0; i < WMTR_READY_LAYERS; i++)
    if (__atomic_load_n(&R->ready_layers[i], __ATOMIC_ACQUIRE) == layer) return 1;
  return 0;
}

static NTSTATUS
send_client_handle(uint16_t call, void *params, uint32_t size) {
  uint64_t handle;
  uint32_t ret_off;
  b_begin(params, size);
  if (call == 10) {
    int slot = my_slot();
    uint32_t seq = atomic_fetch_add_explicit(&next_pool[slot], 1, memory_order_relaxed) + 1;
    handle = WMTR_HANDLE_TAG | WMTR_HANDLE_POOL | ((uint64_t)slot << 32) | seq;
    ret_off = OFF(struct unixcall_generic_obj_ret, ret);
  } else if (call == 11) {
    handle = WMTR_HANDLE_TAG | WMTR_HANDLE_CB | ((atomic_fetch_add_explicit(&next_cb_handle, 1, memory_order_relaxed) + 1) & (WMTR_HANDLE_DRAWABLE - 1));
    ret_off = OFF(struct unixcall_generic_obj_obj_ret, ret);
  } else {
    uint64_t tag_space = (call == 66 || call == 67) ? WMTR_HANDLE_DRAWABLE : 0ull;
    handle = WMTR_HANDLE_TAG | tag_space | ((atomic_fetch_add_explicit(&next_handle, 1, memory_order_relaxed) + 1) & (WMTR_HANDLE_DRAWABLE - 1));
    ret_off = (call == 30 || call == 66 || call == 67)
                  ? OFF(struct unixcall_generic_obj_obj_ret, ret)
                  : OFF(struct unixcall_generic_obj_uint64_obj_ret, ret);
    if (call == 32)
      b_in(OFF(struct unixcall_generic_obj_uint64_obj_ret, arg),
           (const void *)(uintptr_t)((struct unixcall_generic_obj_uint64_obj_ret *)params)->arg, sizeof(struct WMTRenderPassInfo));
  }
  memcpy(B.buf + ret_off, &handle, 8);
  memcpy((uint8_t *)params + ret_off, &handle, 8);
  return send_built_flags(call, WMTR_F_CLIENT_HANDLE, params, size); /* sync only if the request needs a reply */
}

/* Published command buffer state (wmtr_proto.h): MTLCommandBuffer_status and waitUntilCompleted of a command buffer
 * the host has reported finished are answered from the ring. A buffer this client committed and the host has not
 * reported yet is "committed" (the host could only say committed or scheduled: not finished either way), so DXMT's
 * status / wait / status for each command chunk costs one round trip, the wait, and none once the buffer is done.
 * WMTR_PUBLISHED_STATE=0 asks the host every time again. */
static _Atomic uint64_t cb_committed[WMTR_CB_STATES]; /* handle number of the buffer last committed per entry */

static int
cb_is_client(uint64_t handle) {
  return published_on && (handle & WMTR_REF_MASK) == WMTR_HANDLE_TAG && !(handle & WMTR_HANDLE_POOL);
}

/* the final status the host published for `handle`, 0 when it has not (or the entry is another buffer's) */
static uint32_t
cb_published(uint64_t handle) {
  uint64_t w = __atomic_load_n(&R->cb_state[WMTR_CB_INDEX(handle)], __ATOMIC_ACQUIRE);
  return w >> 8 == WMTR_CB_NUMBER(handle) ? (uint32_t)(w & 0xff) : 0;
}

static NTSTATUS
dispatch(uint16_t call, void *params, uint32_t size, int sync) {
  if (client_handles && (call == 10 || call == 11 || (call >= 30 && call <= 32))) return send_client_handle(call, params, size);
  switch (call) {
  case 12: { /* MTLCommandBuffer_commit */
    uint64_t handle = ((struct unixcall_generic_obj_noret *)params)->handle;
    b_begin(params, size);
    NTSTATUS st = send_built(call, sync, params, size);
    if (st == STATUS_SUCCESS && cb_is_client(handle)) {
      uint64_t idx = WMTR_CB_INDEX(handle), num = WMTR_CB_NUMBER(handle);
      uint64_t cur = atomic_load_explicit(&cb_committed[idx], memory_order_relaxed);
      while (cur < num && !atomic_compare_exchange_weak_explicit(&cb_committed[idx], &cur, num, memory_order_release, memory_order_relaxed)) {}
    }
    return st;
  }
  case 13: { /* MTLCommandBuffer_waitUntilCompleted */
    uint64_t handle = ((struct unixcall_generic_obj_noret *)params)->handle;
    if (!cb_is_client(handle)) { b_begin(params, size); break; }
    if (cb_published(handle)) return STATUS_SUCCESS;
    b_begin(params, size);
    NTSTATUS st = send_built(call, sync, params, size);
    /* the host has waited and published what it found: if that is nothing (the wait failed, the buffer was
     * never committed there), stop answering "committed" for it */
    uint64_t number = WMTR_CB_NUMBER(handle);
    atomic_compare_exchange_strong_explicit(&cb_committed[WMTR_CB_INDEX(handle)], &number, 0, memory_order_release, memory_order_relaxed);
    return st;
  }
  case 14: { /* MTLCommandBuffer_status */
    struct unixcall_generic_obj_uint64_ret *p = params;
    if (cb_is_client(p->handle)) {
      uint64_t idx = WMTR_CB_INDEX(p->handle), num = WMTR_CB_NUMBER(p->handle);
      uint64_t w = __atomic_load_n(&R->cb_state[idx], __ATOMIC_ACQUIRE);
      if ((w >> 8) == num) { p->ret = (uint32_t)(w & 0xff); return STATUS_SUCCESS; }
      if ((w >> 8) < num && atomic_load_explicit(&cb_committed[idx], memory_order_acquire) == num) {
        p->ret = WMTR_CB_STATUS_COMMITTED;
        return STATUS_SUCCESS;
      }
    }
    b_begin(params, size);
    break;
  }
  case 8: { /* NSString_getCString */
    struct unixcall_nsstring_getcstring *p = params;
    b_begin(p, size);
    b_out(OFF(struct unixcall_nsstring_getcstring, buffer_ptr), (void *)(uintptr_t)p->buffer_ptr, p->max_length, 0);
    break;
  }
  case 18: { /* MTLDevice_newBuffer */
    struct unixcall_mtldevice_newbuffer *p = params;
    struct WMTBufferInfo *info = p->info.ptr;
    p->ret = 0;
    uint32_t blob = 0, off = 0;
    void *mem = NULL;
    int private_storage = (info->options & 0xf0) == WMTResourceStorageModePrivate;
    if (!private_storage || info->memory.ptr) {
      /* caller-placed memory (DXMT's CpuPlaced buffers) is not host-visible: back the buffer with arena
       * memory holding the same initial bytes; DXMT reads the pointer back from info->memory */
      mem = arena_alloc(info->length, &blob, &off, !info->memory.ptr, BLOB_KIND_POOL); /* Metal zero-fills a new buffer */
      if (!mem) return STATUS_UNSUCCESSFUL;
      if (info->memory.ptr) {
        memcpy(mem, info->memory.ptr, info->length);
        uint64_t aligned = (info->length + WMTR_PAGE - 1) & ~(uint64_t)(WMTR_PAGE - 1);
        if (aligned > info->length) memset((uint8_t *)mem + info->length, 0, aligned - info->length);
      }
    }
    b_begin(p, size);
    void *caller_mem = info->memory.ptr;
    info->memory.ptr = NULL;
    b_out(OFF(struct unixcall_mtldevice_newbuffer, info), info, sizeof *info, 1);
    (void)caller_mem;
    if (mem) b_reloc(B.outs[0].off + OFF(struct WMTBufferInfo, memory), WMTR_REF_ARENA | ((uint64_t)blob << 32) | off);
    NTSTATUS st = send_built(call, 1, p, size);
    if (!p->ret || st != STATUS_SUCCESS) {
      if (mem) arena_free(blob, off, info->length);
      info->memory.ptr = caller_mem;
    } else {
      info->memory.ptr = mem;
    }
    return st;
  }
  case 19: b_begin(params, size); b_out(OFF(struct unixcall_mtldevice_newsamplerstate, info), ((struct unixcall_mtldevice_newsamplerstate *)params)->info.ptr, sizeof(struct WMTSamplerInfo), 1); break;
  case 20: b_begin(params, size); b_in(OFF(struct unixcall_mtldevice_newdepthstencilstate, info), ((struct unixcall_mtldevice_newdepthstencilstate *)params)->info.ptr, sizeof(struct WMTDepthStencilInfo)); break;
  case 21: case 120: { /* newTexture, newSharedTexture */
    struct unixcall_mtldevice_newtexture *p = params;
    struct WMTTextureInfo *info = p->info.ptr;
    b_begin(p, size);
    b_out(OFF(struct unixcall_mtldevice_newtexture, info), info, sizeof *info, 1);
    NTSTATUS st = send_built(call, 1, p, size);
    cache_forget(p->ret);
    tex_fmt_put(p->ret, info->pixel_format);
    return st;
  }
  case 22: {
    struct unixcall_mtlbuffer_newtexture *p = params;
    struct WMTTextureInfo *info = p->info.ptr;
    b_begin(p, size);
    b_out(OFF(struct unixcall_mtlbuffer_newtexture, info), info, sizeof *info, 1);
    NTSTATUS st = send_built(call, 1, p, size);
    cache_forget(p->ret);
    tex_fmt_put(p->ret, info->pixel_format);
    return st;
  }
  case 23: {
    struct unixcall_mtltexture_newtextureview *p = params;
    b_begin(p, size);
    NTSTATUS st = send_built(call, 1, p, size);
    cache_forget(p->ret);
    tex_fmt_put(p->ret, p->format);
    return st;
  }
  case 24: { /* minimumLinearTextureAlignmentForPixelFormat: asked once per (device, format) */
    struct unixcall_generic_obj_uint64_uint64_ret *p = params;
    uint64_t v;
    if (align_get(p->handle, p->arg, &v)) { p->ret = v; return STATUS_SUCCESS; }
    b_begin(p, size);
    NTSTATUS st = send_built(call, 1, p, size);
    if (st == STATUS_SUCCESS) align_put(p->handle, p->arg, p->ret);
    return st;
  }
  case 40: case 41: { /* MTLTexture_width / height: fixed for the life of the texture */
    struct unixcall_generic_obj_uint64_ret *p = params;
    uint64_t v;
    if (dims_get(p->handle, call == 41, &v)) { p->ret = v; return STATUS_SUCCESS; }
    b_begin(p, size);
    NTSTATUS st = send_built(call, 1, p, size);
    if (st == STATUS_SUCCESS) dims_put(p->handle, call == 41, p->ret);
    return st;
  }
  case 67: { /* MetalLayer_nextDrawable: async client handle once host confirms layer is ready;
              * sync path piggybacks (drawable, drawable.texture) in slot->aux */
    struct unixcall_generic_obj_obj_ret *p = params;
    uint64_t lgen = atomic_load_explicit(&layer_gen, memory_order_acquire);
    if (client_handles && async_drawable && published_on &&
        lgen == atomic_load_explicit(&layer_clean_gen, memory_order_acquire) &&
        layer_is_ready(p->handle)) {
      NTSTATUS ast = send_client_handle(call, params, size);
      if (ast == STATUS_SUCCESS && p->ret) drawable_put(p->ret, 0, p->handle);
      return ast;
    }
    uint64_t aux[2] = {0, 0};
    b_begin(p, size);
    NTSTATUS st = send_built_aux(call, 1, p, size, aux);
    if (st == STATUS_SUCCESS) {
      if (p->ret) {
        if (aux[0] == p->ret && aux[1]) {
          cache_forget(aux[1]);
          drawable_put(p->ret, aux[1], p->handle);
          uint32_t lw = 0, lh = 0, lfmt = 0;
          if (layer_props_for_drawable(p->ret, &lw, &lh, &lfmt)) {
            if (lfmt) tex_fmt_put(aux[1], lfmt);
            dims_put(aux[1], 0, lw);
            dims_put(aux[1], 1, lh);
          }
        } else {
          drawable_put(p->ret, 0, p->handle);
        }
      }
      uint64_t cur = atomic_load_explicit(&layer_clean_gen, memory_order_relaxed);
      while (cur < lgen && !atomic_compare_exchange_weak_explicit(&layer_clean_gen, &cur, lgen, memory_order_release, memory_order_relaxed)) {}
    }
    return st;
  }
  case 66: { /* MetalDrawable_texture: nil -> 0; sideband cache on sync drawable; client handle when async;
              * sync fallback forgets cached dims because the layer recycles drawable texture addresses */
    struct unixcall_generic_obj_obj_ret *p = params;
    if (published_on) {
      if (!p->handle) { p->ret = 0; return STATUS_SUCCESS; }
      uint64_t tex;
      if (drawable_get(p->handle, &tex)) { p->ret = tex; return STATUS_SUCCESS; }
      if (client_handles && async_drawable) {
        obj_handle_t drv = p->handle;
        NTSTATUS ast = send_client_handle(call, params, size);
        if (ast == STATUS_SUCCESS && p->ret) {
          uint32_t lw = 0, lh = 0, lfmt = 0;
          if (layer_props_for_drawable(drv, &lw, &lh, &lfmt)) {
            if (lfmt) tex_fmt_put(p->ret, lfmt);
            dims_put(p->ret, 0, lw);
            dims_put(p->ret, 1, lh);
          }
        }
        return ast;
      }
    }
    obj_handle_t drv = p->handle;
    b_begin(p, size);
    NTSTATUS st = send_built(call, 1, p, size);
    if (st == STATUS_SUCCESS && p->ret) {
      cache_forget(p->ret);
      uint32_t lw = 0, lh = 0, lfmt = 0;
      if (layer_props_for_drawable(drv, &lw, &lh, &lfmt)) {
        if (lfmt) tex_fmt_put(p->ret, lfmt);
        dims_put(p->ret, 0, lw);
        dims_put(p->ret, 1, lh);
      }
    }
    return st;
  }
  case 26: { struct unixcall_generic_obj_uint64_obj_ret *p = params; b_begin(p, size); b_cstr(OFF(struct unixcall_generic_obj_uint64_obj_ret, arg), (const char *)(uintptr_t)p->arg); break; }
  case 29: { struct unixcall_mtldevice_newcomputepso *p = params; const struct WMTComputePipelineInfo *i = p->info.ptr; b_begin(p, size);
#ifdef WMT_IMMUTABLE_BUFFERS_LOW_PRIORITY
    if (i && (i->immutable_buffers & WMT_IMMUTABLE_BUFFERS_LOW_PRIORITY)) B.low_priority = 1;
#else
    if (i && (i->immutable_buffers & (1u << 31))) B.low_priority = 1;
#endif
    uint32_t o = b_in(OFF(struct unixcall_mtldevice_newcomputepso, info), i, sizeof *i);
    if (o != UINT32_MAX) b_in(o + OFF(struct WMTComputePipelineInfo, binary_archives_for_lookup), i->num_binary_archives_for_lookup ? i->binary_archives_for_lookup.ptr : NULL, 8ull * i->num_binary_archives_for_lookup);
    break; }
  case 34: case 131: { struct unixcall_mtldevice_newrenderpso *p = params; b_begin(p, size);
    if (call == 34) { const struct WMTRenderPipelineInfo *i = p->info.ptr;
#ifdef WMT_COMPILE_FLAG_LOW_PRIORITY
      if (i && (i->compile_flags & WMT_COMPILE_FLAG_LOW_PRIORITY)) B.low_priority = 1;
#else
      if (i && (i->padding[0] & 1u)) B.low_priority = 1;
#endif
#ifdef WMT_IMMUTABLE_BUFFERS_LOW_PRIORITY
      if (i && ((i->immutable_vertex_buffers & WMT_IMMUTABLE_BUFFERS_LOW_PRIORITY) ||
                (i->immutable_fragment_buffers & WMT_IMMUTABLE_BUFFERS_LOW_PRIORITY)))
        B.low_priority = 1;
#else
      if (i && ((i->immutable_vertex_buffers & (1u << 31)) ||
                (i->immutable_fragment_buffers & (1u << 31))))
        B.low_priority = 1;
#endif
      uint32_t o = b_in(OFF(struct unixcall_mtldevice_newrenderpso, info), i, sizeof *i);
      if (o != UINT32_MAX) b_in(o + OFF(struct WMTRenderPipelineInfo, binary_archives_for_lookup), i->num_binary_archives_for_lookup ? i->binary_archives_for_lookup.ptr : NULL, 8ull * i->num_binary_archives_for_lookup);
    } else { const struct WMTTileRenderPipelineInfo *i = p->info.ptr;
      uint32_t o = b_in(OFF(struct unixcall_mtldevice_newrenderpso, info), i, sizeof *i);
      if (o != UINT32_MAX) b_in(o + OFF(struct WMTTileRenderPipelineInfo, binary_archives_for_lookup), i->num_binary_archives_for_lookup ? i->binary_archives_for_lookup.ptr : NULL, 8ull * i->num_binary_archives_for_lookup);
    }
    break; }
  case 35: { struct unixcall_mtldevice_newmeshrenderpso *p = params; const struct WMTMeshRenderPipelineInfo *i = p->info.ptr; b_begin(p, size);
#ifdef WMT_COMPILE_FLAG_LOW_PRIORITY
    if (i && (i->compile_flags & WMT_COMPILE_FLAG_LOW_PRIORITY)) B.low_priority = 1;
#else
    if (i && (i->padding[0] & 1u)) B.low_priority = 1;
#endif
#ifdef WMT_IMMUTABLE_BUFFERS_LOW_PRIORITY
    if (i && ((i->immutable_object_buffers & WMT_IMMUTABLE_BUFFERS_LOW_PRIORITY) ||
              (i->immutable_mesh_buffers & WMT_IMMUTABLE_BUFFERS_LOW_PRIORITY) ||
              (i->immutable_fragment_buffers & WMT_IMMUTABLE_BUFFERS_LOW_PRIORITY)))
      B.low_priority = 1;
#else
    if (i && ((i->immutable_object_buffers & (1u << 31)) ||
              (i->immutable_mesh_buffers & (1u << 31)) ||
              (i->immutable_fragment_buffers & (1u << 31))))
      B.low_priority = 1;
#endif
    uint32_t o = b_in(OFF(struct unixcall_mtldevice_newmeshrenderpso, info), i, sizeof *i);
    if (o != UINT32_MAX) b_in(o + OFF(struct WMTMeshRenderPipelineInfo, binary_archives_for_lookup), i->num_binary_archives_for_lookup ? i->binary_archives_for_lookup.ptr : NULL, 8ull * i->num_binary_archives_for_lookup);
    break; }
  case 32: { struct unixcall_generic_obj_uint64_obj_ret *p = params; b_begin(p, size); b_in(OFF(struct unixcall_generic_obj_uint64_obj_ret, arg), (const void *)(uintptr_t)p->arg, sizeof(struct WMTRenderPassInfo)); break; }
  case 36: case 37: case 38: { struct unixcall_generic_obj_cmd_noret *p = params; b_begin(p, size);
    marshal_cmds(call - 36, OFF(struct unixcall_generic_obj_cmd_noret, cmd_head), p->cmd_head.ptr); break; }
  case 45: case 145: { /* replaceRegion (in) / getBytes (out) */
    struct unixcall_mtltexture_replaceregion *p = params;
    uint64_t n = region_bytes(p->texture, p->size, p->bytes_per_row, p->bytes_per_image);
    b_begin(p, size);
    if (call == 45) b_in(OFF(struct unixcall_mtltexture_replaceregion, data), p->data.ptr, n);
    else b_out(OFF(struct unixcall_mtltexture_replaceregion, data), p->data.ptr, n, 0);
    break;
  }
  case 54: { struct unixcall_mtlcapturemanager_startcapture *p = params; const struct WMTCaptureInfo *i = p->info.ptr; b_begin(p, size);
    uint32_t o = b_in(OFF(struct unixcall_mtlcapturemanager_startcapture, info), i, sizeof *i);
    if (o != UINT32_MAX) b_cstr(o + OFF(struct WMTCaptureInfo, output_url), i->output_url.ptr); break; }
  case 56: b_begin(params, size); b_in(OFF(struct unixcall_mtldevice_newfxtemporalscaler, info), ((struct unixcall_mtldevice_newfxtemporalscaler *)params)->info.ptr, sizeof(struct WMTFXTemporalScalerInfo)); break;
  case 57: b_begin(params, size); b_in(OFF(struct unixcall_mtldevice_newfxspatialscaler, info), ((struct unixcall_mtldevice_newfxspatialscaler *)params)->info.ptr, sizeof(struct WMTFXSpatialScalerInfo)); break;
  case 58: b_begin(params, size); b_in(OFF(struct unixcall_mtlcommandbuffer_temporal_scale, props), ((struct unixcall_mtlcommandbuffer_temporal_scale *)params)->props.ptr, sizeof(struct WMTFXTemporalScalerProps)); break;
  case 60: case 61: b_begin(params, size); b_cstr(OFF(struct unixcall_nsstring_string, buffer_ptr), ((struct unixcall_nsstring_string *)params)->buffer_ptr.ptr); break;
  case 70: {
    const struct unixcall_generic_obj_constptr_noret *lp = params;
    const struct WMTLayerProps *props = lp->arg.ptr;
    atomic_fetch_add_explicit(&layer_gen, 1, memory_order_release);
    if (props) layer_props_set(lp->handle, (uint32_t)props->drawable_width, (uint32_t)props->drawable_height, props->pixel_format);
    b_begin(params, size);
    b_in(OFF(struct unixcall_generic_obj_constptr_noret, arg), props, sizeof(struct WMTLayerProps));
    NTSTATUS st = send_built(call, sync, params, size);
    atomic_fetch_add_explicit(&layer_gen, 1, memory_order_release);
    return st;
  }
  case 73: {
    atomic_fetch_add_explicit(&layer_gen, 1, memory_order_release);
    b_begin(params, size);
    NTSTATUS st = send_built(call, sync, params, size);
    atomic_fetch_add_explicit(&layer_gen, 1, memory_order_release);
    return st;
  }
  case 71: b_begin(params, size); b_out(OFF(struct unixcall_generic_obj_ptr_noret, arg), ((struct unixcall_generic_obj_ptr_noret *)params)->arg.ptr, sizeof(struct WMTLayerProps), 0); break;
  case 74: { struct sm50_initialize_params *p = params; b_begin(p, size);
    b_in(OFF(struct sm50_initialize_params, bytecode), p->bytecode, p->bytecode_size);
    b_out(OFF(struct sm50_initialize_params, shader), p->shader, sizeof(sm50_shader_t), 0);
    b_out(OFF(struct sm50_initialize_params, reflection), p->reflection, sizeof(struct MTL_SHADER_REFLECTION), 0);
    b_out(OFF(struct sm50_initialize_params, error), p->error, sizeof(sm50_error_t), 0);
    NTSTATUS st = send_built(call, 1, p, size);
    if (p->shader && p->reflection) {
      const struct MTL_SHADER_REFLECTION *r = p->reflection;
      map_put(&shader_counts, (uint64_t)(uintptr_t)*p->shader, r->NumConstantBuffers | ((uint64_t)r->NumArguments << 32));
    }
    return st;
  }
  case 75: { struct sm50_destroy_params *p = params; map_del(&shader_counts, (uint64_t)(uintptr_t)p->shader, NULL); b_begin(p, size); break; }
  case 76: { struct sm50_compile_params *p = params; b_begin(p, size);
    if (sm50_args_low_prio(p->args)) B.low_priority = 1;
    marshal_sm50_args(OFF(struct sm50_compile_params, args), p->args);
    b_cstr(OFF(struct sm50_compile_params, func_name), p->func_name);
    b_out(OFF(struct sm50_compile_params, bitcode), p->bitcode, sizeof(sm50_bitcode_t), 0);
    b_out(OFF(struct sm50_compile_params, error), p->error, sizeof(sm50_error_t), 0); break; }
  case 81: case 82: case 84: case 85: { /* pipeline compile variants share one layout */
    struct sm50_compile_geometry_pipeline_vertex_params *p = params; b_begin(p, size);
    if (sm50_args_low_prio(p->vertex_args)) B.low_priority = 1;
    marshal_sm50_args(OFF(struct sm50_compile_geometry_pipeline_vertex_params, vertex_args), p->vertex_args);
    b_cstr(OFF(struct sm50_compile_geometry_pipeline_vertex_params, func_name), p->func_name);
    b_out(OFF(struct sm50_compile_geometry_pipeline_vertex_params, bitcode), p->bitcode, sizeof(sm50_bitcode_t), 0);
    b_out(OFF(struct sm50_compile_geometry_pipeline_vertex_params, error), p->error, sizeof(sm50_error_t), 0); break; }
  case 77: { struct sm50_get_compiled_bitcode_params *p = params; b_begin(p, size);
    b_out(OFF(struct sm50_get_compiled_bitcode_params, data_out), p->data_out, sizeof(struct SM50_COMPILED_BITCODE), 0);
    NTSTATUS st = send_built(call, 1, p, size);
    if (p->data_out && p->data_out->Data) {
      uint64_t dp = (uint64_t)(uintptr_t)p->data_out->Data;
      map_put(&host_blobs, dp, p->data_out->Size);
      map_put(&bitcode_data, (uint64_t)(uintptr_t)p->bitcode, dp);
    }
    return st; }
  case 78: {
    struct sm50_destroy_bitcode_params *p = params;
    uint64_t dp = 0;
    if (map_del(&bitcode_data, (uint64_t)(uintptr_t)p->bitcode, &dp)) map_del(&host_blobs, dp, NULL);
    b_begin(p, size); break;
  }
  case 79: { struct sm50_get_error_message_params *p = params; b_begin(p, size);
    b_out(OFF(struct sm50_get_error_message_params, buffer), p->buffer, p->buffer_size, 0); break; }
  case 88: { struct sm50_get_arguments_info_params *p = params; uint64_t c = 0;
    map_get(&shader_counts, (uint64_t)(uintptr_t)p->shader, &c);
    b_begin(p, size);
    b_out(OFF(struct sm50_get_arguments_info_params, constant_buffers), p->constant_buffers, (c & 0xffffffff) * sizeof(struct MTL_SM50_SHADER_ARGUMENT), 0);
    b_out(OFF(struct sm50_get_arguments_info_params, arguments), p->arguments, (c >> 32) * sizeof(struct MTL_SM50_SHADER_ARGUMENT), 0);
    break; }
  case 91: { struct unixcall_enumerate *p = params; b_begin(p, size); b_out(OFF(struct unixcall_enumerate, buffer), p->buffer.ptr, p->buffer_size * 8, 0); break; }
  case 96: b_begin(params, size); b_out(OFF(struct unixcall_generic_obj_ptr_noret, arg), ((struct unixcall_generic_obj_ptr_noret *)params)->arg.ptr, sizeof(struct WMTDisplayDescription), 0); break;
  case 97: b_begin(params, size); b_out(OFF(struct unixcall_generic_obj_constptr_noret, arg), (void *)((struct unixcall_generic_obj_constptr_noret *)params)->arg.ptr, sizeof(struct WMTEDRValue), 0); break;
  case 98: { struct unixcall_mtllibrary_newfunction_with_constants *p = params; b_begin(p, size);
    b_cstr(OFF(struct unixcall_mtllibrary_newfunction_with_constants, name), p->name.ptr);
    const struct WMTFunctionConstant *cs = p->constants.ptr;
    uint32_t o = b_in(OFF(struct unixcall_mtllibrary_newfunction_with_constants, constants), cs, p->num_constants * sizeof *cs);
    if (o != UINT32_MAX)
      for (uint64_t i = 0; i < p->num_constants; i++)
        b_in(o + (uint32_t)(i * sizeof *cs) + OFF(struct WMTFunctionConstant, data), cs[i].data.ptr, data_type_size(cs[i].type));
    break; }
  case 99: b_begin(params, size); b_out(OFF(struct unixcall_query_display_setting, hdr_metadata), ((struct unixcall_query_display_setting *)params)->hdr_metadata.ptr, sizeof(struct WMTHDRMetadata), 0); break;
  case 100: __atomic_fetch_add(&display_updates, 1, __ATOMIC_SEQ_CST); b_begin(params, size); b_in(OFF(struct unixcall_update_display_setting, hdr_metadata), ((struct unixcall_update_display_setting *)params)->hdr_metadata.ptr, sizeof(struct WMTHDRMetadata)); break;
  case 101: { /* WMTQueryDisplaySettingForLayer: from the published display setting when it is this layer's */
    struct unixcall_query_display_setting_for_layer *p = params;
    const struct wmtr_display_state *d = &R->display;
    uint64_t seq = __atomic_load_n(&d->seq, __ATOMIC_ACQUIRE);
    if (published_on && p->layer && p->hdr_metadata.ptr && !(seq & 1) &&
        __atomic_load_n(&d->layer, __ATOMIC_RELAXED) == p->layer) {
      struct WMTHDRMetadata hdr;
      uint64_t version = __atomic_load_n(&d->version, __ATOMIC_RELAXED);
      uint32_t colorspace = __atomic_load_n(&d->colorspace, __ATOMIC_RELAXED);
      uint32_t updates = __atomic_load_n(&d->updates, __ATOMIC_RELAXED);
      uint32_t edr_raw[2] = {
          __atomic_load_n((const volatile uint32_t *)&d->edr[0], __ATOMIC_RELAXED),
          __atomic_load_n((const volatile uint32_t *)&d->edr[1], __ATOMIC_RELAXED),
      };
      float edr[2];
      memcpy(edr, edr_raw, sizeof edr);
      _Static_assert(sizeof hdr <= sizeof d->hdr_metadata && sizeof hdr % 4 == 0 &&
                     offsetof(struct wmtr_display_state, hdr_metadata) % 4 == 0, "hdr_metadata alignment");
      uint32_t *hm32 = (uint32_t *)&hdr;
      const volatile uint32_t *src32 = (const volatile uint32_t *)d->hdr_metadata;
      for (size_t i = 0; i < sizeof hdr / 4; i++) hm32[i] = __atomic_load_n(&src32[i], __ATOMIC_RELAXED);
      __atomic_thread_fence(__ATOMIC_ACQUIRE);
      if (__atomic_load_n(&d->seq, __ATOMIC_RELAXED) == seq && updates == __atomic_load_n(&display_updates, __ATOMIC_SEQ_CST)) {
        p->version = version;
        p->colorspace = (enum WMTColorSpace)colorspace;
        p->edr_value.maximum_edr_color_component_value = edr[0];
        p->edr_value.maximum_potential_edr_color_component_value = edr[1];
        memcpy(p->hdr_metadata.ptr, &hdr, sizeof hdr);
        return STATUS_SUCCESS;
      }
    }
    b_begin(params, size);
    b_out(OFF(struct unixcall_query_display_setting_for_layer, hdr_metadata), p->hdr_metadata.ptr, sizeof(struct WMTHDRMetadata), 0);
    break;
  }
  case 107: { struct unixcall_mtlbuffer_updatecontents *p = params; b_begin(p, size); b_in(OFF(struct unixcall_mtlbuffer_updatecontents, data), p->data.ptr, p->length); break; }
  case 112: { struct unixcall_mtldevice_newbinaryarchive *p = params; b_begin(p, size); b_cstr(OFF(struct unixcall_mtldevice_newbinaryarchive, url), p->url.ptr); break; }
  case 113: { struct unixcall_mtlbinaryarchive_serialize *p = params; b_begin(p, size); b_cstr(OFF(struct unixcall_mtlbinaryarchive_serialize, url), p->url.ptr); break; }
  case 114: { /* DispatchData_alloc_init(native_ptr, length): copy guest bytes unless it is host bitcode */
    struct unixcall_generic_obj_uint64_obj_ret *p = params; uint64_t hs;
    b_begin(p, size);
    if (!map_get(&host_blobs, p->handle, &hs))
      b_in(OFF(struct unixcall_generic_obj_uint64_obj_ret, handle), (const void *)(uintptr_t)p->handle, p->arg);
    break; }
  case 115: case 117: { struct unixcall_cache_alloc_init *p = params; b_begin(p, size); b_cstr(OFF(struct unixcall_cache_alloc_init, path), p->path.ptr); break; }
  case 116: { struct unixcall_cache_get *p = params; b_begin(p, size); b_in(OFF(struct unixcall_cache_get, key), p->key.ptr, p->key_length); break; }
  case 118: { struct unixcall_cache_set *p = params; b_begin(p, size); b_in(OFF(struct unixcall_cache_set, key), p->key.ptr, p->key_length); break; }
  case 119: { struct unixcall_setmetalcachepath *p = params; b_begin(p, size); b_cstr(OFF(struct unixcall_setmetalcachepath, path), p->path.ptr); break; }
  case 128: { struct unixcall_mtlcountersamplebuffer_resolvecounterrange *p = params; b_begin(p, size); b_out(OFF(struct unixcall_mtlcountersamplebuffer_resolvecounterrange, data_out), p->data_out.ptr, p->data_length, 0); break; }
  case 129: { struct unixcall_mtlcommandbuffer_blitcommandencoderwithsamplebuffers *p = params; b_begin(p, size); b_in(OFF(struct unixcall_mtlcommandbuffer_blitcommandencoderwithsamplebuffers, attachments), p->attachments.ptr, p->num_attachments * sizeof(struct WMTSampleBufferAttachmentInfo)); break; }
  case 133: case 134: { struct unixcall_mtlresidencyset_addallocations *p = params; b_begin(p, size); b_in(OFF(struct unixcall_mtlresidencyset_addallocations, allocations), p->allocations.ptr, p->count * 8); break; }
  case 138: b_begin(params, size); b_in(OFF(struct unixcall_mtldevice_newheap, info), ((struct unixcall_mtldevice_newheap *)params)->info.ptr, sizeof(struct WMTHeapInfo)); break;
  case 140: b_begin(params, size); b_out(OFF(struct unixcall_mtldevice_heaptexturesizeandalign, info), ((struct unixcall_mtldevice_heaptexturesizeandalign *)params)->info.ptr, sizeof(struct WMTTextureInfo), 1); break;
  case 141: { struct unixcall_mtlheap_newbuffer *p = params; struct WMTBufferInfo *i = p->info.ptr; b_begin(p, size);
    b_out(OFF(struct unixcall_mtlheap_newbuffer, info), i, sizeof *i, 1);
    NTSTATUS st = send_built(call, 1, p, size);
    if (i->memory.ptr) { LOG(1, "heap buffer contents are host memory; CPU access unavailable\n"); i->memory.ptr = NULL; }
    return st; }
  case 142: { struct unixcall_mtlheap_newtexture *p = params; struct WMTTextureInfo *i = p->info.ptr; b_begin(p, size);
    b_out(OFF(struct unixcall_mtlheap_newtexture, info), i, sizeof *i, 1);
    NTSTATUS st = send_built(call, 1, p, size);
    cache_forget(p->ret);
    tex_fmt_put(p->ret, i->pixel_format);
    return st; }
  case 143: b_begin(params, size); b_out(OFF(struct unixcall_mtldevice_newicb, info), ((struct unixcall_mtldevice_newicb *)params)->info.ptr, sizeof(struct WMTIndirectCommandBufferInfo), 1); break;
  case 144: { struct unixcall_mtldevice_newlibrarywithsource *p = params; b_begin(p, size); b_in(OFF(struct unixcall_mtldevice_newlibrarywithsource, source), p->source.ptr, p->length); break; }
  case 109: return listener_run(((struct unixcall_generic_obj_noret *)params)->handle);
  default: b_begin(params, size); break;
  }
  return send_built(call, sync, params, size);
}

/* ---------------------------------------------------------------------------------------------
 * entry points */
#define WMTR_SYNC_A 0
#define WMTR_SYNC_S 1
#define WMTR_SYNC_B 1
#define WMTR_SYNC_C 1
#define WMTR_SYNC_N 1
static const uint8_t call_sync[WMTR_NCALLS] = {
#define X(i, n, t, c) [i] = WMTR_SYNC_##c,
#include "wmtr_calls.inc"
#undef X
};
static const uint32_t call_size[WMTR_NCALLS] = {
#define X(i, n, t, c) [i] = WMTR_SIZEOF_##c(t),
#define WMTR_SIZEOF_A(t) sizeof(t)
#define WMTR_SIZEOF_S(t) sizeof(t)
#define WMTR_SIZEOF_B(t) sizeof(t)
#define WMTR_SIZEOF_C(t) sizeof(t)
#define WMTR_SIZEOF_N(t) 0
#include "wmtr_calls.inc"
#undef X
};

static NTSTATUS
entry_untraced(uint16_t call, void *params) {
  if (call == 83 && params) { /* WMTSetLowPriorityCompile: client-local TLS flag */
    const struct unixcall_generic_obj_uint64_noret *p = params;
    if (p->handle == 0x574D544C5052494Full) {
      wmtr_set_low_priority(p->arg != 0);
      return STATUS_SUCCESS;
    }
  }
  if (call == 0 || call == 1) { /* retain / release take the handle itself */
    obj_handle_t h = *(obj_handle_t *)params;
    int ready = call == 1 && published_on && async_drawable && layer_is_ready(h);
    if (call == 1) {
      cache_forget(h);
      if (ready) atomic_fetch_add_explicit(&layer_gen, 1, memory_order_release);
    }
    b_begin(params, 8);
    NTSTATUS st = send_built(call, 0, params, 8);
    if (ready) atomic_fetch_add_explicit(&layer_gen, 1, memory_order_release);
    return st;
  }
  return dispatch(call, params, call_size[call], call_sync[call]);
}

static NTSTATUS
entry(uint16_t call, void *params) {
  pthread_once(&init_once, wmtr_init);
  if (!init_ok) return STATUS_UNSUCCESSFUL;
  if (__builtin_expect(trace_f != NULL, 0)) {
    trace_call('>', call, params, call_size[call], 0);
    NTSTATUS st = entry_untraced(call, params);
    trace_call('<', call, params, call_size[call], st);
    return st;
  }
  return entry_untraced(call, params);
}

#define E(n) static NTSTATUS e##n(void *p) { return entry(n, p); }
#define E10(n) E(n##0) E(n##1) E(n##2) E(n##3) E(n##4) E(n##5) E(n##6) E(n##7) E(n##8) E(n##9)
E(0) E(1) E(2) E(3) E(4) E(5) E(6) E(7) E(8) E(9) E10(1) E10(2) E10(3) E10(4) E10(5) E10(6) E10(7) E10(8) E10(9)
E10(10) E10(11) E10(12) E10(13) E(140) E(141) E(142) E(143) E(144) E(145) E(146)
#define P(n) e##n,
#define P10(n) P(n##0) P(n##1) P(n##2) P(n##3) P(n##4) P(n##5) P(n##6) P(n##7) P(n##8) P(n##9)
__attribute__((visibility("default"))) const void *__wine_unix_call_funcs[WMTR_NCALLS] = {
    P(0) P(1) P(2) P(3) P(4) P(5) P(6) P(7) P(8) P(9) P10(1) P10(2) P10(3) P10(4) P10(5) P10(6) P10(7) P10(8) P10(9)
        P10(10) P10(11) P10(12) P10(13) P(140) P(141) P(142) P(143) P(144) P(145) P(146)};
_Static_assert(WMTR_NCALLS == 147, "add entries for new calls above");

/* test hook: wait through the transport for *done >= seq on reply slot `slot` */
__attribute__((visibility("default"))) int
wmtr_debug_wait(volatile uint64_t *done, uint64_t seq, uint32_t slot) {
  pthread_once(&init_once, wmtr_init);
  if (!init_ok) return -1;
  T->wait(T, done, seq, slot, wmtr_spin_budget_ns(WMTR_CLS_S));
  return 0;
}

/* measurement hook: one synchronous no-op round trip through the transport and host executor */
__attribute__((visibility("default"))) int
wmtr_debug_ping(void) {
  pthread_once(&init_once, wmtr_init);
  if (!init_ok) return -1;
  uint64_t dummy = 0;
  b_begin(&dummy, 8);
  B.force_sync = 1;
  return send_built_flags(WMTR_CTL_PING, WMTR_F_CONTROL, &dummy, 8);
}

/* guest VR runtime link (guest/vr/runtime/transport.cpp): one message of the guest VR protocol
 * (guest/vr/include/steamac_vr_guest.h) answered by the executor's VR exporter on this process's own
 * context, so the same ring orders it with the DXMT work. Returns 0 or a negative errno. */
__attribute__((visibility("default"))) int
wmtr_vr_call(const void *req, uint32_t req_size, void *rep, uint32_t rep_cap) {
  pthread_once(&init_once, wmtr_init);
  if (!init_ok) return -ENODEV;
  uint8_t buf[4096] __attribute__((aligned(8)));
  uint32_t size = WMTR_ALIGN8(req_size > rep_cap ? req_size : rep_cap);
  if (!req || !rep || req_size < 8 || size > sizeof buf) return -EINVAL;
  memset(buf, 0, size);
  memcpy(buf, req, req_size);
  b_begin(buf, size);
  B.force_sync = 1;
  NTSTATUS st = send_built_flags(WMTR_CTL_VR_QUERY, WMTR_F_CONTROL, buf, size);
  if (st) return -EIO;
  uint32_t got = ((const uint32_t *)buf)[1]; /* reply header: op, size */
  if (got < 8 || got > rep_cap) return -EPROTO;
  memcpy(rep, buf, got);
  return 0;
}
