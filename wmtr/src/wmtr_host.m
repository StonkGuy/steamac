/* wmtr host executor. Consumes the request ring in order on one thread; calls that may block or
 * compile shaders/pipelines run on dispatch queues (their callers wait for the reply, so program
 * order between client threads is preserved: anything that depends on such a call is enqueued only
 * after its reply). The Metal work itself is DXMT's winemetal_unix.c (wmtr_impl_funcs), unchanged,
 * except for the calls overridden here (memory, presentation, events, paths). */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <os/lock.h>
#include <mach/mach_time.h>

extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *);
#include <pthread.h>
#include <time.h>
#include <setjmp.h>
#include <signal.h>
#include <sys/ucontext.h>
#include <stdatomic.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <malloc/malloc.h>
#include <dlfcn.h>

#define WINEMETAL_API
#include "winemetal_thunks.h"
#include "airconv_thunks.h"
#include "wmtr_store.h"
#include "wmtr_wire.h"
#include "wmtr_host.h"
#include "wmtr_vr.h"
#include "steamac_vr_guest.h"

typedef int NTSTATUS;
typedef NTSTATUS (*impl_fn)(void *);
extern const void *wmtr_impl_funcs[];

#define STATUS_SUCCESS 0
#define STATUS_UNSUCCESSFUL ((NTSTATUS)0xC0000001)
#define STATUS_INVALID_PARAMETER ((NTSTATUS)0xC000000D)

#define WMTR_CLASS_A 0
#define WMTR_CLASS_S 1
#define WMTR_CLASS_B 2
#define WMTR_CLASS_C 3
#define WMTR_CLASS_N 4
static const uint8_t call_class[WMTR_NCALLS] = {
#define X(i, n, t, c) [i] = WMTR_CLASS_##c,
#include "wmtr_calls.inc"
#undef X
};
/* the params struct each call's implementation reads and writes (the client sends exactly this) */
#define WMTR_SIZEOF_A(t) sizeof(t)
#define WMTR_SIZEOF_S(t) sizeof(t)
#define WMTR_SIZEOF_B(t) sizeof(t)
#define WMTR_SIZEOF_C(t) sizeof(t)
#define WMTR_SIZEOF_N(t) 0
static const uint32_t call_params_size[WMTR_NCALLS] = {
#define X(i, n, t, c) [i] = WMTR_SIZEOF_##c(t),
#include "wmtr_calls.inc"
#undef X
};
/* zeroed bytes after every request copy: a WMTR_REF_EXTRA pointer is only checked to start inside the payload,
 * the struct the implementation reads there may run past its end */
#define WMTR_COPY_SLACK 4096u

/* Metal owns copied notification/deallocator blocks beyond a context's lifetime. They retain this
 * small gate, not the executor. Destroy clears host under the same lock used for the entire callback,
 * including wake, so neither the ring nor the embedder can be touched after destroy returns. */
@interface WMTRCallbackState : NSObject {
@public
  pthread_mutex_t lock;
  struct wmtr_host *host;
  _Atomic uint32_t active_wakes;
}
@end
@implementation WMTRCallbackState
- (instancetype)init {
  if ((self = [super init])) pthread_mutex_init(&lock, NULL);
  return self;
}
- (void)dealloc {
  pthread_mutex_destroy(&lock);
  [super dealloc];
}
@end

static pthread_mutex_t stream_capture_lock = PTHREAD_MUTEX_INITIALIZER;
static wmtr_stream_capture_callback stream_capture_callback;
static void *stream_capture_userdata;
static atomic_bool stream_capture_active;

__attribute__((visibility("default"))) void
wmtr_stream_capture_set(wmtr_stream_capture_callback callback, void *userdata) {
  pthread_mutex_lock(&stream_capture_lock);
  stream_capture_callback = callback;
  stream_capture_userdata = userdata;
  atomic_store_explicit(&stream_capture_active, callback != NULL, memory_order_relaxed);
  pthread_mutex_unlock(&stream_capture_lock);
}

static void stream_capture_present(id<MTLCommandBuffer> cb, id drawable) {
  if (!atomic_load_explicit(&stream_capture_active, memory_order_relaxed)) return;
  pthread_mutex_lock(&stream_capture_lock);
  if (stream_capture_callback)
    stream_capture_callback(stream_capture_userdata, (void *)cb, (void *)drawable);
  pthread_mutex_unlock(&stream_capture_lock);
}

@protocol WMTRStreamLayerObserver
- (void)streamLayerChanged:(CAMetalLayer *)layer framebufferOnly:(NSNumber *)requested;
@end

static NSView *resolve_vm_view_for_layer(CALayer *layer) {
  for (CALayer *cur = layer; cur; cur = cur.superlayer) {
    id d = cur.delegate;
    if ([d isKindOfClass:[NSView class]]) {
      for (NSView *v = (NSView *)d; v; v = v.superview) {
        if ([v respondsToSelector:@selector(gameLayersVisible)] ||
            [v respondsToSelector:@selector(streamLayerChanged:framebufferOnly:)])
          return v;
      }
    }
  }
  return nil;
}

static void stream_capture_layer_changed(uint16_t call, uint8_t *params) {
  CAMetalLayer *layer = (CAMetalLayer *)((struct unixcall_generic_obj_noret *)params)->handle;
  if (!layer) return;
  NSNumber *requested = nil;
  if (call == 70) {
    const struct WMTLayerProps *props = ((struct unixcall_generic_obj_constptr_noret *)params)->arg.ptr;
    if (props) requested = @(props->framebuffer_only);
  }
  [layer retain];
  [requested retain];
  dispatch_async(dispatch_get_main_queue(), ^{
    NSView *view = resolve_vm_view_for_layer(layer);
    if (view && [view respondsToSelector:@selector(streamLayerChanged:framebufferOnly:)])
      [(id<WMTRStreamLayerObserver>)view streamLayerChanged:layer framebufferOnly:requested];
    [requested release];
    [layer release];
  });
}

struct pool_state;
#define WMTR_OBJ_IS_CB       (1u << 0)
#define WMTR_OBJ_IN_PATHA    (1u << 1)
#define WMTR_OBJ_IN_FX       (1u << 2)
#define WMTR_OBJ_CB_COMMITTED (1u << 3)
/* open_encoder: an encoder (calls 30/31/32/129) whose endEncoding (33 or batched EndEncoding) has not run yet;
 * encoder_cb: owning command buffer while open_encoder != 0; cb_open_encoders: active open encoders on this command buffer; queue: from call 9 */
struct object_entry {
  uint64_t value, encoder_cb, drawable_cid;
  uint32_t refs, pool_refs, cb_open_encoders;
  uint8_t plain, open_encoder, queue, is_layer, flags;
};
struct drawable_handle_ent { uint64_t id, obj; };
struct pending_ref_ent { uint64_t key; uint32_t count; };
struct cb_qr_ent { uint64_t cb; id client, serving; };
#define PENDING_ALL_LAYERS 1ull
#define PRESENT_JOB_SLAB 64
#define PRESENT_JOB_SLAB_BYTES 4096u

struct present_job;

struct wmtr_host {
  struct wmtr_ring *ring;
  uint8_t *data;
  struct wmtr_slot *slots;
  const struct wmtr_host_ops *ops;
  void *ctx;
  pthread_t thread;
  pthread_mutex_t lock;
  pthread_cond_t cond;
  int kicked, quit;
  int faulted; /* a call of this client faulted (see fault containment) */
  /* the last calls (index, slot, first params after the call), dumped when a call faults */
  struct { uint16_t call, slot; uint32_t st; uint64_t q[4]; } trace[128];
  _Atomic uint32_t trace_n;
  dispatch_queue_t compile_q, compile_low_q, block_q, present_q, fx_present_q;
  _Atomic uint32_t present_inflight;
  _Atomic uint32_t off_drop_inflight;
  _Atomic uint32_t slot_deferred[WMTR_SLOTS];
  _Atomic uint64_t pending_bloom;
  os_unfair_lock pending_lock;
  struct pending_ref_ent *pending_refs;
  uint32_t pending_cap, pending_count, pending_tombs;
  uint16_t pending_bloom_cnt[64];
  os_unfair_lock present_slab_lock;
  struct present_job *present_slab_free;
  uint32_t present_slab_cnt;
  WMTRCallbackState *callbacks; /* the free and event rings' producers (Metal blocks), retired by destroy */
  struct wmtr_free_entry *free_ovf;
  uint32_t n_free_ovf, cap_free_ovf;
  _Atomic uint32_t n_free_ovf_hint;
  struct wmtr_event *event_ovf;
  uint32_t n_event_ovf, cap_event_ovf;
  _Atomic uint32_t n_event_ovf_hint;
  /* views the client created and has not released: released on destroy, so a client that exits
   * without ReleaseMetalView (DXMT never calls it at process exit) does not leave its layer behind */
  pthread_mutex_t view_lock;
  uint64_t *views;
  uint32_t n_views, cap_views;
  /* parsed shaders (SM50Initialize) the client has not destroyed (SM50Destroy): destroyed with the
   * client, so one that exits without SM50Destroy does not leave their IR behind */
  pthread_mutex_t sm50_lock;
  CFMutableSetRef sm50_live;
  /* serializes DXMT's fallback sqlite3 CacheReader (unix/cache.c, SQLITE_OPEN_NOMUTEX) when the
   * launcher's concurrent shader store is absent and call 116 runs on compile_q */
  pthread_mutex_t cache_lock;
  _Atomic uint64_t n_req, n_sync, n_bytes, n_worker, n_sleep;
  /* WMTR_FRAMES attribution: compile jobs (class C) started / running; the rest is read at each present by the
   * executor, which also times the synchronous requests it runs (only while frames are exported) */
  _Atomic uint64_t n_compile;
  _Atomic uint32_t compile_inflight;
  pthread_mutex_t fr_lock;
  uint64_t fr_sync, fr_compile, fr_sleep;
  _Atomic uint64_t fr_sync_max_ns;
  int frames_on;
  _Atomic uint32_t missing_drawable_logs; /* nextDrawable runs on the blocking/present worker */
  _Atomic uint32_t nil_present_logs;
  /* client-assigned encoder/CB handles (WMTR_F_CLIENT_HANDLE): entry handle_slot(handle) */
  struct wmtr_handle { _Atomic uint64_t id; _Atomic uint64_t obj; } *handles;
  pthread_mutex_t handle_locks[64];
  /* eviction-free growable hash map for WMTR_HANDLE_DRAWABLE handles */
  os_unfair_lock drawable_handle_lock;
  struct drawable_handle_ent *drawable_handles;
  uint32_t drawable_handle_cap, drawable_handle_count, drawable_handle_tombs;
  uint64_t drawable_nil_ids[64];
  uint32_t drawable_nil_next;
  os_unfair_lock cb_qr_lock;
  struct cb_qr_ent *cb_qr;
  uint32_t cb_qr_cap, cb_qr_count, cb_qr_tombs;
  os_unfair_lock object_lock;
  struct object_entry *objects;
  uint32_t object_capacity, object_count;
  struct pool_state *pools;
#ifdef WMTR_TESTING
  int strict_objects;
#endif
  /* spin budgets in host cycle/mach ticks */
  _Atomic uint64_t spin_ticks;
  _Atomic uint64_t spin_base_ns;
  _Atomic uint64_t spin_burst_cap_ticks;
  _Atomic uint64_t spin_floor_ticks;
  _Atomic uint64_t spin_min_step_ticks;
  uint64_t cur_spin_ticks;
  int force_zero_spin_once;
  /* VR export (call 146); owned when created from the environment */
  struct wmtr_vr *_Atomic vr;
  int owns_vr;
  _Atomic uint64_t vr_mirror_last_drawable_ns;
  /* queue recovery: client queue -> struct queue_recovery (NULL: off); under callbacks->lock, which keeps
   * the host alive for completion handlers. The times of the last 3 recoveries (under callbacks->lock) */
  CFMutableDictionaryRef queues;
  uint64_t recoveries[3];
  int recovery_paused_logged;
  /* host-published display setting (R->display) and drawable-ready layers (R->ready_layers) */
  pthread_mutex_t display_lock;
  uint64_t display_last_publish_ns;
  uint64_t display_last_layer;
  uint32_t display_gen;
  int display_dirty;
  _Atomic uint32_t ready_layer_count;
  uint32_t ready_layer_next;
};

static int log_level = 1;
#define LOG(lvl, ...) do { if (log_level >= (lvl)) fprintf(stderr, "wmtr-host: " __VA_ARGS__); } while (0)

/* ------------------------------------------------------------------------------------------- *
 * fault containment: the executor runs inside the VMM, and every handle in a request is a raw host
 * pointer the guest sent. A bad one (a client or DXMT bug) must cost that game, not the whole VM: a
 * SIGSEGV/SIGBUS raised while a call executes jumps back to execute(), which fails the call and every
 * later call of that client. Faults anywhere else go to the previously installed handler (or the
 * default action). Cost on the common path: one sigsetjmp per call. */
#ifndef STATUS_ACCESS_VIOLATION
#define STATUS_ACCESS_VIOLATION ((NTSTATUS)0xC0000005)
#endif
static __thread sigjmp_buf *fault_jmp;
static __thread sigjmp_buf *fault_resume_jmp;
static __thread int fault_resume_sig;
static __thread void *fault_addr;
static __thread pthread_mutex_t *fault_unlock;
static __thread os_unfair_lock *fault_unfair_locks[8];
static __thread int fault_unfair_n;
static __thread _Alignas(16) uint8_t fault_stack[4096];

static inline void
wmtr_u_lock(os_unfair_lock *l) {
  os_unfair_lock_lock(l);
  if (fault_jmp && fault_unfair_n < 8) fault_unfair_locks[fault_unfair_n++] = l;
}

static inline void
wmtr_u_unlock(os_unfair_lock *l) {
  for (int i = fault_unfair_n - 1; i >= 0; i--) {
    if (fault_unfair_locks[i] == l) {
      fault_unfair_locks[i] = fault_unfair_locks[--fault_unfair_n];
      break;
    }
  }
  os_unfair_lock_unlock(l);
}
static struct sigaction prev_segv, prev_bus;

static void __attribute__((noreturn))
fault_trampoline(void) {
  sigjmp_buf *jb = fault_resume_jmp;
  int sig = fault_resume_sig;
  fault_resume_jmp = NULL;
  siglongjmp(*jb, sig);
}

static void
fault_handler(int sig, siginfo_t *si, void *uc) {
  if (fault_jmp) {
    sigjmp_buf *jb = fault_jmp;
    fault_jmp = NULL;
    fault_addr = si ? si->si_addr : NULL;
#if defined(__APPLE__) && defined(__aarch64__)
    if (uc) {
      ucontext_t *uctx = (ucontext_t *)uc;
      fault_resume_jmp = jb;
      fault_resume_sig = sig;
      __darwin_arm_thread_state64_set_sp(uctx->uc_mcontext->__ss, (uintptr_t)(fault_stack + sizeof(fault_stack)));
      __darwin_arm_thread_state64_set_pc_fptr(uctx->uc_mcontext->__ss, (void *)fault_trampoline);
      return; /* let kernel sigreturn restore signal mask and clear SS_ONSTACK */
    }
#elif defined(__APPLE__) && defined(__x86_64__)
    if (uc) {
      ucontext_t *uctx = (ucontext_t *)uc;
      fault_resume_jmp = jb;
      fault_resume_sig = sig;
      uctx->uc_mcontext->__ss.__rsp = (uctx->uc_mcontext->__ss.__rsp & ~15ULL) - 8;
      uctx->uc_mcontext->__ss.__rip = (uint64_t)(uintptr_t)fault_trampoline;
      return;
    }
#endif
    siglongjmp(*jb, sig);
  }
  struct sigaction *prev = sig == SIGBUS ? &prev_bus : &prev_segv;
  if (prev->sa_flags & SA_SIGINFO) { prev->sa_sigaction(sig, si, uc); return; }
  if (prev->sa_handler != SIG_DFL && prev->sa_handler != SIG_IGN) { prev->sa_handler(sig); return; }
  sigaction(sig, prev, NULL); /* default action: returning re-executes the fault and dies */
}

static void
fault_install(void) {
  struct sigaction sa = {0};
  sa.sa_sigaction = fault_handler;
  /* execute() uses sigsetjmp(jb, 0) to avoid sigprocmask + sigaltstack syscalls (~50k/s). On the rare
   * fault path, fault_handler redirects the signal return PC to fault_trampoline so the kernel's
   * sigreturn cleanly restores the signal mask and clears SS_ONSTACK before siglongjmp runs. */
  sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
  sigemptyset(&sa.sa_mask);
  sigaction(SIGSEGV, &sa, &prev_segv);
  sigaction(SIGBUS, &sa, &prev_bus);
}

/* ------------------------------------------------------------------------------------------- *
 * per-frame export (WMTR_FRAMES=<path>): one line per presented frame, six numeric columns like the steamac
 * launcher's STEAMAC_PERF_FRAMES (t_ns,flush_ms,shown_ms,copy_ms,upload_ms,vsyncs), so its frame_stats.py,
 * hitches.py and probe_latency.py, which read column 0, read it unchanged. t_ns = completion of the command buffer
 * that presents the drawable, on the mach clock (CLOCK_UPTIME_RAW, the base of CACurrentMediaTime and of Python's
 * time.monotonic_ns on macOS). The launcher's other columns describe the scanout copy path, which wmtr frames do
 * not take, so here they carry what this host's executor did since the previous presenting call (the frame's
 * share of work, taken when the present is executed), to attribute a slow frame:
 *   1  sync       synchronous requests (guest round trips), all classes
 *   2  compiles   class C jobs (shader / pipeline compiles) started
 *   3  compiling  class C jobs still running at the present
 *   4  sleeps     executor sleeps (the ring ran empty past the spin budget: the next request pays a kick)
 *   5  sync_max   longest host execution of a synchronous request run by the executor (us); not the guest's wait,
 *                 and without the class B calls that block by design (nextDrawable, waitUntilCompleted)
 * Off (one getenv) unless set; the executor reads the clock around synchronous requests only while on. */
static pthread_mutex_t frames_lock = PTHREAD_MUTEX_INITIALIZER;
static FILE *
frames_out(void) {
  static FILE *f;
  static _Atomic int tried;
  if (!atomic_load_explicit(&tried, memory_order_acquire)) {
    pthread_mutex_lock(&frames_lock);
    if (!atomic_load_explicit(&tried, memory_order_relaxed)) {
      const char *p = getenv("WMTR_FRAMES");
      if (p && *p) {
        f = fopen(p, "a");
        if (f) setvbuf(f, NULL, _IOLBF, 0);
      }
      atomic_store_explicit(&tried, 1, memory_order_release);
    }
    pthread_mutex_unlock(&frames_lock);
  }
  return f;
}

/* per-call statistics (WMTR_CALLSTATS=<path>): cumulative count, synchronous count and host execution
 * time per call, written every 10 s (and when a client goes away) as CSV snapshots
 * t_ns,call,name,class,count,sync,exec_ns (plus rows 200/201: executor sleeps and kicks, in count);
 * consecutive snapshots give the per-frame call profile of a
 * running game (presentDrawable = calls 47/48) without touching the guest. Off (one getenv) unless set. */
static const char *const call_name[WMTR_NCALLS] = {
#define X(i, n, t, c) [i] = #n,
#include "wmtr_calls.inc"
#undef X
};
static _Atomic uint64_t cs_count[WMTR_NCALLS], cs_sync[WMTR_NCALLS], cs_ns[WMTR_NCALLS];
/* executor sleeps (ring empty after the spin) and kicks (a client woke it): rows 200/201, class 9 */
static _Atomic uint64_t cs_sleeps, cs_kicks;
/* the process's VR link, for rows 210-213 (class 9): frames in count, the stage's cumulative time in exec_ns */
static _Atomic(struct wmtr_vr *) cs_vr;
static const char *const cs_vr_stage[WMTR_VR_STAGES] = {"_vr_submit_to_encoded", "_vr_encoded_to_rendered", "_vr_copy", "_vr_copied_to_sent"};
/* render-pass profile counters (pp_pass / pp_commit below) */
static _Atomic uint64_t pp_cb_count, pp_cb_gpu_ns, pp_passes, pp_load_bytes, pp_store_bytes, pp_resolve_bytes,
    pp_msaa_store_bytes, pp_msaa_passes;
#define PP_SIGS 512
static struct pp_sig { char name[96]; uint64_t count, bytes; } pp_sig[PP_SIGS];
static pthread_mutex_t pp_lock = PTHREAD_MUTEX_INITIALIZER;
/* the order of the last frame's encoders (row 250, one line): R<sig index> render pass, C compute, B blit, | present */
static char pp_seq[2][4096];
static int pp_seq_len, pp_seq_done; /* pp_seq[0] being filled, pp_seq[1] the last complete frame */
static FILE *cs_file;
static pthread_mutex_t cs_lock = PTHREAD_MUTEX_INITIALIZER;

static void
callstats_dump(void) {
  pthread_mutex_lock(&cs_lock);
  if (!cs_file) { pthread_mutex_unlock(&cs_lock); return; }
  uint64_t t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  for (int i = 0; i < WMTR_NCALLS; i++) {
    uint64_t n = atomic_load(&cs_count[i]);
    if (!n) continue;
    fprintf(cs_file, "%llu,%d,%s,%u,%llu,%llu,%llu\n", (unsigned long long)t, i, call_name[i] ? call_name[i] : "?",
            call_class[i], (unsigned long long)n, (unsigned long long)atomic_load(&cs_sync[i]),
            (unsigned long long)atomic_load(&cs_ns[i]));
  }
  fprintf(cs_file, "%llu,200,_executor_sleeps,9,%llu,0,0\n%llu,201,_kicks,9,%llu,0,0\n", (unsigned long long)t,
          (unsigned long long)atomic_load(&cs_sleeps), (unsigned long long)t, (unsigned long long)atomic_load(&cs_kicks));
  struct wmtr_vr *vr = atomic_load(&cs_vr);
  if (vr) {
    struct wmtr_vr_stats v;
    wmtr_vr_get_stats(vr, &v);
    for (int i = 0; i < WMTR_VR_STAGES; i++)
      fprintf(cs_file, "%llu,%d,%s,9,%llu,0,%llu\n", (unsigned long long)t, 210 + i, cs_vr_stage[i],
              (unsigned long long)v.stage_frames, (unsigned long long)v.stage_ns[i]);
    fprintf(cs_file, "%llu,214,_vr_dropped,9,%llu,0,0\n", (unsigned long long)t, (unsigned long long)v.dropped);
    fprintf(cs_file, "%llu,215,_vr_sent,9,%llu,0,0\n", (unsigned long long)t, (unsigned long long)v.sent);
    fprintf(cs_file, "%llu,216,_vr_released,9,%llu,0,0\n", (unsigned long long)t, (unsigned long long)v.released);
    fprintf(cs_file, "%llu,217,_vr_errors,9,%llu,0,0\n", (unsigned long long)t, (unsigned long long)v.errors);
  }
  fprintf(cs_file, "%llu,220,_gpu_cmdbuf,9,%llu,0,%llu\n", (unsigned long long)t, (unsigned long long)atomic_load(&pp_cb_count),
          (unsigned long long)atomic_load(&pp_cb_gpu_ns));
  fprintf(cs_file, "%llu,221,_pass_load_bytes,9,%llu,0,%llu\n%llu,222,_pass_store_bytes,9,%llu,0,%llu\n"
                   "%llu,223,_pass_resolve_bytes,9,%llu,0,%llu\n%llu,224,_pass_msaa_store_bytes,9,%llu,0,%llu\n",
          (unsigned long long)t, (unsigned long long)atomic_load(&pp_passes), (unsigned long long)atomic_load(&pp_load_bytes),
          (unsigned long long)t, (unsigned long long)atomic_load(&pp_passes), (unsigned long long)atomic_load(&pp_store_bytes),
          (unsigned long long)t, (unsigned long long)atomic_load(&pp_passes), (unsigned long long)atomic_load(&pp_resolve_bytes),
          (unsigned long long)t, (unsigned long long)atomic_load(&pp_msaa_passes),
          (unsigned long long)atomic_load(&pp_msaa_store_bytes));
  pthread_mutex_lock(&pp_lock);
  for (int i = 0; i < PP_SIGS; i++)
    if (pp_sig[i].count)
      fprintf(cs_file, "%llu,%d,_sig %s,9,%llu,0,%llu\n", (unsigned long long)t, 230 + i, pp_sig[i].name,
              (unsigned long long)pp_sig[i].count, (unsigned long long)pp_sig[i].bytes);
  if (pp_seq_done) {
    for (char *c = pp_seq[1]; *c; c++) if (*c == ',') *c = ';';
    fprintf(cs_file, "%llu,250,_seq %s,9,1,0,0\n", (unsigned long long)t, pp_seq[1]);
  }
  pthread_mutex_unlock(&pp_lock);
  fflush(cs_file);
  pthread_mutex_unlock(&cs_lock);
}

/* the VR link the snapshots report: `now` replaces it, `was` is forgotten before its owner destroys it */
static void
callstats_vr(struct wmtr_vr *was, struct wmtr_vr *now) {
  pthread_mutex_lock(&cs_lock);
  if (now) atomic_store(&cs_vr, now);
  else if (was && atomic_load(&cs_vr) == was) atomic_store(&cs_vr, NULL);
  pthread_mutex_unlock(&cs_lock);
}

static int cs_state; /* 1 on, 2 off */

/* Turned on at launch (WMTR_CALLSTATS=<path>) or at runtime: while the trigger file exists (default
 * $TMPDIR/wmtr-callstats.on, WMTR_CALLSTATS_TRIGGER overrides) statistics are collected into the path written in
 * it (or <trigger>.csv); removing it writes a last snapshot and stops collecting. The trigger is checked every
 * 5 s (WMTR_CALLSTATS_POLL_MS) by one otherwise idle thread. */
static char cs_trigger[1024];
static int cs_from_env;

static void
callstats_open(const char *path) {
  pthread_mutex_lock(&cs_lock);
  if (!cs_file && path && *path) cs_file = fopen(path, "a");
  if (cs_file) __atomic_store_n(&cs_state, 1, __ATOMIC_RELEASE);
  pthread_mutex_unlock(&cs_lock);
}

static void *
callstats_thread(void *arg) {
  (void)arg;
  pthread_setname_np("wmtr-callstats");
  const char *pe = getenv("WMTR_CALLSTATS_POLL_MS");
  useconds_t poll = (useconds_t)(pe && *pe ? atoi(pe) : 5000) * 1000;
  uint64_t last = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  for (;;) {
    usleep(poll);
    if (!cs_from_env && cs_trigger[0]) {
      int want = access(cs_trigger, F_OK) == 0;
      int on = __atomic_load_n(&cs_state, __ATOMIC_ACQUIRE) == 1;
      if (want && !on) {
        char path[1024] = {0};
        FILE *t = fopen(cs_trigger, "r");
        if (t) { if (!fgets(path, sizeof path, t)) path[0] = 0; fclose(t); }
        path[strcspn(path, "\r\n")] = 0;
        if (!path[0]) snprintf(path, sizeof path, "%s.csv", cs_trigger);
        callstats_open(path);
      } else if (!want && on) {
        callstats_dump();
        pthread_mutex_lock(&cs_lock);
        __atomic_store_n(&cs_state, 2, __ATOMIC_RELEASE);
        fclose(cs_file); cs_file = NULL;
        pthread_mutex_unlock(&cs_lock);
      }
    }
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (now - last >= 10000000000ull) { last = now; callstats_dump(); }
  }
  return NULL;
}

static void
callstats_init(void) {
  const char *p = getenv("WMTR_CALLSTATS");
  if (p && *p) { cs_from_env = 1; callstats_open(p); }
  const char *t = getenv("WMTR_CALLSTATS_TRIGGER");
  if (t && *t) snprintf(cs_trigger, sizeof cs_trigger, "%s", t);
  else {
    char tmp[512];
    if (confstr(_CS_DARWIN_USER_TEMP_DIR, tmp, sizeof tmp)) snprintf(cs_trigger, sizeof cs_trigger, "%swmtr-callstats.on", tmp);
  }
  if (__atomic_load_n(&cs_state, __ATOMIC_ACQUIRE) != 1) __atomic_store_n(&cs_state, 2, __ATOMIC_RELEASE);
  pthread_t th;
  pthread_create(&th, NULL, callstats_thread, NULL);
  pthread_detach(th);
}

static int
callstats_on(void) {
  static pthread_once_t once = PTHREAD_ONCE_INIT;
  if (__builtin_expect(!__atomic_load_n(&cs_state, __ATOMIC_ACQUIRE), 0)) pthread_once(&once, callstats_init);
  return __atomic_load_n(&cs_state, __ATOMIC_RELAXED) == 1;
}

static inline void
callstats_add(uint16_t call, int sync, uint64_t ns) {
  if (call >= WMTR_NCALLS) return;
  atomic_fetch_add_explicit(&cs_count[call], 1, memory_order_relaxed);
  if (sync) atomic_fetch_add_explicit(&cs_sync[call], 1, memory_order_relaxed);
  atomic_fetch_add_explicit(&cs_ns[call], ns, memory_order_relaxed);
}

/* Render-pass profile (with the call statistics only, rows 220-239): GPU time of every committed command
 * buffer, and per render pass the attachments' estimated memory traffic (load / store / MSAA resolve bytes from
 * the attachment sizes and actions) plus the most expensive pass signatures. Shows what a frame's passes cost
 * on a tile GPU (stored MSAA attachments, redundant loads) without a frame capture of the game. */

static uint64_t
pp_tex_bytes(id<MTLTexture> t) {
  if (!t) return 0;
  NSUInteger bpp;
  switch (t.pixelFormat) {
  case MTLPixelFormatRGBA16Float: case MTLPixelFormatRG32Float: case MTLPixelFormatRGBA16Unorm: bpp = 8; break;
  case MTLPixelFormatRGBA32Float: bpp = 16; break;
  case MTLPixelFormatR8Unorm: bpp = 1; break;
  case MTLPixelFormatRG8Unorm: case MTLPixelFormatR16Float: case MTLPixelFormatDepth16Unorm: bpp = 2; break;
  case MTLPixelFormatDepth32Float_Stencil8: bpp = 5; break;
  default: bpp = 4; break;
  }
  return (uint64_t)t.width * t.height * bpp * (t.sampleCount ? t.sampleCount : 1);
}

static void
pp_pass(const struct WMTRenderPassInfo *info) {
  uint64_t load = 0, store = 0, resolve = 0, msaa_store = 0;
  int msaa = 0;
  char sig[96];
  int n = 0;
  for (int i = 0; i < 8; i++) {
    id<MTLTexture> t = (id<MTLTexture>)info->colors[i].texture;
    if (!t) continue;
    uint64_t b = pp_tex_bytes(t);
    int st = info->colors[i].store_action;
    if (info->colors[i].load_action == WMTLoadActionLoad) load += b;
    if (st == WMTStoreActionStore || st == WMTStoreActionStoreAndMultisampleResolve) store += b;
    if (t.sampleCount > 1) {
      msaa = 1;
      if (st == WMTStoreActionStore || st == WMTStoreActionStoreAndMultisampleResolve) msaa_store += b;
    }
    if (info->colors[i].resolve_texture) resolve += pp_tex_bytes((id<MTLTexture>)info->colors[i].resolve_texture);
    if (n < 70)
      n += snprintf(sig + n, sizeof sig - n, "c%lux%lu/f%lu/s%lu/L%d/S%d ", (unsigned long)t.width, (unsigned long)t.height,
                    (unsigned long)t.pixelFormat, (unsigned long)t.sampleCount, info->colors[i].load_action, st);
  }
  id<MTLTexture> d = (id<MTLTexture>)info->depth.texture;
  if (d) {
    uint64_t b = pp_tex_bytes(d);
    if (info->depth.load_action == WMTLoadActionLoad) load += b;
    if (info->depth.store_action == WMTStoreActionStore) store += b;
    if (d.sampleCount > 1 && info->depth.store_action == WMTStoreActionStore) msaa_store += b;
    if (n < 80) n += snprintf(sig + n, sizeof sig - n, "d/s%lu/L%d/S%d", (unsigned long)d.sampleCount, info->depth.load_action,
                              info->depth.store_action);
  }
  if (!n) snprintf(sig, sizeof sig, "no attachments %ux%u", info->render_target_width, info->render_target_height);
  atomic_fetch_add_explicit(&pp_passes, 1, memory_order_relaxed);
  atomic_fetch_add_explicit(&pp_load_bytes, load, memory_order_relaxed);
  atomic_fetch_add_explicit(&pp_store_bytes, store, memory_order_relaxed);
  atomic_fetch_add_explicit(&pp_resolve_bytes, resolve, memory_order_relaxed);
  atomic_fetch_add_explicit(&pp_msaa_store_bytes, msaa_store, memory_order_relaxed);
  if (msaa) atomic_fetch_add_explicit(&pp_msaa_passes, 1, memory_order_relaxed);
  pthread_mutex_lock(&pp_lock);
  int slot = -1;
  for (int i = 0; i < PP_SIGS; i++) {
    if (!pp_sig[i].count) { if (slot < 0) slot = i; continue; }
    if (!strcmp(pp_sig[i].name, sig)) { slot = i; break; }
  }
  if (pp_seq_len < (int)sizeof pp_seq[0] - 8) pp_seq_len += snprintf(pp_seq[0] + pp_seq_len, sizeof pp_seq[0] - pp_seq_len, "R%d ", slot);
  if (slot >= 0) {
    if (!pp_sig[slot].count) snprintf(pp_sig[slot].name, sizeof pp_sig[slot].name, "%s", sig);
    pp_sig[slot].count++;
    pp_sig[slot].bytes += load + store + resolve;
  }
  pthread_mutex_unlock(&pp_lock);
}

static void
pp_event(const char *e) {
  pthread_mutex_lock(&pp_lock);
  if (e[0] == '|') {
    if (pp_seq_len) { memcpy(pp_seq[1], pp_seq[0], sizeof pp_seq[0]); pp_seq_done = 1; }
    pp_seq_len = 0;
    pp_seq[0][0] = 0;
  } else if (pp_seq_len < (int)sizeof pp_seq[0] - 8)
    pp_seq_len += snprintf(pp_seq[0] + pp_seq_len, sizeof pp_seq[0] - pp_seq_len, "%s ", e);
  pthread_mutex_unlock(&pp_lock);
}

static void
pp_commit(id<MTLCommandBuffer> cb) {
  [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
    double g = done.GPUEndTime - done.GPUStartTime;
    if (g > 0 && g < 10) atomic_fetch_add_explicit(&pp_cb_gpu_ns, (uint64_t)(g * 1e9), memory_order_relaxed);
    atomic_fetch_add_explicit(&pp_cb_count, 1, memory_order_relaxed);
  }];
}

/* The launcher's layer policy (VMView: game layer visibility, Metal HUD placement) acts on a layer's Metal
 * HUD only once libMTLHud attached to it, which happens when the layer's first drawable reached the screen.
 * So the view re-applies its policy when a game layer's 1st, 10th and 60th frames are done. */
static char policy_frames_key;
static pthread_mutex_t policy_frames_lock = PTHREAD_MUTEX_INITIALIZER;
static int
layer_policy_due(CALayer *layer) {
  pthread_mutex_lock(&policy_frames_lock);
  NSNumber *n = objc_getAssociatedObject(layer, &policy_frames_key);
  int c = n.intValue + 1;
  int due = 0;
  if (c <= 60) {
    objc_setAssociatedObject(layer, &policy_frames_key, @(c), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    due = (c == 1 || c == 10 || c == 60);
  }
  pthread_mutex_unlock(&policy_frames_lock);
  return due;
}

/* Minimum seconds between a game layer's presents that the embedding launcher asks for (0 = none), read on
 * each present from its exported `steamac_game_present_interval` (a plain atomic load there). A launcher
 * without that symbol (wmtr-server, tests, older launchers) gets no cap. On screen the pacing is Metal's own
 * presentDrawable:afterMinimumDuration:, as DXMT uses for SyncInterval; off screen it is frame_cap_wait. */
static double
present_floor(void) {
  static double (*_Atomic fn)(void);
  static atomic_int resolved;
  if (!atomic_load_explicit(&resolved, memory_order_acquire)) {
    atomic_store(&fn, (double (*)(void))dlsym(RTLD_DEFAULT, "steamac_game_present_interval"));
    atomic_store_explicit(&resolved, 1, memory_order_release);
  }
  double (*f)(void) = atomic_load(&fn);
  double v = f ? f() : 0;
  return v > 0 && v <= 1 ? v : 0;
}

/* Presents `drawable` after at least the launcher's cap when that is longer than the game's own `duration`
 * and returns the duration used; 0 = not paced (the caller presents as the game asked). */
static double
present_paced(id<MTLCommandBuffer> cb, id drawable, double duration, int vr) {
  double floor = vr || !drawable ? 0 : present_floor();
  if (floor <= duration) return 0;
  [cb presentDrawable:(id<MTLDrawable>)drawable afterMinimumDuration:floor];
  return floor;
}

/* Metal enforces the minimum duration only for drawables it shows: with the window minimized, covered or hidden,
 * nextDrawable returns at once and the game runs uncapped. So a capped layer's nextDrawable also waits here.
 * Nanoseconds to wait before the next frame may start; `next` is the earliest start of that frame. A frame that
 * is less than one interval late keeps the schedule (the average stays at the cap); a longer pause, or a cap
 * that became shorter, restarts it. */
static uint64_t
frame_wait_ns(uint64_t *next, uint64_t now, uint64_t interval) {
  if (*next + interval < now || *next > now + interval) *next = now;
  uint64_t wait = *next > now ? *next - now : 0;
  *next += interval;
  return wait;
}

/* Before nextDrawable of `layer` (call 67, on a worker where that call may block anyway). */
static void
frame_cap_wait(uint64_t layer, int vr) {
  static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
  static struct { uint64_t layer, next; } slots[8]; /* game layers seen last; one or two in practice */
  double floor = vr || !layer ? 0 : present_floor();
  if (floor <= 0) return;
  uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  os_unfair_lock_lock(&lock);
  unsigned s = 0;
  for (unsigned i = 0; i < 8; i++) {
    if (slots[i].layer == layer) { s = i; break; }
    if (slots[i].next < slots[s].next) s = i;
  }
  if (slots[s].layer != layer) { slots[s].layer = layer; slots[s].next = now; }
  uint64_t wait = frame_wait_ns(&slots[s].next, now, (uint64_t)(floor * 1e9));
  os_unfair_lock_unlock(&lock);
  if (wait) nanosleep(&(struct timespec){.tv_sec = (time_t)(wait / 1000000000), .tv_nsec = (long)(wait % 1000000000)}, NULL);
}

/* test hooks */
__attribute__((visibility("default"))) uint64_t
wmtr_debug_frame_wait_ns(uint64_t *next, uint64_t now, uint64_t interval) { return frame_wait_ns(next, now, interval); }
__attribute__((visibility("default"))) void
wmtr_debug_frame_cap_wait(uint64_t layer, int vr) { frame_cap_wait(layer, vr); }

/* test hook: present_paced on `cb` (a real command buffer) and `drawable` */
__attribute__((visibility("default"))) double
wmtr_debug_present_paced(void *cb, void *drawable, double duration, int vr) {
  return present_paced((__bridge id<MTLCommandBuffer>)cb, (__bridge id)drawable, duration, vr);
}

static void
layer_policy_on_present(id<MTLCommandBuffer> cb, id drawable) {
  if (![drawable respondsToSelector:@selector(layer)]) return;
  CALayer *layer = [drawable layer];
  if (!layer || !layer_policy_due(layer)) return;
  [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
    (void)b;
    dispatch_async(dispatch_get_main_queue(), ^{
      NSView *view = resolve_vm_view_for_layer(layer);
      if (view && [view respondsToSelector:@selector(gameLayersVisible)])
        [view setValue:[view valueForKey:@"gameLayersVisible"] forKey:@"gameLayersVisible"];
    });
  }];
}

/* Actual drawable timings, not completed-command-buffer or extrapolated scanout times.
 * No executor/context capture: Metal may deliver this after the guest exits. */
static void
trace_drawable_present(id drawable, double duration) {
  static _Atomic int enabled = -1;
  int on = atomic_load_explicit(&enabled, memory_order_relaxed);
  if (on < 0) {
    on = getenv("WMTR_PRESENT_TRACE") != NULL;
    atomic_store_explicit(&enabled, on, memory_order_relaxed);
  }
  if (!on || !drawable) return;
  double submitted = CACurrentMediaTime();
  [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
    double t = shown.presentedTime;
    LOG(0, "present timing: drawable=%llu submitted=%.9f presented=%.9f latency_ms=%.3f minimum_ms=%.3f\n",
        (unsigned long long)shown.drawableID, submitted, t, t > 0 ? (t - submitted) * 1000 : -1, duration * 1000);
  }];
}

/* test hook: how many of `frames` presents of `layer` re-apply the view's policy */
__attribute__((visibility("default"))) int
wmtr_debug_layer_policy_frames(void *layer, int frames) {
  int n = 0;
  for (int i = 0; i < frames; i++) n += layer_policy_due((__bridge CALayer *)layer);
  return n;
}

struct frame_counters { uint64_t sync, compiles, compiling, sleeps, sync_max_us; };

/* at a presenting call: what happened since the last one */
static struct frame_counters
frame_counters_take(struct wmtr_host *h) {
  pthread_mutex_lock(&h->fr_lock);
  uint64_t sync = atomic_load(&h->n_sync), compile = atomic_load(&h->n_compile), sleep = atomic_load(&h->n_sleep);
  uint64_t sync_max = atomic_exchange_explicit(&h->fr_sync_max_ns, 0, memory_order_relaxed);
  struct frame_counters c = {sync - h->fr_sync, compile - h->fr_compile, atomic_load(&h->compile_inflight), sleep - h->fr_sleep,
                             sync_max / 1000};
  h->fr_sync = sync; h->fr_compile = compile; h->fr_sleep = sleep;
  pthread_mutex_unlock(&h->fr_lock);
  return c;
}

static void
frame_record_on_completion(id<MTLCommandBuffer> cb, struct frame_counters c) {
  [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
    (void)b;
    uint64_t t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    pthread_mutex_lock(&frames_lock);
    fprintf(frames_out(), "%llu,%llu,%llu,%llu,%llu,%llu\n", (unsigned long long)t, (unsigned long long)c.sync,
            (unsigned long long)c.compiles, (unsigned long long)c.compiling, (unsigned long long)c.sleeps,
            (unsigned long long)c.sync_max_us);
    pthread_mutex_unlock(&frames_lock);
  }];
}

#include "wmtr_fx.h"

#define VR_MIRROR_INTERVAL_NS 100000000ull /* 10 Hz desktop mirror while VR actively streams */

static inline int
vr_mirror_suppress(struct wmtr_host *h) {
  static _Atomic int keep_mirror = -1;
  int km = atomic_load_explicit(&keep_mirror, memory_order_relaxed);
  if (km < 0) {
    const char *e = getenv("WMTR_VR_MIRROR");
    km = (e && e[0] == '1' && !e[1]) ? 1 : 0;
    atomic_store_explicit(&keep_mirror, km, memory_order_relaxed);
  }
  if (km || !h) return 0;
  struct wmtr_vr *vr = atomic_load_explicit(&h->vr, memory_order_relaxed);
  return vr ? wmtr_vr_is_streaming(vr) : 0;
}

static inline int
vr_mirror_throttle_due(_Atomic uint64_t *last_ns) {
  uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  uint64_t prev = atomic_load_explicit(last_ns, memory_order_relaxed);
  if (prev && now - prev < VR_MIRROR_INTERVAL_NS) return 0;
  return atomic_compare_exchange_strong_explicit(last_ns, &prev, now,
                                                 memory_order_relaxed, memory_order_relaxed);
}


/* ------------------------------------------------------------------------------------------- *
 * shared resources (calls 120-124): DXMT shares a D3D11 MISC_SHARED texture or a shared fence through a Mach port
 * that it registers under a random name with the bootstrap server (121) and that another device looks up (122) and
 * opens (120 with info->mach_port, 124). Every client's executor runs in this process, so a port a client holds is
 * a name in this process and never crosses the VM. The registry is a table here rather than the bootstrap server:
 * the names reach every client and nothing outside, and they go when the client that registered them does. A port
 * a client passes in must be one this host gave a client (an export of 120 or 123, or a look-up). */
struct shared_port { mach_port_t port; struct wmtr_host *owner; };
struct shared_name { char name[sizeof(((struct unixcall_bootstrap *)0)->name)]; mach_port_t port; struct wmtr_host *owner; };
static pthread_mutex_t shared_lock = PTHREAD_MUTEX_INITIALIZER;
static struct shared_port *shared_ports;
static uint32_t n_shared_ports, cap_shared_ports;
static struct shared_name *shared_names;
static uint32_t n_shared_names, cap_shared_names;

static int
grow(void **a, uint32_t n, uint32_t *cap, size_t elem) {
  if (n < *cap) return 1;
  uint32_t c = *cap ? *cap * 2 : 16;
  void *p = realloc(*a, c * elem);
  if (!p) return 0;
  *a = p; *cap = c;
  return 1;
}

/* a port this host gave a client (shared_lock held) */
static int
shared_port_known(mach_port_t port) {
  if (port == MACH_PORT_NULL) return 0;
  for (uint32_t i = 0; i < n_shared_ports; i++) if (shared_ports[i].port == port) return 1;
  for (uint32_t i = 0; i < n_shared_names; i++) if (shared_names[i].port == port) return 1;
  return 0;
}

/* an exported port: its send right is the client's, given back when the client goes */
static void
shared_port_add(struct wmtr_host *h, mach_port_t port) {
  pthread_mutex_lock(&shared_lock);
  if (grow((void **)&shared_ports, n_shared_ports, &cap_shared_ports, sizeof *shared_ports))
    shared_ports[n_shared_ports++] = (struct shared_port){port, h};
  pthread_mutex_unlock(&shared_lock);
}

static int
shared_known(mach_port_t port) {
  pthread_mutex_lock(&shared_lock);
  int k = shared_port_known(port);
  pthread_mutex_unlock(&shared_lock);
  return k;
}

static NTSTATUS
shared_register(struct wmtr_host *h, struct unixcall_bootstrap *p) {
  if (!memchr(p->name, 0, sizeof p->name)) return STATUS_INVALID_PARAMETER;
  NTSTATUS st = STATUS_UNSUCCESSFUL;
  pthread_mutex_lock(&shared_lock);
  if (!shared_port_known(p->mach_port)) st = STATUS_INVALID_PARAMETER;
  else {
    uint32_t i = 0;
    while (i < n_shared_names && strcmp(shared_names[i].name, p->name)) i++;
    /* the table keeps its own send right, as the bootstrap server would */
    if (i == n_shared_names && grow((void **)&shared_names, n_shared_names, &cap_shared_names, sizeof *shared_names) &&
        mach_port_mod_refs(mach_task_self(), p->mach_port, MACH_PORT_RIGHT_SEND, 1) == KERN_SUCCESS) {
      struct shared_name *n = &shared_names[n_shared_names++];
      strcpy(n->name, p->name);
      n->port = p->mach_port;
      n->owner = h;
      st = STATUS_SUCCESS;
    }
  }
  pthread_mutex_unlock(&shared_lock);
  return st;
}

static NTSTATUS
shared_look_up(struct unixcall_bootstrap *p) {
  p->mach_port = MACH_PORT_NULL;
  if (!memchr(p->name, 0, sizeof p->name)) return STATUS_INVALID_PARAMETER;
  pthread_mutex_lock(&shared_lock);
  for (uint32_t i = 0; i < n_shared_names; i++)
    if (!strcmp(shared_names[i].name, p->name)) { p->mach_port = shared_names[i].port; break; }
  pthread_mutex_unlock(&shared_lock);
  return p->mach_port ? STATUS_SUCCESS : STATUS_UNSUCCESSFUL;
}

/* the client is gone: its names and the send rights of its exports */
static void
shared_release(struct wmtr_host *h) {
  pthread_mutex_lock(&shared_lock);
  for (uint32_t i = 0; i < n_shared_names;)
    if (shared_names[i].owner == h) {
      mach_port_deallocate(mach_task_self(), shared_names[i].port);
      shared_names[i] = shared_names[--n_shared_names];
    } else i++;
  for (uint32_t i = 0; i < n_shared_ports;)
    if (shared_ports[i].owner == h) {
      mach_port_deallocate(mach_task_self(), shared_ports[i].port);
      shared_ports[i] = shared_ports[--n_shared_ports];
    } else i++;
  pthread_mutex_unlock(&shared_lock);
}

uint32_t
wmtr_host_shared_names(void) {
  pthread_mutex_lock(&shared_lock);
  uint32_t n = n_shared_names;
  pthread_mutex_unlock(&shared_lock);
  return n;
}

/* ------------------------------------------------------------------------------------------- */
static void
view_track(struct wmtr_host *h, uint64_t v) {
  pthread_mutex_lock(&h->view_lock);
  if (h->n_views == h->cap_views) {
    uint32_t cap = h->cap_views ? h->cap_views * 2 : 4;
    uint64_t *n = realloc(h->views, cap * sizeof *n);
    if (n) { h->views = n; h->cap_views = cap; }
  }
  if (h->n_views < h->cap_views) h->views[h->n_views++] = v;
  pthread_mutex_unlock(&h->view_lock);
}

/* 1 if `v` was a live view of this client (then it is no longer tracked) */
static int
view_untrack(struct wmtr_host *h, uint64_t v) {
  int found = 0;
  pthread_mutex_lock(&h->view_lock);
  for (uint32_t i = 0; i < h->n_views; i++)
    if (h->views[i] == v) { h->views[i] = h->views[--h->n_views]; found = 1; break; }
  pthread_mutex_unlock(&h->view_lock);
  return found;
}

static void *
resolve(struct wmtr_host *h, uint64_t v, uint8_t *payload, uint32_t payload_size) {
  uint64_t tag = v & WMTR_REF_MASK;
  if (tag == WMTR_REF_EXTRA) {
    uint32_t off = (uint32_t)v;
    return off < payload_size ? payload + off : NULL;
  }
  if (tag == WMTR_REF_ARENA) {
    uint32_t blob = (uint32_t)((v >> 32) & 0xffff), off = (uint32_t)v;
    uint64_t size = 0;
    uint8_t *b = h->ops->blob_ptr(h->ctx, blob, &size);
    return (b && off < size) ? b + off : NULL;
  }
  return NULL;
}

/* the `size` bytes the client staged for the pointer field at `field` (one of the request's relocations), or NULL:
 * for a host-side read of a structure a call's implementation would otherwise be the first to dereference */
static void *
staged(struct wmtr_host *h, const struct wmtr_req_ext *r, const uint32_t *relocs, const uint64_t *orig,
       uint8_t *payload, uint32_t field, uint32_t size) {
  for (int i = 0; i < r->n_reloc; i++) {
    if (relocs[i] != field || !orig[i]) continue;
    uint64_t v = orig[i], tag = v & WMTR_REF_MASK;
    uint32_t off = (uint32_t)v;
    if (tag == WMTR_REF_EXTRA) return off <= r->payload_size && size <= r->payload_size - off ? payload + off : NULL;
    if (tag == WMTR_REF_ARENA) {
      uint64_t bsize = 0;
      uint8_t *b = h->ops->blob_ptr(h->ctx, (uint32_t)((v >> 32) & 0xffff), &bsize);
      return b && off <= bsize && size <= bsize - off ? b + off : NULL;
    }
    return NULL;
  }
  return NULL;
}

/* payload = NULL: the request's sizes could not be trusted (malformed request): status only */
static void
reply_aux(struct wmtr_host *h, const struct wmtr_req_ext *r, const struct wmtr_out *outs, uint32_t n_out,
          uint8_t *payload, NTSTATUS st, const uint64_t aux[2]) {
  if (!(r->h.flags & WMTR_F_SYNC) || r->h.slot >= WMTR_SLOTS) return;
  struct wmtr_slot *s = &h->slots[r->h.slot];
  /* every size here is the client's: 64-bit sums, bounded by the slot and by the payload */
  uint64_t o = r->h.params_size;
  if (!payload || o > WMTR_SLOT_BYTES || o > r->payload_size) { o = 0; n_out = 0; if (payload) st = STATUS_INVALID_PARAMETER; }
  if (o) memcpy(s->data, payload, o);
  o = WMTR_ALIGN8(o);
  for (uint32_t i = 0; i < n_out; i++) {
    if (!outs[i].size) continue; /* arena output: already in shared memory */
    if (o + outs[i].size > WMTR_SLOT_BYTES || (uint64_t)outs[i].off + outs[i].size > r->payload_size) break;
    memcpy(s->data + o, payload + outs[i].off, outs[i].size);
    o += WMTR_ALIGN8((uint64_t)outs[i].size);
  }
  s->aux[0] = aux ? aux[0] : 0;
  s->aux[1] = aux ? aux[1] : 0;
  s->status = (uint32_t)st;
  s->out_size = (uint32_t)o;
  __atomic_store_n(&s->done_seq, r->h.seq, __ATOMIC_RELEASE);
  __atomic_thread_fence(__ATOMIC_SEQ_CST);
  if (__atomic_load_n(&s->waiting, __ATOMIC_SEQ_CST)) h->ops->wake(h->ctx, r->h.slot);
}

static void
reply(struct wmtr_host *h, const struct wmtr_req_ext *r, const struct wmtr_out *outs, uint32_t n_out, uint8_t *payload,
      NTSTATUS st) {
  reply_aux(h, r, outs, n_out, payload, st, NULL);
}

/* ------------------------------------------------------------------------------------------- *
 * virtual autorelease pools. Natively each Wine thread runs its unix calls on its own OS thread and
 * DXMT brackets work in NSAutoreleasePools, relying on them to keep autoreleased results alive. Here
 * all client threads share host threads, so real pools would interleave. Instead each client thread
 * (reply slot) has a stack of virtual pools; results that DXMT's implementation returns autoreleased
 * are retained into the slot's current virtual pool and released when DXMT releases that pool. */
static int object_checks(struct wmtr_host *h);
static id object_drop(struct wmtr_host *h, uint64_t obj, int pool);
struct vpool {
  struct vpool *parent;
  struct vpool *free_next;
  uint64_t cid; /* the client's handle for it (WMTR_HANDLE_POOL), 0 if the host's address is the handle */
  uint32_t slot;
  _Atomic uint32_t used;
  id *objs;
  uint32_t n, cap;
};
#define VPOOLS 4096
struct pool_state {
  struct vpool vpools[VPOOLS];
  os_unfair_lock lock;
  struct vpool *free_head;
  struct vpool *top[WMTR_SLOTS];
#define VPOOL_LOOSE 256
  id loose[WMTR_SLOTS][VPOOL_LOOSE];
  uint32_t loose_next[WMTR_SLOTS];
};

static int
is_vpool(struct wmtr_host *h, uint64_t v) {
  struct vpool *p = h->pools->vpools;
  return v >= (uint64_t)(uintptr_t)p && v < (uint64_t)(uintptr_t)(p + VPOOLS) &&
         (v - (uint64_t)(uintptr_t)p) % sizeof(struct vpool) == 0;
}

static uint64_t
vpool_push(struct wmtr_host *h, uint32_t slot, uint64_t cid) {
  struct pool_state *s = h->pools;
  wmtr_u_lock(&s->lock);
  struct vpool *p = s->free_head;
  if (p) {
    s->free_head = p->free_next;
    p->free_next = NULL;
    p->slot = slot; p->n = 0; p->cid = cid;
    p->parent = slot < WMTR_SLOTS ? s->top[slot] : NULL;
    atomic_store_explicit(&p->used, 1, memory_order_release);
    if (slot < WMTR_SLOTS) s->top[slot] = p;
  }
  wmtr_u_unlock(&s->lock);
  return (uint64_t)(uintptr_t)p;
}

static void
end_dropped_encoder(id end_enc) {
  if (!end_enc) return;
  @try { [(id<MTLCommandEncoder>)end_enc endEncoding]; } @catch (NSException *exception) {}
  [end_enc release];
}

static void
vpool_pop(struct wmtr_host *h, struct vpool *target) {
  struct pool_state *s = h->pools;
  id inline_objs[128];
  id *drop_objs = inline_objs;
  uint32_t drop_n = 0, drop_cap = 128;
  wmtr_u_lock(&s->lock);
  if (!atomic_load_explicit(&target->used, memory_order_relaxed)) {
    wmtr_u_unlock(&s->lock);
    return;
  }
  uint32_t slot = target->slot;
  if (slot < WMTR_SLOTS) {
    struct vpool *chk = s->top[slot];
    while (chk && chk != target) chk = chk->parent;
    if (!chk) { wmtr_u_unlock(&s->lock); return; }
  }
  struct vpool *p = slot < WMTR_SLOTS ? s->top[slot] : target;
  /* release `target` and every pool pushed after it (released out of order = drained with it) */
  while (p) {
    struct vpool *parent = p->parent;
    if (p->n) {
      if (drop_n + p->n > drop_cap) {
        uint32_t nc = drop_cap;
        while (nc < drop_n + p->n) nc *= 2;
        id *np = drop_objs == inline_objs ? malloc(nc * sizeof *np) : realloc(drop_objs, nc * sizeof *np);
        if (np) {
          if (drop_objs == inline_objs) memcpy(np, inline_objs, drop_n * sizeof *np);
          drop_objs = np;
          drop_cap = nc;
        }
      }
      if (drop_n + p->n <= drop_cap) {
        memcpy(drop_objs + drop_n, p->objs, p->n * sizeof *drop_objs);
        drop_n += p->n;
      } else {
        /* emergency fallback without OOM crash */
        uint32_t fit = drop_cap - drop_n;
        if (fit) { memcpy(drop_objs + drop_n, p->objs, fit * sizeof *drop_objs); drop_n += fit; }
      }
      p->n = 0;
      if (p->cap > 1024) { free(p->objs); p->objs = NULL; p->cap = 0; }
    }
    p->parent = NULL;
    p->cid = 0;
    atomic_store_explicit(&p->used, 0, memory_order_release);
    p->free_next = s->free_head;
    s->free_head = p;
    if (p == target) { p = parent; break; }
    p = parent;
  }
  if (slot < WMTR_SLOTS) s->top[slot] = p;
  wmtr_u_unlock(&s->lock);
  for (uint32_t i = 0; i < drop_n; i++) {
    uint64_t dobj = (uint64_t)drop_objs[i];
    if (!object_checks(h)) {
      patha_forget_obj(dobj);
      fx_drop_cb(dobj);
    }
    object_drop(h, dobj, 1);
    [drop_objs[i] release];
  }
  if (drop_objs != inline_objs) free(drop_objs);
}

/* the open pool of the client handle `cid`, 0 if there is none */
static uint64_t
vpool_find(struct wmtr_host *h, uint64_t cid) {
  uint32_t slot = (uint32_t)(cid >> 32) & 0x7fff;
  uint64_t r = 0;
  if (slot >= WMTR_SLOTS) return 0;
  wmtr_u_lock(&h->pools->lock);
  for (struct vpool *p = h->pools->top[slot]; p; p = p->parent)
    if (p->cid == cid) { r = (uint64_t)(uintptr_t)p; break; }
  wmtr_u_unlock(&h->pools->lock);
  return r;
}

static void
vpool_keep(struct wmtr_host *h, uint32_t slot, uint64_t obj) {
  if (!obj || slot >= WMTR_SLOTS) return;
  struct pool_state *s = h->pools;
  id evicted = nil;
  wmtr_u_lock(&s->lock);
  struct vpool *p = s->top[slot];
  if (p) {
    if (p->n == p->cap) { p->cap = p->cap ? p->cap * 2 : 64; p->objs = realloc(p->objs, p->cap * sizeof(id)); }
    p->objs[p->n++] = [(id)obj retain];
  } else {
    /* no pool open on the client thread: natively the object would live in the thread's outer pool
     * (e.g. an NSError whose description DXMT logs right after a failed PSO); our per-request pool
     * would free it at once. Keep the last VPOOL_LOOSE such results per slot alive instead. */
    id *ring = s->loose[slot];
    uint32_t i = s->loose_next[slot]++ % VPOOL_LOOSE;
    evicted = ring[i];
    ring[i] = [(id)obj retain];
  }
  wmtr_u_unlock(&s->lock);
  if (evicted) {
    object_drop(h, (uint64_t)evicted, 1);
    [evicted release];
  }
}

/* results returned autoreleased by DXMT's winemetal_unix.c; +1 (new/alloc/copy) results and non-object
 * handles are not listed. Out-errors (ret_error) are not either: the pinned DXMT returns them retained
 * (utmapp/dxmt cc080d00), owned by the caller's WMT::Reference<WMT::Error> */
static void
keep_autoreleased(struct wmtr_host *h, uint32_t slot, uint16_t call, uint8_t *params) {
  switch (call) {
  case 71: {
    struct WMTLayerProps *p = ((struct unixcall_generic_obj_ptr_noret *)params)->arg.ptr;
    if (p) vpool_keep(h, slot, p->device);
    break;
  }
  case 91: {
    struct unixcall_enumerate *p = (void *)params;
    if (p->ret_read <= p->buffer_size)
      for (uint64_t i = 0; i < p->ret_read; i++) vpool_keep(h, slot, ((obj_handle_t *)p->buffer.ptr)[i]);
    break;
  }
  case 2: case 7: case 11: case 28: case 30: case 31: case 32: case 53: case 60: case 62: case 66: case 67:
  case 89: case 90: case 129: {
    /* `ret` is the last obj_handle_t of these generic structs; locate it by call */
    uint64_t ret = 0;
    switch (call) {
    case 2: case 31: case 32: ret = ((struct unixcall_generic_obj_uint64_obj_ret *)params)->ret; break;
    case 53: case 62: ret = ((struct unixcall_generic_obj_ret *)params)->ret; break;
    case 60: ret = ((struct unixcall_nsstring_string *)params)->ret; break;
    case 129: ret = ((struct unixcall_mtlcommandbuffer_blitcommandencoderwithsamplebuffers *)params)->ret; break;
    default: ret = ((struct unixcall_generic_obj_obj_ret *)params)->ret; break;
    }
    vpool_keep(h, slot, ret);
    break;
  }
  default: break;
  }
}

/* ------------------------------------------------------------------------------------------- *
 * queue recovery. After a GPU page fault or hang macOS ignores every later command buffer of that
 * queue ("SubmissionsIgnored"): the picture freezes for good. A new queue of the same device is not
 * affected, so once a command buffer of a client's queue fails, its next commandBuffer call (11) is
 * served by a replacement queue, with the residency sets the client added. Each client queue's state
 * goes when the client releases its last reference (object_drop), so a later queue at that address
 * starts clean. WMTR_QUEUE_RECOVERY=0 turns it off. */
struct queue_recovery {
  id<MTLCommandQueue> client, current; /* current: the queue serving client's calls, retained if a replacement */
  uint64_t max_cbs;
  CFMutableArrayRef sets; /* residency sets the client added (retained) */
  int failed;
};

static void
qr_free(const void *key, const void *value, void *ctx) {
  struct queue_recovery *q = (void *)value;
  if (q->current != q->client) [q->current release];
  CFRelease(q->sets);
  free(q);
}

static void
qr_add_set(id<MTLCommandQueue> queue, const void *set) { /* as DXMT's call 137 */
  struct unixcall_generic_obj_obj_noret p = {(obj_handle_t)queue, (obj_handle_t)set};
  ((impl_fn)wmtr_impl_funcs[137])(&p);
}

/* the client released its last reference to the queue (executor) */
static void
qr_forget(struct wmtr_host *h, uint64_t queue) {
  if (!h->queues) return;
  pthread_mutex_lock(&h->callbacks->lock);
  struct queue_recovery *q = (void *)CFDictionaryGetValue(h->queues, (void *)(uintptr_t)queue);
  if (q) CFDictionaryRemoveValue(h->queues, (void *)(uintptr_t)queue);
  pthread_mutex_unlock(&h->callbacks->lock);
  if (q) qr_free(NULL, q, NULL); /* outside the lock: releasing a set may free NoCopy buffers (push_free) */
}

/* after call 9 (executor) */
static void
qr_created(struct wmtr_host *h, uint64_t queue, uint64_t max_cbs) {
  if (!h->queues || !queue) return;
  qr_forget(h, queue); /* only if the registry missed the release of an earlier queue at this address */
  struct queue_recovery *q = calloc(1, sizeof *q);
  if (!q) return;
  q->client = q->current = (id<MTLCommandQueue>)(uintptr_t)queue;
  q->max_cbs = max_cbs;
  q->sets = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
  pthread_mutex_lock(&h->callbacks->lock);
  CFDictionarySetValue(h->queues, (void *)(uintptr_t)queue, q);
  pthread_mutex_unlock(&h->callbacks->lock);
}

/* call 137 (executor or present_q: synchronized with callbacks->lock) */
static void
qr_residency_set(struct wmtr_host *h, uint64_t queue, uint64_t set) {
  if (!h->queues || !set) return;
  pthread_mutex_lock(&h->callbacks->lock);
  struct queue_recovery *q = (void *)CFDictionaryGetValue(h->queues, (void *)(uintptr_t)queue);
  id<MTLCommandQueue> cur = nil;
  if (q) {
    CFArrayAppendValue(q->sets, (void *)(uintptr_t)set);
    if (q->current != q->client) cur = [q->current retain];
  }
  pthread_mutex_unlock(&h->callbacks->lock);
  if (cur) {
    qr_add_set(cur, (void *)(uintptr_t)set);
    [cur release];
  }
}

/* completion handler of a command buffer of `client`'s, taken from `serving` (any thread) */
static void
qr_failed(WMTRCallbackState *state, id client, id serving, NSInteger code) {
  if (code != MTLCommandBufferErrorTimeout && code != MTLCommandBufferErrorPageFault &&
      code != MTLCommandBufferErrorAccessRevoked /* 4: submissions ignored */)
    return;
  pthread_mutex_lock(&state->lock);
  struct wmtr_host *h = state->host;
  struct queue_recovery *q = h && h->queues ? (void *)CFDictionaryGetValue(h->queues, client) : NULL;
  if (q && q->current == serving) q->failed = 1; /* not again for a queue already replaced */
  pthread_mutex_unlock(&state->lock);
}

/* call 11 (executor or present_q): retained queue serving `client` now, a new one if it failed; nil: no recovery state */
static id<MTLCommandQueue>
qr_serving_retained(struct wmtr_host *h, id<MTLCommandQueue> client) {
  if (!h->queues) return nil;
  pthread_mutex_lock(&h->callbacks->lock);
  struct queue_recovery *q = (void *)CFDictionaryGetValue(h->queues, client);
  if (!q) { pthread_mutex_unlock(&h->callbacks->lock); return nil; }
  if (!q->failed) {
    id<MTLCommandQueue> cur = [q->current retain];
    pthread_mutex_unlock(&h->callbacks->lock);
    return cur;
  }
  /* at most 3 recoveries per 30 s per client: a fault in every frame piled up queues of failing work, which
   * wedged the GPU driver (the process could not exit); past that the queue stays blocked until time passes */
  uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), *oldest = &h->recoveries[0];
  for (int i = 1; i < 3; i++) if (h->recoveries[i] < *oldest) oldest = &h->recoveries[i];
  if (*oldest && now - *oldest < 30 * NSEC_PER_SEC) {
    if (!h->recovery_paused_logged) LOG(0, "queue recovery: 4 GPU errors within 30 s, pausing recovery\n");
    h->recovery_paused_logged = 1;
    id<MTLCommandQueue> cur = [q->current retain];
    pthread_mutex_unlock(&h->callbacks->lock);
    return cur;
  }
  h->recovery_paused_logged = 0;
  uint64_t max_cbs = q->max_cbs;
  CFArrayRef sets_copy = CFArrayCreateCopy(NULL, q->sets);
  id<MTLCommandQueue> old_cur = [q->current retain];
  id<MTLDevice> dev = [client.device retain];
  pthread_mutex_unlock(&h->callbacks->lock);

  id<MTLCommandQueue> fresh = [dev newCommandQueueWithMaxCommandBufferCount:max_cbs];
  [dev release];
  if (!fresh) {
    if (sets_copy) CFRelease(sets_copy);
    return old_cur;
  }
  CFIndex n_done = sets_copy ? CFArrayGetCount(sets_copy) : 0;
  for (CFIndex i = 0; i < n_done; i++) qr_add_set(fresh, CFArrayGetValueAtIndex(sets_copy, i));
  if (sets_copy) CFRelease(sets_copy);

  for (;;) {
    pthread_mutex_lock(&h->callbacks->lock);
    q = h->queues ? (void *)CFDictionaryGetValue(h->queues, client) : NULL;
    if (!q || !q->failed || q->current != old_cur) {
      id<MTLCommandQueue> ret = q ? [q->current retain] : [client retain];
      pthread_mutex_unlock(&h->callbacks->lock);
      [old_cur release];
      [fresh release];
      return ret;
    }
    CFIndex total = CFArrayGetCount(q->sets);
    if (total > n_done) {
      CFMutableArrayRef extra = CFArrayCreateMutable(NULL, total - n_done, &kCFTypeArrayCallBacks);
      for (CFIndex i = n_done; i < total; i++) CFArrayAppendValue(extra, CFArrayGetValueAtIndex(q->sets, i));
      pthread_mutex_unlock(&h->callbacks->lock);
      for (CFIndex i = 0; i < CFArrayGetCount(extra); i++) qr_add_set(fresh, CFArrayGetValueAtIndex(extra, i));
      CFRelease(extra);
      n_done = total;
      continue;
    }
    oldest = &h->recoveries[0];
    for (int i = 1; i < 3; i++) if (h->recoveries[i] < *oldest) oldest = &h->recoveries[i];
    *oldest = now;
    id<MTLCommandQueue> prev = q->current;
    q->current = fresh;
    q->failed = 0;
    [fresh retain];
    pthread_mutex_unlock(&h->callbacks->lock);
    [old_cur release];
    if (prev != client) [prev release];
    LOG(0, "queue recovery: queue %p blocked by a GPU error, continuing on a new queue\n", (void *)client);
    return fresh;
  }
}

/* unretained wrapper for unit tests */
static id<MTLCommandQueue>
qr_serving(struct wmtr_host *h, id<MTLCommandQueue> client) {
  id<MTLCommandQueue> s = qr_serving_retained(h, client);
  if (s) [s release];
  return s;
}

static inline uint32_t
handle_slot(uint64_t v) {
  uint32_t half = WMTR_HANDLE_SLOTS / 2;
  return (v & WMTR_HANDLE_CB) ? half + (uint32_t)(v % half) : (uint32_t)(v % half);
}

static inline uint32_t
dhandle_hash(uint64_t id) {
  uint64_t x = id * 0x9e3779b97f4a7c15ull;
  return (uint32_t)(x ^ (x >> 32));
}

static void
drawable_handles_rehash_locked(struct wmtr_host *h, uint32_t new_cap) {
  struct drawable_handle_ent *ns = calloc(new_cap, sizeof *ns);
  if (!ns) return;
  uint32_t nc = 0;
  for (uint32_t i = 0; i < h->drawable_handle_cap; i++) {
    uint64_t id = h->drawable_handles[i].id;
    if (!id || id == UINT64_MAX) continue;
    uint32_t pos = dhandle_hash(id) & (new_cap - 1);
    while (ns[pos].id) pos = (pos + 1) & (new_cap - 1);
    ns[pos] = h->drawable_handles[i];
    nc++;
  }
  free(h->drawable_handles);
  h->drawable_handles = ns;
  h->drawable_handle_cap = new_cap;
  h->drawable_handle_count = nc;
  h->drawable_handle_tombs = 0;
}

static void
drawable_handle_delete_locked(struct wmtr_host *h, uint64_t cid) {
  uint32_t cap = h->drawable_handle_cap;
  if (!cap || !cid) return;
  uint32_t pos = dhandle_hash(cid) & (cap - 1);
  for (uint32_t c = 0; c < cap; c++, pos = (pos + 1) & (cap - 1)) {
    uint64_t cur = h->drawable_handles[pos].id;
    if (cur == cid) {
      h->drawable_handles[pos] = (struct drawable_handle_ent){UINT64_MAX, 0};
      if (h->drawable_handle_count) h->drawable_handle_count--;
      h->drawable_handle_tombs++;
      break;
    }
    if (!cur) break;
  }
}

static void
drawable_handle_store(struct wmtr_host *h, uint64_t cid, uint64_t obj) {
  wmtr_u_lock(&h->drawable_handle_lock);
  if (!obj) {
    uint64_t evict = h->drawable_nil_ids[h->drawable_nil_next];
    if (evict && evict != cid) drawable_handle_delete_locked(h, evict);
    h->drawable_nil_ids[h->drawable_nil_next] = cid;
    h->drawable_nil_next = (h->drawable_nil_next + 1) & 63u;
  }
  if (!h->drawable_handle_cap) drawable_handles_rehash_locked(h, 512);
  else if ((h->drawable_handle_count + h->drawable_handle_tombs + 1) * 10 >= h->drawable_handle_cap * 7)
    drawable_handles_rehash_locked(h, h->drawable_handle_count * 2 >= h->drawable_handle_cap
                                          ? h->drawable_handle_cap * 2
                                          : h->drawable_handle_cap);
  uint32_t cap = h->drawable_handle_cap;
  if (cap) {
    uint32_t pos = dhandle_hash(cid) & (cap - 1);
    int32_t tomb = -1;
    int stored = 0;
    for (uint32_t c = 0; c < cap; c++, pos = (pos + 1) & (cap - 1)) {
      uint64_t cur = h->drawable_handles[pos].id;
      if (cur == cid) { h->drawable_handles[pos].obj = obj; wmtr_u_unlock(&h->drawable_handle_lock); return; }
      if (cur == UINT64_MAX) { if (tomb < 0) tomb = (int32_t)pos; }
      else if (!cur) {
        uint32_t ins = tomb >= 0 ? (uint32_t)tomb : pos;
        if (tomb >= 0) h->drawable_handle_tombs--;
        h->drawable_handles[ins] = (struct drawable_handle_ent){cid, obj};
        h->drawable_handle_count++;
        stored = 1;
        break;
      }
    }
    if (!stored && tomb >= 0) {
      h->drawable_handle_tombs--;
      h->drawable_handles[tomb] = (struct drawable_handle_ent){cid, obj};
      h->drawable_handle_count++;
    }
  }
  wmtr_u_unlock(&h->drawable_handle_lock);
}

static int
drawable_handle_find(struct wmtr_host *h, uint64_t cid, uint64_t *obj_out) {
  int found = 0;
  wmtr_u_lock(&h->drawable_handle_lock);
  uint32_t cap = h->drawable_handle_cap;
  if (cap) {
    uint32_t pos = dhandle_hash(cid) & (cap - 1);
    for (uint32_t c = 0; c < cap; c++, pos = (pos + 1) & (cap - 1)) {
      uint64_t cur = h->drawable_handles[pos].id;
      if (cur == cid) { *obj_out = h->drawable_handles[pos].obj; found = 1; break; }
      if (!cur) break;
    }
  }
  wmtr_u_unlock(&h->drawable_handle_lock);
  return found;
}

static void
drawable_handle_delete(struct wmtr_host *h, uint64_t cid) {
  if (!cid || !(cid & WMTR_HANDLE_DRAWABLE)) return;
  wmtr_u_lock(&h->drawable_handle_lock);
  uint32_t cap = h->drawable_handle_cap;
  if (cap) {
    uint32_t pos = dhandle_hash(cid) & (cap - 1);
    for (uint32_t c = 0; c < cap; c++, pos = (pos + 1) & (cap - 1)) {
      uint64_t cur = h->drawable_handles[pos].id;
      if (cur == cid) {
        h->drawable_handles[pos] = (struct drawable_handle_ent){UINT64_MAX, 0};
        if (h->drawable_handle_count) h->drawable_handle_count--;
        h->drawable_handle_tombs++;
        break;
      }
      if (!cur) break;
    }
  }
  wmtr_u_unlock(&h->drawable_handle_lock);
}

static int
resolve_client_handle(struct wmtr_host *h, uint64_t v, uint64_t *obj_out, int *known_nil) {
  *known_nil = 0;
  if ((v & WMTR_REF_MASK) != WMTR_HANDLE_TAG) { *obj_out = v; return 1; }
  if (v & WMTR_HANDLE_POOL) {
    uint64_t obj = vpool_find(h, v);
    *obj_out = obj;
    return obj != 0;
  }
  if (v & WMTR_HANDLE_DRAWABLE) {
    uint64_t obj = 0;
    if (!drawable_handle_find(h, v, &obj)) { *obj_out = 0; return 0; }
    *obj_out = obj;
    if (!obj) *known_nil = 1;
    return 1;
  }
  uint32_t slot = handle_slot(v);
  pthread_mutex_lock(&h->handle_locks[slot & 63]);
  struct wmtr_handle *e = &h->handles[slot];
  int match = atomic_load_explicit(&e->id, memory_order_acquire) == v;
  uint64_t obj = match ? atomic_load_explicit(&e->obj, memory_order_acquire) : 0;
  pthread_mutex_unlock(&h->handle_locks[slot & 63]);
  if (!match) { *obj_out = 0; return 0; }
  *obj_out = obj;
  if (!obj) *known_nil = 1;
  return 1;
}

static void
handle_store(struct wmtr_host *h, uint64_t cid, uint64_t obj) {
  if (!cid || (cid & WMTR_HANDLE_POOL)) return;
  if (cid & WMTR_HANDLE_DRAWABLE) {
    drawable_handle_store(h, cid, obj);
    return;
  }
  uint32_t slot = handle_slot(cid);
  pthread_mutex_lock(&h->handle_locks[slot & 63]);
  struct wmtr_handle *e = &h->handles[slot];
  atomic_store_explicit(&e->id, 0, memory_order_release);
  atomic_store_explicit(&e->obj, obj, memory_order_release);
  atomic_store_explicit(&e->id, cid, memory_order_release);
  pthread_mutex_unlock(&h->handle_locks[slot & 63]);
}

#include "wmtr_objects.h"

/* ------------------------------------------------------------------------------------------- *
 * overridden calls */
/* move queued overflow frees into the free ring while it has room (callbacks->lock held) */
static void
flush_free_ovf_locked(struct wmtr_host *h) {
  struct wmtr_ring *R = h->ring;
  uint32_t n = h->n_free_ovf, k = 0;
  uint64_t head = R->free_head;
  while (k < n && head - __atomic_load_n(&R->free_tail, __ATOMIC_ACQUIRE) < WMTR_FREE_RING)
    R->free_ring[head++ % WMTR_FREE_RING] = h->free_ovf[k++];
  if (!k) return;
  __atomic_store_n(&R->free_head, head, __ATOMIC_RELEASE);
  memmove(h->free_ovf, h->free_ovf + k, (size_t)(n - k) * sizeof *h->free_ovf);
  h->n_free_ovf = n - k;
  atomic_store_explicit(&h->n_free_ovf_hint, n - k, memory_order_relaxed);
}

/* called from Metal's deallocator, often inside a call the client is blocked on: never wait. The client
 * drains the ring only from its own calls (an allocation, or after a sync reply), which during quit or
 * logout may not happen at all; waiting here would also block the executor, so the client could never
 * drain either. Queue the free for the next request instead, and only drop it if the list cannot grow. */
static void
push_free(WMTRCallbackState *state, uint32_t blob, uint32_t off, uint64_t size) {
  struct wmtr_free_entry e = {blob, off, (uint32_t)size, 0};
  pthread_mutex_lock(&state->lock);
  struct wmtr_host *h = state->host;
  if (!h) { pthread_mutex_unlock(&state->lock); return; }
  if (h->n_free_ovf) flush_free_ovf_locked(h);
  struct wmtr_ring *R = h->ring;
  uint64_t head = R->free_head;
  if (!h->n_free_ovf && head - __atomic_load_n(&R->free_tail, __ATOMIC_ACQUIRE) < WMTR_FREE_RING) {
    R->free_ring[head % WMTR_FREE_RING] = e;
    __atomic_store_n(&R->free_head, head + 1, __ATOMIC_RELEASE);
  } else {
    if (h->n_free_ovf == h->cap_free_ovf) {
      uint32_t cap = h->cap_free_ovf ? 2 * h->cap_free_ovf : WMTR_FREE_RING;
      struct wmtr_free_entry *q = realloc(h->free_ovf, (size_t)cap * sizeof *q);
      if (!q) { /* the range stays allocated until the client exits */
        pthread_mutex_unlock(&state->lock);
        LOG(0, "free ring full and no memory to queue: dropping a free of %llu bytes\n", (unsigned long long)size);
        return;
      }
      h->free_ovf = q; h->cap_free_ovf = cap;
    }
    h->free_ovf[h->n_free_ovf++] = e;
    atomic_store_explicit(&h->n_free_ovf_hint, h->n_free_ovf, memory_order_relaxed);
  }
  pthread_mutex_unlock(&state->lock);
}

static NTSTATUS
host_new_buffer(struct wmtr_host *h, struct unixcall_mtldevice_newbuffer *p, uint64_t arena_ref) {
  id<MTLDevice> device = (id<MTLDevice>)p->device;
  struct WMTBufferInfo *info = p->info.ptr;
  id<MTLBuffer> buffer;
  if (!info) return STATUS_INVALID_PARAMETER;
  if (info->memory.ptr) {
    /* client memory: the buffer must lie inside the arena blob the reference names (page-aligned, whole pages),
     * or the GPU and the NoCopy buffer would reach host memory past it */
    uint32_t blob = (uint32_t)((arena_ref >> 32) & 0xffff), off = (uint32_t)arena_ref;
    uint64_t blob_size = 0;
    uint8_t *base = arena_ref ? h->ops->blob_ptr(h->ctx, blob, &blob_size) : NULL;
    if (info->length > blob_size) return STATUS_INVALID_PARAMETER;
    uint64_t len = (info->length + WMTR_PAGE - 1) & ~(uint64_t)(WMTR_PAGE - 1);
    if (!base || info->memory.ptr != base + off || (off & (WMTR_PAGE - 1)) || !len || len > blob_size - off) {
      LOG(0, "newBuffer: memory outside its arena blob (blob %u off %u len %llu)\n", blob, off, (unsigned long long)len);
      return STATUS_INVALID_PARAMETER;
    }
    WMTRCallbackState *state = h->callbacks;
    buffer = [device newBufferWithBytesNoCopy:info->memory.ptr
                                       length:len
                                      options:(MTLResourceOptions)info->options
                                  deallocator:^(void *pointer, NSUInteger length) {
                                    push_free(state, blob, off, length);
                                  }];
  } else {
    buffer = [device newBufferWithLength:info->length options:(MTLResourceOptions)info->options];
  }
  info->memory.ptr = NULL; /* the client keeps its own mapping */
  p->ret = (obj_handle_t)buffer;
  info->gpu_address = buffer ? [buffer gpuAddress] : 0;
  return buffer ? STATUS_SUCCESS : STATUS_UNSUCCESSFUL;
}

struct host_listener { MTLSharedEventListener *listener; };

static uint32_t
flush_event_ovf_locked(struct wmtr_host *h) {
  struct wmtr_ring *R = h->ring;
  uint32_t n = h->n_event_ovf, k = 0;
  uint64_t head = R->event_head;
  while (k < n && head - __atomic_load_n(&R->event_tail, __ATOMIC_ACQUIRE) < WMTR_EVENT_RING)
    R->event_ring[head++ % WMTR_EVENT_RING] = h->event_ovf[k++];
  if (!k) return 0;
  __atomic_store_n(&R->event_head, head, __ATOMIC_RELEASE);
  memmove(h->event_ovf, h->event_ovf + k, (size_t)(n - k) * sizeof *h->event_ovf);
  h->n_event_ovf = n - k;
  atomic_store_explicit(&h->n_event_ovf_hint, n - k, memory_order_relaxed);
  return k;
}

static void
push_event(WMTRCallbackState *state, uint64_t listener, uint64_t event_handle) {
  struct wmtr_event ev = {listener, event_handle};
  void (*wake_fn)(void *, uint32_t) = NULL;
  void *wake_ctx = NULL;
  pthread_mutex_lock(&state->lock);
  struct wmtr_host *h = state->host;
  if (!h) { pthread_mutex_unlock(&state->lock); return; }
  if (h->n_event_ovf) flush_event_ovf_locked(h);
  struct wmtr_ring *R = h->ring;
  uint64_t head = R->event_head;
  if (!h->n_event_ovf && head - __atomic_load_n(&R->event_tail, __ATOMIC_ACQUIRE) < WMTR_EVENT_RING) {
    R->event_ring[head % WMTR_EVENT_RING] = ev;
    __atomic_store_n(&R->event_head, head + 1, __ATOMIC_RELEASE);
  } else {
    if (h->n_event_ovf == h->cap_event_ovf) {
      uint32_t cap = h->cap_event_ovf ? 2 * h->cap_event_ovf : WMTR_EVENT_RING;
      struct wmtr_event *q = realloc(h->event_ovf, (size_t)cap * sizeof *q);
      if (q) { h->event_ovf = q; h->cap_event_ovf = cap; }
    }
    if (h->n_event_ovf < h->cap_event_ovf) {
      h->event_ovf[h->n_event_ovf++] = ev;
      atomic_store_explicit(&h->n_event_ovf_hint, h->n_event_ovf, memory_order_relaxed);
    } else {
      LOG(0, "event ring full and no memory to queue, dropping\n");
    }
  }
  wake_fn = h->ops->wake;
  wake_ctx = h->ctx;
  atomic_fetch_add_explicit(&state->active_wakes, 1, memory_order_acquire);
  pthread_mutex_unlock(&state->lock);
  if (wake_fn) wake_fn(wake_ctx, WMTR_EVENT_SLOT);
  atomic_fetch_sub_explicit(&state->active_wakes, 1, memory_order_release);
}

/* WMTUpdateDisplaySetting (updates: 1) or ReleaseMetalView: what was published may no longer hold, so the client
 * asks the host until the next present publishes again */
static void
display_invalidate(struct wmtr_host *h, int updates) {
  pthread_mutex_lock(&h->display_lock);
  h->display_dirty = 1;
  h->display_last_layer = 0;
  h->display_gen++;
  struct wmtr_display_state *d = &h->ring->display;
  uint64_t seq = __atomic_load_n(&d->seq, __ATOMIC_RELAXED);
  __atomic_store_n(&d->seq, seq + 1, __ATOMIC_RELEASE);
  __atomic_thread_fence(__ATOMIC_RELEASE);
  __atomic_store_n(&d->layer, 0, __ATOMIC_RELAXED);
  if (updates) {
    uint32_t u = __atomic_load_n(&d->updates, __ATOMIC_RELAXED) + 1;
    __atomic_store_n(&d->updates, u, __ATOMIC_RELAXED);
  }
  __atomic_store_n(&d->seq, seq + 2, __ATOMIC_RELEASE);
  pthread_mutex_unlock(&h->display_lock);
}

static void
display_invalidate_layer(struct wmtr_host *h, uint64_t layer) {
  if (!h || !h->ring || !layer) return;
  pthread_mutex_lock(&h->display_lock);
  if (h->display_last_layer == layer) {
    h->display_dirty = 1;
    h->display_last_layer = 0;
    h->display_gen++;
  }
  struct wmtr_display_state *d = &h->ring->display;
  if (__atomic_load_n(&d->layer, __ATOMIC_RELAXED) == layer) {
    uint64_t seq = __atomic_load_n(&d->seq, __ATOMIC_RELAXED);
    __atomic_store_n(&d->seq, seq + 1, __ATOMIC_RELEASE);
    __atomic_thread_fence(__ATOMIC_RELEASE);
    __atomic_store_n(&d->layer, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&d->seq, seq + 2, __ATOMIC_RELEASE);
  }
  pthread_mutex_unlock(&h->display_lock);
}

static void
ready_layer_set(struct wmtr_host *h, uint64_t layer) {
  if (!h || !h->ring || layer <= 0xffff || !malloc_size((const void *)(uintptr_t)layer)) return;
  if (object_checks(h)) {
    os_unfair_lock_lock(&h->object_lock);
    struct object_entry *oe = object_find(h, layer, 0);
    if (oe) oe->is_layer = 1;
    os_unfair_lock_unlock(&h->object_lock);
  }
  pthread_mutex_lock(&h->display_lock);
  volatile uint64_t *rl = h->ring->ready_layers;
  int empty = -1;
  uint32_t cnt = 0;
  for (uint32_t i = 0; i < WMTR_READY_LAYERS; i++) {
    uint64_t cur = __atomic_load_n(&rl[i], __ATOMIC_RELAXED);
    if (cur == layer) { pthread_mutex_unlock(&h->display_lock); return; }
    if (cur) cnt++;
    else if (empty < 0) empty = (int)i;
  }
  uint32_t idx = empty >= 0 ? (uint32_t)empty : (h->ready_layer_next++ % WMTR_READY_LAYERS);
  if (!__atomic_load_n(&rl[idx], __ATOMIC_RELAXED)) cnt++;
  __atomic_store_n(&rl[idx], layer, __ATOMIC_RELEASE);
  atomic_store_explicit(&h->ready_layer_count, cnt, memory_order_release);
  pthread_mutex_unlock(&h->display_lock);
}

static void
ready_layer_clear(struct wmtr_host *h, uint64_t layer) {
  if (!h || !h->ring) return;
  if (layer && !atomic_load_explicit(&h->ready_layer_count, memory_order_acquire)) return;
  pthread_mutex_lock(&h->display_lock);
  volatile uint64_t *rl = h->ring->ready_layers;
  uint32_t cnt = 0;
  for (uint32_t i = 0; i < WMTR_READY_LAYERS; i++) {
    uint64_t cur = __atomic_load_n(&rl[i], __ATOMIC_RELAXED);
    if (!cur) continue;
    if (!layer || cur == layer) __atomic_store_n(&rl[i], 0, __ATOMIC_RELEASE);
    else cnt++;
  }
  atomic_store_explicit(&h->ready_layer_count, cnt, memory_order_release);
  pthread_mutex_unlock(&h->display_lock);
}

static void
cb_qr_put(struct wmtr_host *h, uint64_t cb, id client, id serving) {
  if (!cb || !client || !serving) return;
  wmtr_u_lock(&h->cb_qr_lock);
  if (!h->cb_qr_cap || (h->cb_qr_count + h->cb_qr_tombs + 1) * 10 >= h->cb_qr_cap * 7) {
    uint32_t nc = !h->cb_qr_cap ? 128 : (h->cb_qr_count * 2 >= h->cb_qr_cap ? h->cb_qr_cap * 2 : h->cb_qr_cap);
    struct cb_qr_ent *ns = calloc(nc, sizeof *ns);
    if (ns) {
      uint32_t kept = 0;
      for (uint32_t i = 0; i < h->cb_qr_cap; i++) {
        uint64_t k = h->cb_qr[i].cb;
        if (!k || k == UINT64_MAX) continue;
        uint32_t pos = dhandle_hash(k) & (nc - 1);
        while (ns[pos].cb) pos = (pos + 1) & (nc - 1);
        ns[pos] = h->cb_qr[i];
        kept++;
      }
      free(h->cb_qr);
      h->cb_qr = ns;
      h->cb_qr_cap = nc;
      h->cb_qr_count = kept;
      h->cb_qr_tombs = 0;
    }
  }
  uint32_t cap = h->cb_qr_cap;
  if (cap) {
    uint32_t pos = dhandle_hash(cb) & (cap - 1);
    int32_t tomb = -1;
    int stored = 0;
    for (uint32_t c = 0; c < cap; c++, pos = (pos + 1) & (cap - 1)) {
      uint64_t cur = h->cb_qr[pos].cb;
      if (cur == cb) {
        [h->cb_qr[pos].client release]; [h->cb_qr[pos].serving release];
        h->cb_qr[pos] = (struct cb_qr_ent){cb, [client retain], [serving retain]};
        wmtr_u_unlock(&h->cb_qr_lock);
        return;
      }
      if (cur == UINT64_MAX) { if (tomb < 0) tomb = (int32_t)pos; }
      else if (!cur) {
        uint32_t ins = tomb >= 0 ? (uint32_t)tomb : pos;
        if (tomb >= 0 && h->cb_qr_tombs) h->cb_qr_tombs--;
        h->cb_qr[ins] = (struct cb_qr_ent){cb, [client retain], [serving retain]};
        h->cb_qr_count++;
        stored = 1;
        break;
      }
    }
    if (!stored && tomb >= 0) {
      if (h->cb_qr_tombs) h->cb_qr_tombs--;
      h->cb_qr[tomb] = (struct cb_qr_ent){cb, [client retain], [serving retain]};
      h->cb_qr_count++;
    }
  }
  wmtr_u_unlock(&h->cb_qr_lock);
}

static int
cb_qr_take(struct wmtr_host *h, uint64_t cb, id *client_out, id *serving_out) {
  *client_out = nil; *serving_out = nil;
  if (!cb) return 0;
  int found = 0;
  wmtr_u_lock(&h->cb_qr_lock);
  uint32_t cap = h->cb_qr_cap;
  if (cap) {
    uint32_t pos = dhandle_hash(cb) & (cap - 1);
    for (uint32_t c = 0; c < cap; c++, pos = (pos + 1) & (cap - 1)) {
      uint64_t cur = h->cb_qr[pos].cb;
      if (cur == cb) {
        *client_out = h->cb_qr[pos].client;
        *serving_out = h->cb_qr[pos].serving;
        h->cb_qr[pos] = (struct cb_qr_ent){UINT64_MAX, nil, nil};
        if (h->cb_qr_count) h->cb_qr_count--;
        h->cb_qr_tombs++;
        found = 1;
        break;
      }
      if (!cur) break;
    }
  }
  wmtr_u_unlock(&h->cb_qr_lock);
  return found;
}

static void cb_publish(WMTRCallbackState *state, uint64_t handle, uint64_t status);

static inline void
object_mark_flag(struct wmtr_host *h, uint64_t val, uint8_t flag) {
  if (!val || !object_checks(h)) return;
  wmtr_u_lock(&h->object_lock);
  struct object_entry *e = object_find(h, val, 0);
  if (e) e->flags |= flag;
  wmtr_u_unlock(&h->object_lock);
}

static NTSTATUS
host_call(struct wmtr_host *h, uint16_t call, uint8_t *params, const struct wmtr_req_ext *r, const uint32_t *relocs,
          const uint64_t *orig, uint64_t w0_cb, int cb_has_open, int cb_is_known, int cb_committed) {
  /* A stale/reused command-buffer handle or an uncommitted encoder used to reach Metal's fatal assertions.
   * Refuse late/conflicting calls, end any dangling encoders safely, and lose the context instead of aborting the VM. */
  if (object_checks(h) && (call == 12 || call == 17 || call == 30 || call == 31 || call == 32 ||
                           call == 47 || call == 48 || call == 58 || call == 59 || call == 102 || call == 129)) {
    uint64_t cb_val = *(uint64_t *)params;
    id<MTLCommandBuffer> cb = (id<MTLCommandBuffer>)(uintptr_t)cb_val;
    int bad_open = 0;
    id<MTLCommandEncoder> inline_end[16];
    id<MTLCommandEncoder> *to_end = inline_end;
    uint32_t n_end = 0, cap_end = 16;
    if (cb_has_open && cb_val) {
      wmtr_u_lock(&h->object_lock);
      struct object_entry *cbe = object_find(h, cb_val, 0);
      if (cbe && cbe->cb_open_encoders > 0) {
        bad_open = 1;
        for (uint32_t i = 0; i < h->object_capacity; i++) {
          struct object_entry *e = &h->objects[i];
          if (!e->open_encoder || e->encoder_cb != cb_val || !e->value || e->value == UINT64_MAX) continue;
          if (n_end == cap_end) {
            uint32_t nc = cap_end * 2;
            id<MTLCommandEncoder> *p = to_end == inline_end ? malloc(nc * sizeof *p) : realloc(to_end, nc * sizeof *p);
            if (!p) continue;
            if (to_end == inline_end) memcpy(p, inline_end, n_end * sizeof *p);
            to_end = p;
            cap_end = nc;
          }
          e->open_encoder = 0;
          e->encoder_cb = 0;
          if (cbe->cb_open_encoders) cbe->cb_open_encoders--;
          to_end[n_end++] = [(id<MTLCommandEncoder>)(uintptr_t)e->value retain];
        }
      }
      wmtr_u_unlock(&h->object_lock);
    }
    for (uint32_t i = 0; i < n_end; i++) {
      @try { [to_end[i] endEncoding]; } @catch (NSException *exception) {}
      [to_end[i] release];
    }
    if (to_end != inline_end) free(to_end);
    if (bad_open) {
      LOG(0, "call %u slot %u: command buffer %llx has uncommitted encoder; ended %u encoder(s), losing context\n",
          call, r->h.slot, (unsigned long long)cb_val, n_end);
      if (call == 30 || call == 31 || call == 32 || call == 129) {
        int off = call == 30 ? offsetof(struct unixcall_generic_obj_obj_ret, ret) :
                  call == 129 ? offsetof(struct unixcall_mtlcommandbuffer_blitcommandencoderwithsamplebuffers, ret) :
                  offsetof(struct unixcall_generic_obj_uint64_obj_ret, ret);
        memset(params + off, 0, 8);
      }
      __atomic_store_n(&h->faulted, 1, __ATOMIC_RELEASE);
      return STATUS_INVALID_PARAMETER;
    }
    if (cb) {
      int committed = cb_is_known ? cb_committed : (cb.status >= MTLCommandBufferStatusCommitted);
      if (committed) {
        MTLCommandBufferStatus status = cb_is_known ? MTLCommandBufferStatusCommitted : cb.status;
        LOG(0, "call %u slot %u: call %u on committed buffer %llx status %lu; losing context\n",
            call, r->h.slot, call, (unsigned long long)(uintptr_t)cb, (unsigned long)status);
        if (call == 30 || call == 31 || call == 32 || call == 129) {
          int off = call == 30 ? offsetof(struct unixcall_generic_obj_obj_ret, ret) :
                    call == 129 ? offsetof(struct unixcall_mtlcommandbuffer_blitcommandencoderwithsamplebuffers, ret) :
                    offsetof(struct unixcall_generic_obj_uint64_obj_ret, ret);
          memset(params + off, 0, 8);
        }
        __atomic_store_n(&h->faulted, 1, __ATOMIC_RELEASE);
        return STATUS_INVALID_PARAMETER;
      }
    }
  }
  if (call == 12) {
    id<MTLCommandBuffer> cb = (id<MTLCommandBuffer>)(uintptr_t)*(const uint64_t *)params;
    id qr_client = nil, qr_serving = nil;
    if (h->queues && cb) cb_qr_take(h, (uint64_t)(uintptr_t)cb, &qr_client, &qr_serving);
    uint64_t cb_handle = (w0_cb && (w0_cb & WMTR_REF_MASK) == WMTR_HANDLE_TAG && !(w0_cb & WMTR_HANDLE_POOL)) ? w0_cb : 0;
    if (cb && (cb_handle || qr_client)) {
      WMTRCallbackState *state = h->callbacks;
      [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        if (qr_client && done.error) qr_failed(state, qr_client, qr_serving, done.error.code);
        if (cb_handle) cb_publish(state, cb_handle, (uint64_t)done.status);
      }];
    }
    [qr_client release];
    [qr_serving release];
  }
  switch (call) {
  case 0: /* NSObject_retain */
    if (is_vpool(h, *(uint64_t *)params)) return STATUS_SUCCESS;
    break;
  case 1: /* NSObject_release: a virtual pool drains */
    if (is_vpool(h, *(uint64_t *)params)) { vpool_pop(h, (struct vpool *)(uintptr_t)*(uint64_t *)params); return STATUS_SUCCESS; }
    break;
  case 11: { /* MTLCommandQueue_commandBuffer: from a replacement queue once the client's queue failed */
    struct unixcall_generic_obj_obj_ret *p = (void *)params;
    id<MTLCommandQueue> client = (id<MTLCommandQueue>)(uintptr_t)p->handle;
    id<MTLCommandQueue> serving = qr_serving_retained(h, client);
    if (!serving) break;
    impl_fn command_buffer = (impl_fn)wmtr_impl_funcs[11];
    NTSTATUS st = STATUS_UNSUCCESSFUL;
    @try {
      if (serving == client) {
        st = command_buffer(p);
      } else {
        /* Keep the leased handle in params even if the implementation faults. */
        struct unixcall_generic_obj_obj_ret replacement = {(obj_handle_t)serving, p->ret};
        st = command_buffer(&replacement);
        p->ret = replacement.ret;
      }
      if (st == STATUS_SUCCESS && p->ret)
        cb_qr_put(h, p->ret, client, serving);
      keep_autoreleased(h, r->h.slot, call, params);
    } @finally {
      [serving release];
    }
    return st;
  }
  case 137: /* MTLCommandQueue_addResidencySet: kept for (and added to) replacement queues */
    qr_residency_set(h, ((struct unixcall_generic_obj_obj_noret *)params)->handle,
                     ((struct unixcall_generic_obj_obj_noret *)params)->arg);
    break;
  case 10: /* NSAutoreleasePool_alloc_init */
    ((struct unixcall_generic_obj_ret *)params)->ret =
        vpool_push(h, r->h.slot, r->h.flags & WMTR_F_CLIENT_HANDLE ? ((struct unixcall_generic_obj_ret *)params)->ret : 0);
    return ((struct unixcall_generic_obj_ret *)params)->ret ? STATUS_SUCCESS : STATUS_UNSUCCESSFUL;
  case 18: { /* newBuffer: memory field relocation carries the arena reference */
    uint64_t arena_ref = 0;
    struct unixcall_mtldevice_newbuffer *p = (void *)params;
    uint32_t mem_field = 0;
    for (int i = 0; i < r->n_reloc; i++)
      if ((orig[i] & WMTR_REF_MASK) == WMTR_REF_ARENA) { arena_ref = orig[i]; mem_field = relocs[i]; }
    (void)mem_field;
    return host_new_buffer(h, p, arena_ref);
  }
  case 47: case 48: /* nextDrawable may return nil (timeout, zero size or unavailable layer). */
    if (!((struct unixcall_generic_obj_obj_noret *)params)->arg) {
      /* DXMT does not check acquisition failure. Skip presentation, not the command buffer's
       * remaining work/commit, and do not count/capture a frame that cannot reach the screen. */
      if (!vr_mirror_suppress(h)) {
        uint32_t n = atomic_fetch_add_explicit(&h->nil_present_logs, 1, memory_order_relaxed);
        if (n < 4) {
          LOG(0, "call %u slot %u: nil drawable; skipping presentation%s\n", call, r->h.slot,
              n == 3 ? " (further nil presentations suppressed for this context)" : "");
        }
      }
      return STATUS_SUCCESS;
    }
    break;
  case 72: { /* CreateMetalViewFromHWND */
    struct unixcall_create_metal_view_from_hwnd *p = (void *)params;
    if (!h->ops->create_view) return STATUS_UNSUCCESSFUL;
    uint64_t layer = 0;
    p->ret_view = h->ops->create_view(h->ctx, p->hwnd, (void *)p->device, &layer);
    p->ret_layer = layer;
    if (p->ret_view) view_track(h, p->ret_view);
    return p->ret_view ? STATUS_SUCCESS : STATUS_UNSUCCESSFUL;
  }
  case 73: {
    uint64_t v = ((struct unixcall_generic_obj_noret *)params)->handle;
    display_invalidate(h, 0); /* its layer's address can come back for another view */
    ready_layer_clear(h, 0);
    if (view_untrack(h, v) && h->ops->release_view) h->ops->release_view(h->ctx, v);
    return STATUS_SUCCESS;
  }
  case 104: { /* setWin32EventAtValue: queue (listener, handle) for the client to NtSetEvent */
    struct unixcall_mtlsharedevent_setevent *p = (void *)params;
    struct host_listener *l = (struct host_listener *)p->shared_event_listener;
    uint64_t lid = p->shared_event_listener, ev = p->event_handle;
    if (!l) return STATUS_INVALID_PARAMETER;
    WMTRCallbackState *state = h->callbacks;
    [(id<MTLSharedEvent>)p->shared_event notifyListener:l->listener
                                                atValue:p->value
                                                  block:^(id<MTLSharedEvent> e, uint64_t v) {
                                                    push_event(state, lid, ev);
                                                  }];
    return STATUS_SUCCESS;
  }
  case 108: {
    struct host_listener *l = calloc(1, sizeof *l);
    l->listener = [[MTLSharedEventListener alloc] init];
    ((struct unixcall_generic_obj_ret *)params)->ret = (obj_handle_t)l;
    return STATUS_SUCCESS;
  }
  case 110: { /* destroy: tell the client's listener thread to return; the listener object is kept
                 (late notifications for it are harmless and are dropped by the client) */
    uint64_t lid = ((struct unixcall_generic_obj_noret *)params)->handle;
    if (lid) push_event(h->callbacks, lid, 0);
    return STATUS_SUCCESS;
  }
  case 17: { /* encodeSignalEvent: with a VR link, the time is kept for the exporter's stage split */
    struct wmtr_vr *vr = atomic_load(&h->vr);
    if (vr) wmtr_vr_note_signal(vr, ((struct unixcall_generic_obj_obj_uint64_noret *)params)->arg0,
                                ((struct unixcall_generic_obj_obj_uint64_noret *)params)->arg1);
    break;
  }
  case 120: { /* newSharedTexture: an import opens a port this host gave out; an export's port is recorded */
    struct WMTTextureInfo *info =
        staged(h, r, relocs, orig, params, offsetof(struct unixcall_mtldevice_newtexture, info), sizeof *info);
    if (!info) return STATUS_INVALID_PARAMETER; /* the client always stages it */
    mach_port_t in = info->mach_port;
    if (in && !shared_known(in)) return STATUS_INVALID_PARAMETER;
    NTSTATUS st = ((impl_fn)wmtr_impl_funcs[call])(params);
    keep_autoreleased(h, r->h.slot, call, params);
    if (!st && !in && info->mach_port) shared_port_add(h, info->mach_port);
    return st;
  }
  case 121: /* WMTBootstrapRegister */
    return shared_register(h, (struct unixcall_bootstrap *)params);
  case 122: /* WMTBootstrapLookUp */
    return shared_look_up((struct unixcall_bootstrap *)params);
  case 123: { /* MTLSharedEvent_createMachPort */
    struct unixcall_mtlsharedevent_createmachport *p = (void *)params;
    NTSTATUS st = ((impl_fn)wmtr_impl_funcs[call])(params);
    if (!st && p->ret_mach_port) shared_port_add(h, p->ret_mach_port);
    return st;
  }
  case 124: /* newSharedEventWithMachPort */
    if (!shared_known(((struct unixcall_mtldevice_newsharedeventwithmachport *)params)->mach_port)) return STATUS_INVALID_PARAMETER;
    break;
  case 146: /* WMTVRSubmit: the executor's VR exporter (not DXMT's unix side, which has no VR host) */
    return wmtr_vr_submit(atomic_load(&h->vr), &((struct unixcall_wmtvr_submit *)params)->info);
  case 115: case 116: case 117: case 118: /* DXMT's shader cache: the launcher's shader store, when open */
    if (wmtr_store_cache_call(call, params)) return STATUS_SUCCESS;
    if (call == 116) {
      impl_fn f = (impl_fn)wmtr_impl_funcs[116];
      if (!f) return STATUS_UNSUCCESSFUL;
      pthread_mutex_lock(&h->cache_lock);
      fault_unlock = &h->cache_lock;
      NTSTATUS st = STATUS_UNSUCCESSFUL;
      @try { st = f(params); } @finally { fault_unlock = NULL; pthread_mutex_unlock(&h->cache_lock); }
      return st;
    }
    if (call == 118) break;
    /* fallthrough: without the store, CacheReader/CacheWriter_alloc_init take a guest path */
  case 112: case 113: case 119: if (h->ops->map_path) {
    /* the path is the first relocated field of these calls */
    for (int i = 0; i < r->n_reloc; i++) {
      if (relocs[i] >= r->h.params_size) continue;
      char **field = (char **)(params + relocs[i]);
      if (!*field) continue;
      char *buf = malloc(1024);
      const char *m = h->ops->map_path(h->ctx, *field, buf, 1024);
      if (m) *field = (char *)m;
      NTSTATUS st = ((impl_fn)wmtr_impl_funcs[call])(params);
      keep_autoreleased(h, r->h.slot, call, params);
      free(buf);
      return st;
    }
  }
  /* fallthrough */
  default:
    break;
  }
  impl_fn f = (impl_fn)wmtr_impl_funcs[call];
  if (!f) return STATUS_UNSUCCESSFUL;
  if (__builtin_expect(__atomic_load_n(&cs_state, __ATOMIC_RELAXED) == 1, 0)) { /* render-pass profile (rows 220-239) */
    if (call == 32) pp_pass((const struct WMTRenderPassInfo *)((struct unixcall_generic_obj_uint64_obj_ret *)params)->arg);
    else if (call == 12) pp_commit((id<MTLCommandBuffer>)((struct unixcall_generic_obj_noret *)params)->handle);
    else if (call == 31) pp_event("C");
    else if (call == 30 || call == 129) pp_event("B");
    else if (call == 47 || call == 48 || call == 146) pp_event(call == 146 ? "V" : "|");
  }

  /* call 70: cache layer props, override backing scale & target dims for FX, clamp framebuffer_only for stream capture */
  if (call == 70) {
    struct unixcall_generic_obj_constptr_noret *lp = (void *)params;
    CAMetalLayer *layer = (CAMetalLayer *)(uintptr_t)lp->handle;
    const struct WMTLayerProps *props = lp->arg.ptr;
    if (layer && props && [layer isKindOfClass:[CAMetalLayer class]]) {
      struct WMTLayerProps adj = *props;
      int sc_on = atomic_load_explicit(&stream_capture_active, memory_order_relaxed);
      if (sc_on) adj.framebuffer_only = false;
      const char *mode = getenv("WMTR_PRESENT");
      int overlay = mode && !strcmp(mode, "overlay");
      const char *ad = getenv("WMTR_ASYNC_DRAWABLE");
      int async_drawable = !(ad && ad[0] == '0' && !ad[1]);
      const char *nd = getenv("WMTR_DRAWABLES");
      int want_max_drawables = nd ? ((atoi(nd) == 3) ? 3 : 2)
                                  : ((async_drawable && !props->display_sync_enabled) ? 3 : 2);
      int need_apply = 1, max_changed = 0;

      int want_sp_top = 0, want_fi_top = 0, cfg_changed = 0;
      wmtr_u_lock(&fx_lock);
      struct fx_layer_state *fl = fx_layer_get_locked(layer, 1);
      if (fl) {
        fl->last_guest_props = *props;
        fl->has_props = 1;
        uint32_t out_w = (uint32_t)props->drawable_width, out_h = (uint32_t)props->drawable_height;
        fx_compute_target_locked(layer.device, (uint32_t)props->drawable_width, (uint32_t)props->drawable_height,
                                 &out_w, &out_h, &want_sp_top, &want_fi_top);
        if (want_fi_top || want_sp_top) adj.framebuffer_only = false;
        if (overlay && fx_cfg.backing_scale > 0.0f)
          adj.contents_scale = fx_cfg.backing_scale;
        if (overlay && (want_sp_top || want_fi_top) && fx_cfg.backing_w >= 64 && fx_cfg.backing_h >= 64) {
          if (want_sp_top) {
            adj.drawable_width = fx_cfg.backing_w;
            adj.drawable_height = fx_cfg.backing_h;
          }
        }
        uint64_t cfg_gen = atomic_load_explicit(&fx_cfg_gen, memory_order_acquire);
        if (want_fi_top) want_max_drawables = 3;
        if (fl->has_applied && fl->last_cfg_gen == cfg_gen &&
            memcmp(&fl->last_applied_props, &adj, sizeof adj) == 0 &&
            fl->last_max_drawables == want_max_drawables) {
          need_apply = 0;
        } else {
          max_changed = (!fl->has_applied || fl->last_max_drawables != want_max_drawables);
          cfg_changed = (!fl->has_applied || fl->last_cfg_gen != cfg_gen);
          fl->last_applied_props = adj;
          fl->has_applied = 1;
          fl->last_cfg_gen = cfg_gen;
          fl->last_max_drawables = want_max_drawables;
        }
      }
      wmtr_u_unlock(&fx_lock);

      if (!need_apply) {
        keep_autoreleased(h, r->h.slot, call, params);
        return STATUS_SUCCESS;
      }
      struct unixcall_generic_obj_constptr_noret local_lp = *lp;
      local_lp.arg.ptr = &adj;
      NTSTATUS st = f(&local_lp);
      if (st == STATUS_SUCCESS) {
        if (max_changed || cfg_changed) {
          CGSize sz = CGSizeMake(adj.drawable_width, adj.drawable_height);
          dispatch_async(dispatch_get_main_queue(), ^{
            layer.maximumDrawableCount = want_max_drawables;
            if (sz.width >= 1.0 && sz.height >= 1.0) layer.drawableSize = sz;
            NSScreen *scr = [NSScreen mainScreen];
            if (scr && [scr respondsToSelector:@selector(maximumExtendedDynamicRangeColorComponentValue)])
              fx_set_edr_scale((float)scr.maximumExtendedDynamicRangeColorComponentValue);
            if (scr && [scr respondsToSelector:@selector(maximumFramesPerSecond)])
              fx_set_panel_fps((float)scr.maximumFramesPerSecond);
          });
        }
        ready_layer_clear(h, lp->handle);
        display_invalidate_layer(h, lp->handle);
        stream_capture_layer_changed(call, params);
      }
      keep_autoreleased(h, r->h.slot, call, params);
      return st;
    }
  }

  /* call 32: render pass redirection into 3-slot private FX target (or Path A TBDR encoder tracking) */
  if (call == 32) {
    struct unixcall_generic_obj_uint64_obj_ret *rp = (void *)params;
    const struct WMTRenderPassInfo *info = (const struct WMTRenderPassInfo *)(uintptr_t)rp->arg;
    CAMetalLayer *drv_layer = nil;
    id drv = nil;
    if (info && info->colors[0].texture &&
        patha_lookup_tex((uint64_t)info->colors[0].texture, &drv_layer, &drv) && drv_layer) {
      id<MTLTexture> dtex = (id<MTLTexture>)(uintptr_t)info->colors[0].texture;
      int redirected = 0, newly_reserved = 0;
      id<MTLTexture> slot_tex = nil;
      id<MTLCommandBuffer> dummy_cb = nil;
      uint32_t gw = 0, gh = 0, cur_idx = 0, drawable_matches_view = 0;
      struct fx_layer_state *fl = NULL;

      wmtr_u_lock(&fx_lock);
      struct cb_fx_ent existing = {0};
      if (cb_fx_peek_locked(rp->handle, drv_layer, &existing) && existing.fl &&
          existing.cur_idx < 3 && existing.fl->color_slot[existing.cur_idx]) {
        uint32_t egw = existing.fl->guest_w, egh = existing.fl->guest_h;
        int compat = 1;
        for (int ci = 1; ci < 8; ci++) {
          id<MTLTexture> ct = (id<MTLTexture>)(uintptr_t)info->colors[ci].texture;
          if (ct && (ct.width != egw || ct.height != egh)) { compat = 0; break; }
        }
        id<MTLTexture> dt = (id<MTLTexture>)(uintptr_t)info->depth.texture;
        id<MTLTexture> stex = (id<MTLTexture>)(uintptr_t)info->stencil.texture;
        if ((dt && (dt.width != egw || dt.height != egh)) ||
            (stex && (stex.width != egw || stex.height != egh)))
          compat = 0;
        if (compat) {
          fl = fx_layer_retain(existing.fl);
          gw = egw; gh = egh;
          cur_idx = existing.cur_idx;
          drawable_matches_view = existing.drawable_matches_view;
          slot_tex = [existing.fl->color_slot[cur_idx] retain];
          redirected = 1;
        }
      } else {
        fl = fx_layer_get_locked(drv_layer, 1);
        if (fl) {
          gw = (fl->has_props && fl->last_guest_props.drawable_width >= 64) ?
               (uint32_t)fl->last_guest_props.drawable_width : (uint32_t)dtex.width;
          gh = (fl->has_props && fl->last_guest_props.drawable_height >= 64) ?
               (uint32_t)fl->last_guest_props.drawable_height : (uint32_t)dtex.height;
          int compat = 1;
          for (int ci = 1; ci < 8; ci++) {
            id<MTLTexture> ct = (id<MTLTexture>)(uintptr_t)info->colors[ci].texture;
            if (ct && (ct.width != gw || ct.height != gh)) { compat = 0; break; }
          }
          id<MTLTexture> dt = (id<MTLTexture>)(uintptr_t)info->depth.texture;
          id<MTLTexture> stex = (id<MTLTexture>)(uintptr_t)info->stencil.texture;
          if ((dt && (dt.width != gw || dt.height != gh)) ||
              (stex && (stex.width != gw || stex.height != gh)))
            compat = 0;
          uint32_t dw = (uint32_t)dtex.width, dh = (uint32_t)dtex.height;
          drawable_matches_view = (fx_cfg.backing_w > 0 && fx_cfg.backing_h > 0 &&
                                   dw == fx_cfg.backing_w && dh == fx_cfg.backing_h) ? 1u : 0u;
          uint32_t out_w = gw, out_h = gh;
          int want_sp = 0, want_fi = 0;
          if (!vr_mirror_suppress(h))
            fx_compute_target_locked(drv_layer.device ? drv_layer.device : dtex.device, gw, gh, &out_w, &out_h, &want_sp, &want_fi);
          if (compat && (want_sp || want_fi)) {
            fx_rebuild_layer_locked(fl, drv_layer.device ? drv_layer.device : dtex.device, gw, gh,
                                    dtex.pixelFormat, out_w, out_h, dw, dh, dtex.usage,
                                    want_sp, want_fi, &dummy_cb);
            if (fl->spatial_active || fl->fi_active) {
              int chosen = -1;
              for (int k = 0; k < 3; k++) {
                uint32_t cand = (fl->cur_idx + 1u + (uint32_t)k) % 3u;
                if (fl->fi_active && fl->frames_since_reset > 0 && cand == fl->prev_idx) continue;
                if (atomic_load_explicit(&fl->slot_busy[cand], memory_order_acquire) == 0) {
                  chosen = (int)cand;
                  break;
                }
              }
              if (chosen >= 0 && fl->color_slot[chosen]) {
                atomic_store_explicit(&fl->slot_busy[chosen], 1, memory_order_release);
                fl->cur_idx = (uint32_t)chosen;
                cur_idx = (uint32_t)chosen;
                slot_tex = [fl->color_slot[chosen] retain];
                fl = fx_layer_retain(fl);
                redirected = 1;
                newly_reserved = 1;
              }
            }
          }
          if (!redirected) fl = NULL;
        }
      }
      wmtr_u_unlock(&fx_lock);

      if (dummy_cb) {
        [dummy_cb waitUntilCompleted];
        [dummy_cb release];
      }

      if (redirected && slot_tex) {
        struct WMTRenderPassInfo local_info = *info;
        struct unixcall_generic_obj_uint64_obj_ret local_rp = *rp;
        local_info.colors[0].texture = (obj_handle_t)slot_tex;
        local_info.render_target_width = gw;
        local_info.render_target_height = gh;
        local_rp.arg = (uint64_t)(uintptr_t)&local_info;
        NTSTATUS st = f(&local_rp);
        rp->ret = local_rp.ret;
        if (newly_reserved) {
          if (st == STATUS_SUCCESS && rp->ret) {
            wmtr_u_lock(&fx_lock);
            cb_fx_put_locked(rp->handle, drv_layer, drv, fl, cur_idx, drawable_matches_view);
            wmtr_u_unlock(&fx_lock);
            object_mark_flag(h, rp->handle, WMTR_OBJ_IN_FX);
          } else {
            atomic_store_explicit(&fl->slot_busy[cur_idx], 0, memory_order_release);
          }
        }
        [slot_tex release];
        fx_layer_release(fl);
        keep_autoreleased(h, r->h.slot, call, params);
        return st;
      }
      NTSTATUS st = f(params);
      if (st == STATUS_SUCCESS && rp->ret)
        patha_on_render_enc((id<MTLRenderCommandEncoder>)(uintptr_t)rp->ret, info);
      keep_autoreleased(h, r->h.slot, call, params);
      return st;
    }
  }

  /* call 38 / call 33: Path A zero-pass TBDR cursor fusion before endEncoding */
  if (call == 38) {
    struct unixcall_generic_obj_cmd_noret *cp = (void *)params;
    struct active_enc_ent ae;
    if (patha_peek_enc(cp->encoder, &ae)) {
      struct wmtcmd_base *end_node = NULL;
      struct wmtcmd_base *cur = (struct wmtcmd_base *)cp->cmd_head.ptr;
      for (uint32_t steps = 0; cur && steps < 65536; steps++) {
        if (cur->type == WMTRenderCommandEndEncoding && !cur->next.ptr) {
          end_node = cur;
          break;
        }
        cur = (struct wmtcmd_base *)cur->next.ptr;
      }
      if (end_node) patha_take_enc(cp->encoder, &ae);
      if (end_node && cursor_should_draw()) {
        end_node->type = WMTRenderCommandNop;
        NTSTATUS st = f(params);
        end_node->type = WMTRenderCommandEndEncoding;
        if (st == STATUS_SUCCESS) {
          id<MTLRenderCommandEncoder> enc = (id<MTLRenderCommandEncoder>)(uintptr_t)cp->encoder;
          int matches_view = 0;
          wmtr_u_lock(&fx_lock);
          matches_view = (fx_cfg.backing_w > 0 && fx_cfg.backing_h > 0 &&
                          ae.w == fx_cfg.backing_w && ae.h == fx_cfg.backing_h) ? 1 : 0;
          wmtr_u_unlock(&fx_lock);
          fx_encode_cursor(enc, enc.device, ae.pf, ae.w, ae.h, matches_view, 1);
          patha_mark_cursor_drawn(ae.tex);
          [enc endEncoding];
        }
        keep_autoreleased(h, r->h.slot, call, params);
        return st;
      }
    }
  }
  if (call == 33) {
    uint64_t enc_val = ((struct unixcall_generic_obj_noret *)params)->handle;
    struct active_enc_ent ae;
    if (patha_take_enc(enc_val, &ae) && cursor_should_draw()) {
      id<MTLRenderCommandEncoder> enc = (id<MTLRenderCommandEncoder>)(uintptr_t)enc_val;
      int matches_view = 0;
      os_unfair_lock_lock(&fx_lock);
      matches_view = (fx_cfg.backing_w > 0 && fx_cfg.backing_h > 0 &&
                      ae.w == fx_cfg.backing_w && ae.h == fx_cfg.backing_h) ? 1 : 0;
      os_unfair_lock_unlock(&fx_lock);
      fx_encode_cursor(enc, enc.device, ae.pf, ae.w, ae.h, matches_view, 1);
      patha_mark_cursor_drawn(ae.tex);
    }
  }

  /* call 47 / 48: Path B (SpatialScaler + 2x FrameInterpolator + fused quad/cursor) or Path A present */
  if (call == 47 || call == 48) {
    id<MTLCommandBuffer> cb = (id<MTLCommandBuffer>)(uintptr_t)((struct unixcall_generic_obj_obj_noret *)params)->handle;
    id drawable = (id)(uintptr_t)((struct unixcall_generic_obj_obj_noret *)params)->arg;
    double duration = call == 48 ? ((struct unixcall_generic_obj_obj_double_noret *)params)->arg1 : 0.0;
    /* The launcher's frame cap. Not with a VR link: the headset's pacing comes from the VR exporter. */
    int vr_link = atomic_load(&h->vr) != NULL;

    struct cb_fx_ent fx_ent;
    int has_fx = 0;
    if (atomic_load_explicit(&fx_active_cb_count, memory_order_acquire)) {
      os_unfair_lock_lock(&fx_lock);
      has_fx = cb_fx_take_locked((uint64_t)(uintptr_t)cb, &fx_ent);
      os_unfair_lock_unlock(&fx_lock);
    }

    if (has_fx) {
      id<CAMetalDrawable> d = (id<CAMetalDrawable>)drawable;
      id<MTLTexture> dst = [d respondsToSelector:@selector(texture)] ? [d texture] : nil;
      int matches_view = (int)fx_ent.drawable_matches_view;
      (void)patha_consume_present(drawable);
      if (cb && dst && fx_ent.fl) {
        struct fx_layer_state *fl = fx_ent.fl;
        uint32_t cur = fx_ent.cur_idx;
        int sc_on = atomic_load_explicit(&stream_capture_active, memory_order_relaxed);
        int inflight = atomic_load_explicit(&fl->inflight_real_cbs, memory_order_acquire);
        int vr_sup = vr_mirror_suppress(h);
        int fg_mode = fx_framegen_mode(); /* 0=off, 1=adaptive, 2=force */
        float panel_fps = fx_get_panel_fps();
        double panel_period = 1.0 / (double)(panel_fps > 0.0f ? panel_fps : 60.0f);

        wmtr_u_lock(&fx_lock);
        double now = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9;
        id<MTLTexture> src_tex = [fl->color_slot[cur] retain];
        id<MTLFXSpatialScaler> scaler = (!vr_sup && fl->spatial_active && fl->scaler) ? [fl->scaler retain] : nil;
        id<MTLTexture> sp_out = scaler ? [(fl->fi_active ? fl->scaled_slot[cur] : fl->spatial_out) retain] : nil;
        int fi_want = (!vr_sup && fl->fi_active && fl->fi && !sc_on && fg_mode != 0);
        id<MTLTexture> prev_tex = nil;
        id<MTLTexture> fi_tmp = nil;
        int release_slot_now = 1;
        double clamped_dt = panel_period, half_dur = panel_period * 0.5;
        int warmup = 0;
        BOOL reset_hist = NO;

        if (fi_want) {
          double dt = (fl->last_present_t > 0.0) ? (now - fl->last_present_t) : panel_period;
          clamped_dt = dt < (1.0 / 240.0) ? (1.0 / 240.0) : (dt > 0.1 ? 0.1 : dt);
          if (fl->last_present_t > 0.0 && dt <= 0.1) {
            fl->ema_frame_dt = (fl->dt_samples == 0) ? clamped_dt : (fl->ema_frame_dt * 0.75 + clamped_dt * 0.25);
            if (fl->dt_samples < UINT64_MAX) fl->dt_samples++;
          }
          if (fg_mode == 1) {
            int near_refresh = (fl->dt_samples >= 8 && fl->ema_frame_dt <= panel_period * 1.15);
            int gpu_congested = (fx_gpu_samples >= 16 && fx_ema_gpu_wait > panel_period * 0.45);
            if (near_refresh || gpu_congested) {
              fl->fi_bypass_active = 1;
              fl->fi_cooldown_until = now + 2.0;
            } else if (fl->fi_bypass_active) {
              int rate_clear = (fl->dt_samples < 8 || fl->ema_frame_dt > panel_period * 1.25);
              int gpu_clear = (fx_gpu_samples < 16 || fx_ema_gpu_wait <= panel_period * 0.30);
              if (now >= fl->fi_cooldown_until && rate_clear && gpu_clear)
                fl->fi_bypass_active = 0;
            }
          } else {
            fl->fi_bypass_active = 0;
          }
        } else {
          fl->fi_bypass_active = 0;
        }

        int fi_soft_skip = fi_want && (inflight >= 2 || fl->fi_bypass_active);
        id fi = (fi_want && !fi_soft_skip) ? [fl->fi retain] : nil;
        uint32_t fi_w = fl->fi_w, fi_h = fl->fi_h;
        uint32_t out_w = fl->out_w, out_h = fl->out_h;
        MTLPixelFormat guest_pf = fl->guest_pf;
        uint32_t spatial_on = vr_sup ? 0u : fl->spatial_active;

        if (!fi_want) {
          fl->frames_since_reset = 0;
          if (vr_sup) fl->last_present_t = now;
        } else if (fi_soft_skip) {
          double dt = (fl->last_present_t > 0.0) ? (now - fl->last_present_t) : panel_period;
          if (fl->fi_bypass_active || dt > 0.1) fl->frames_since_reset = 0;
          else if (fl->frames_since_reset > 2) fl->frames_since_reset = 2;
          fl->prev_idx = cur;
          fl->last_present_t = now;
        } else {
          double dt = (fl->last_present_t > 0.0) ? (now - fl->last_present_t) : (1.0 / 60.0);
          clamped_dt = dt < (1.0 / 240.0) ? (1.0 / 240.0) : (dt > 0.1 ? 0.1 : dt);
          if (dt > 0.1) fl->frames_since_reset = 0;
          half_dur = fl->ema_frame_dt * 0.5;
          if (half_dur < (1.0 / 240.0)) half_dur = 1.0 / 240.0;
          if (half_dur > (1.0 / 30.0)) half_dur = 1.0 / 30.0;
          /* two presents per game frame: each takes half of the launcher's capped interval */
          double cap = vr_link ? 0 : present_floor();
          if (half_dur < cap * 0.5) half_dur = cap * 0.5;

          warmup = (fl->frames_since_reset < 2);
          reset_hist = (fl->frames_since_reset == 2) ? YES : NO;
          uint32_t prev_i = fl->prev_idx;
          prev_tex = [(spatial_on ? fl->scaled_slot[prev_i] : fl->color_slot[prev_i]) retain];
          fi_tmp = [fl->interp_tmp retain];

          fl->prev_idx = cur;
          fl->frames_since_reset++;
          fl->last_present_t = now;
        }
        wmtr_u_unlock(&fx_lock);

        int direct_sp = (!fi && !vr_sup && scaler && src_tex && matches_view && !cursor_should_draw() &&
                         out_w == (uint32_t)dst.width && out_h == (uint32_t)dst.height &&
                         guest_pf == dst.pixelFormat &&
                         ((dst.usage & [scaler outputTextureUsage]) == [scaler outputTextureUsage]));
        id<MTLTexture> active_tex = [src_tex retain];
        if (direct_sp) {
          [scaler setColorTexture:src_tex];
          [scaler setOutputTexture:dst];
          [scaler encodeToCommandBuffer:cb];
        } else if (scaler && sp_out && src_tex) {
          [scaler setColorTexture:src_tex];
          [scaler setOutputTexture:sp_out];
          [scaler encodeToCommandBuffer:cb];
          [active_tex release];
          active_tex = [sp_out retain];
        }

        if (!fi) {
          if (!direct_sp)
            fx_encode_quad_and_cursor(cb, active_tex, dst, matches_view);
          if (h->frames_on) frame_record_on_completion(cb, frame_counters_take(h));
          layer_policy_on_present(cb, drawable);
          stream_capture_present(cb, drawable);
          double paced = present_paced(cb, drawable, duration, vr_link);
          trace_drawable_present(drawable, paced > 0 ? paced : duration);
          if (paced > 0) { /* presented with the cap */ }
          else if (call == 48) [cb presentDrawable:d afterMinimumDuration:duration];
          else [cb presentDrawable:d];
        } else {
          if (!prev_tex) {
            prev_tex = [active_tex retain];
          }
          id<MTLCommandBuffer> dummy_cb = nil;
          MTLTextureUsage d_usage = [fi depthTextureUsage];
          MTLTextureUsage m_usage = [fi motionTextureUsage];
          wmtr_u_lock(&fx_lock);
          struct fx_dev_cache *dc = fx_dev_for_locked(dst.device);
          if (dc && (!dc->dummy_depth || !dc->dummy_motion))
            fx_ensure_dummies_locked(dc, cb.commandQueue, d_usage, m_usage, &dummy_cb);
          id<MTLTexture> d_depth = dc ? [dc->dummy_depth retain] : nil;
          id<MTLTexture> d_motion = dc ? [dc->dummy_motion retain] : nil;
          wmtr_u_unlock(&fx_lock);
          if (dummy_cb) {
            [dummy_cb waitUntilCompleted];
            [dummy_cb release];
          }

          MTLTextureUsage fi_out_usage = [fi outputTextureUsage];
          int direct_fi = (fi_w == (uint32_t)dst.width && fi_h == (uint32_t)dst.height &&
                           ((dst.usage & fi_out_usage) == fi_out_usage));
          id<MTLTexture> fi_target = direct_fi ? dst : fi_tmp;

          if (warmup) {
            fx_encode_quad_and_cursor(cb, active_tex, dst, matches_view);
            if (h->frames_on) frame_record_on_completion(cb, frame_counters_take(h));
            layer_policy_on_present(cb, drawable);
            stream_capture_present(cb, drawable);
            double paced = present_paced(cb, drawable, duration, vr_link);
            trace_drawable_present(drawable, paced > 0 ? paced : duration);
            if (paced > 0) { /* presented with the cap */ }
            else if (call == 48) [cb presentDrawable:d afterMinimumDuration:duration];
            else [cb presentDrawable:d];
          } else {
            if (fi_target && d_depth && d_motion) {
              [fi setColorTexture:active_tex];
              [fi setPrevColorTexture:prev_tex];
              [fi setDepthTexture:d_depth];
              [fi setMotionTexture:d_motion];
              [fi setMotionVectorScaleX:0.0f];
              [fi setMotionVectorScaleY:0.0f];
              [fi setNearPlane:0.1f];
              [fi setFarPlane:1000.0f];
              [fi setFieldOfView:60.0f];
              ((void (*)(id, SEL, float))objc_msgSend)(fi, @selector(setAspectRatio:), (fi_h ? (float)fi_w / (float)fi_h : 1.0f));
              [fi setDeltaTime:(float)clamped_dt];
              [fi setShouldResetHistory:reset_hist];
              [fi setOutputTexture:fi_target];
              [fi encodeToCommandBuffer:cb];

              if (direct_fi) {
                if (cursor_should_draw())
                  fx_encode_cursor_scissored_pass(cb, dst, matches_view);
              } else {
                fx_encode_quad_and_cursor(cb, fi_target, dst, matches_view);
              }
            } else {
              fx_encode_quad_and_cursor(cb, active_tex, dst, matches_view);
            }
            if (h->frames_on) frame_record_on_completion(cb, frame_counters_take(h));
            layer_policy_on_present(cb, drawable);
            trace_drawable_present(drawable, half_dur);
            [cb presentDrawable:d afterMinimumDuration:half_dur];
            atomic_store_explicit(&fl->slot_busy[cur], 1, memory_order_release);
            struct fx_pending_real pr = {
                (uint64_t)(uintptr_t)cb,
                [fx_ent.layer retain],
                [cb.commandQueue retain],
                [active_tex retain],
                fx_layer_retain(fl),
                cur,
                matches_view,
                half_dur
            };
            wmtr_u_lock(&fx_lock);
            fx_push_pending_locked(pr);
            wmtr_u_unlock(&fx_lock);
            object_mark_flag(h, (uint64_t)(uintptr_t)cb, WMTR_OBJ_IN_FX);
            release_slot_now = 0;
          }
          [d_depth release];
          [d_motion release];
        }
        if (release_slot_now)
          atomic_store_explicit(&fl->slot_busy[cur], 0, memory_order_release);
        [active_tex release];
        [src_tex release];
        [scaler release];
        [sp_out release];
        [fi release];
        [prev_tex release];
        [fi_tmp release];
      } else if (fx_ent.fl && fx_ent.cur_idx < 3) {
        atomic_store_explicit(&fx_ent.fl->slot_busy[fx_ent.cur_idx], 0, memory_order_release);
      }
      [fx_ent.layer release];
      [fx_ent.drawable release];
      fx_layer_release(fx_ent.fl);
      keep_autoreleased(h, r->h.slot, call, params);
      return STATUS_SUCCESS;
    }

    int cursor_drawn = patha_consume_present(drawable);
    if (!cursor_drawn && cursor_should_draw() && [drawable respondsToSelector:@selector(texture)]) {
      id<MTLTexture> dtex = [(id<CAMetalDrawable>)drawable texture];
      if (dtex) {
        int matches_view = 0;
        os_unfair_lock_lock(&fx_lock);
        matches_view = (fx_cfg.backing_w > 0 && fx_cfg.backing_h > 0 &&
                        dtex.width == fx_cfg.backing_w && dtex.height == fx_cfg.backing_h) ? 1 : 0;
        os_unfair_lock_unlock(&fx_lock);
        fx_encode_cursor_scissored_pass(cb, dtex, matches_view);
      }
    }
    if (h->frames_on) frame_record_on_completion(cb, frame_counters_take(h)); /* record when the frame is done */
    layer_policy_on_present(cb, drawable);
    stream_capture_present(cb, drawable);
    double paced = present_paced(cb, drawable, duration, vr_link);
    trace_drawable_present(drawable, paced > 0 ? paced : duration);
    if (paced > 0) {
      keep_autoreleased(h, r->h.slot, call, params);
      return STATUS_SUCCESS;
    }
  }

  /* call 67: throttle desktop mirror drawable acquisition while VR is actively streaming */
  if (call == 67 && vr_mirror_suppress(h) &&
      !vr_mirror_throttle_due(&h->vr_mirror_last_drawable_ns)) {
    struct unixcall_generic_obj_obj_ret *dp = (void *)params;
    dp->ret = 0;
    keep_autoreleased(h, r->h.slot, call, params);
    return STATUS_SUCCESS;
  }

  if (call == 67) frame_cap_wait(((struct unixcall_generic_obj_obj_ret *)params)->handle, atomic_load(&h->vr) != NULL);

  if (call == 12 && fx_cfg_fi_enabled()) {
    id<MTLCommandBuffer> timing_cb =
        (id<MTLCommandBuffer>)(uintptr_t)((struct unixcall_generic_obj_noret *)params)->handle;
    if (timing_cb && [timing_cb respondsToSelector:@selector(addCompletedHandler:)]) {
      double commit_t = CACurrentMediaTime();
      [timing_cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        if (done.status == MTLCommandBufferStatusCompleted) {
          double gstart = done.GPUStartTime;
          double gend = done.GPUEndTime;
          if (gstart > 0.0 && gend >= gstart) {
            double qwait = (commit_t > 0.0 && gstart >= commit_t) ? (gstart - commit_t) : 0.0;
            fx_record_gpu_timing(qwait, gend - gstart);
          }
        }
      }];
    }
  }

  NTSTATUS st = f(params);
  if (call == 12) {
    uint64_t cb_val = ((struct unixcall_generic_obj_noret *)params)->handle;
    if (st == STATUS_SUCCESS && cb_val && object_checks(h)) {
      wmtr_u_lock(&h->object_lock);
      struct object_entry *cbe = object_find(h, cb_val, 0);
      if (cbe) cbe->flags |= WMTR_OBJ_CB_COMMITTED;
      wmtr_u_unlock(&h->object_lock);
    }
    struct fx_pending_real pr;
    int has_pr = 0;
    if (atomic_load_explicit(&fx_active_cb_count, memory_order_acquire)) {
      wmtr_u_lock(&fx_lock);
      has_pr = fx_pop_pending_locked(cb_val, &pr);
      wmtr_u_unlock(&fx_lock);
    }
    if (has_pr) {
      if (st == STATUS_SUCCESS) {
        CAMetalLayer *layer = pr.layer;
        id<MTLCommandQueue> queue = pr.queue;
        id<MTLTexture> src_tex = pr.src_tex;
        struct fx_layer_state *fl = fx_layer_retain(pr.fl);
        uint32_t busy_idx = pr.cur_idx;
        int matches_view = pr.drawable_matches_view;
        double half_dt = pr.half_dt;
        int frames_on = h->frames_on;
        struct frame_counters fr_counters = frames_on ? frame_counters_take(h) : (struct frame_counters){0};
        dispatch_async(h->fx_present_q, ^{
          id<CAMetalDrawable> realDrawable = layer ? [layer nextDrawable] : nil;
          if (realDrawable && realDrawable.texture && queue && src_tex) {
            id<MTLCommandBuffer> cbReal = [queue commandBuffer];
            if (cbReal) {
              fx_encode_quad_and_cursor(cbReal, src_tex, realDrawable.texture, matches_view);
              if (frames_on) frame_record_on_completion(cbReal, fr_counters);
              stream_capture_present(cbReal, realDrawable);
              struct fx_layer_state *cb_fl = fx_layer_retain(fl);
              atomic_fetch_add_explicit(&cb_fl->inflight_real_cbs, 1, memory_order_acq_rel);
              [cbReal addCompletedHandler:^(id<MTLCommandBuffer> done) {
                atomic_store_explicit(&cb_fl->slot_busy[busy_idx], 0, memory_order_release);
                atomic_fetch_sub_explicit(&cb_fl->inflight_real_cbs, 1, memory_order_acq_rel);
                if (done.status == MTLCommandBufferStatusError) {
                  os_unfair_lock_lock(&fx_lock);
                  cb_fl->frames_since_reset = 0;
                  os_unfair_lock_unlock(&fx_lock);
                }
                fx_layer_release(cb_fl);
              }];
              [cbReal presentDrawable:realDrawable afterMinimumDuration:half_dt];
              [cbReal commit];
            } else {
              atomic_store_explicit(&fl->slot_busy[busy_idx], 0, memory_order_release);
            }
          } else {
            atomic_store_explicit(&fl->slot_busy[busy_idx], 0, memory_order_release);
            os_unfair_lock_lock(&fx_lock);
            fl->frames_since_reset = 0;
            os_unfair_lock_unlock(&fx_lock);
          }
          fx_layer_release(fl);
        });
      } else if (pr.fl && pr.cur_idx < 3) {
        atomic_store_explicit(&pr.fl->slot_busy[pr.cur_idx], 0, memory_order_release);
      }
      [pr.layer release];
      [pr.queue release];
      [pr.src_tex release];
      fx_layer_release(pr.fl);
    }
  }
  if (call == 67) {
    struct unixcall_generic_obj_obj_ret *dp = (void *)params;
    if (st == STATUS_SUCCESS && dp->ret) {
      patha_record_drawable((id)(uintptr_t)dp->ret);
      if (object_checks(h) && [(id)(uintptr_t)dp->ret respondsToSelector:@selector(texture)]) {
        id<MTLTexture> ptex = [(id<CAMetalDrawable>)(uintptr_t)dp->ret texture];
        if (ptex) object_mark_flag(h, (uint64_t)(uintptr_t)ptex, WMTR_OBJ_IN_PATHA);
      }
      ready_layer_set(h, dp->handle);
    } else {
      ready_layer_clear(h, dp->handle);
      if (st == STATUS_SUCCESS && !vr_mirror_suppress(h) &&
          atomic_load_explicit(&h->missing_drawable_logs, memory_order_relaxed) < 4 &&
          atomic_fetch_add_explicit(&h->missing_drawable_logs, 1, memory_order_relaxed) < 4) {
        CAMetalLayer *layer = (CAMetalLayer *)dp->handle;
        if ((uintptr_t)layer > 0xffff && malloc_size((const void *)(uintptr_t)layer) &&
            [layer isKindOfClass:[CAMetalLayer class]]) {
          CGSize size = layer.drawableSize;
          LOG(0, "nextDrawable returned nil: layer=%llx size=%.0fx%.0f hidden=%d attached=%d timeout=%d"
              " (logged at most 4 times per context)\n", (unsigned long long)(uintptr_t)layer,
              size.width, size.height, layer.hidden, layer.superlayer != nil, layer.allowsNextDrawableTimeout);
        } else {
          LOG(0, "nextDrawable returned nil: layer=%llx (logged at most 4 times per context)\n",
              (unsigned long long)(uintptr_t)layer);
        }
      }
    }
  }
  if (st == STATUS_SUCCESS && (call == 70 || call == 93)) {
    uint64_t layer = ((struct unixcall_generic_obj_noret *)params)->handle;
    if (call == 70) ready_layer_clear(h, layer);
    display_invalidate_layer(h, layer);
    stream_capture_layer_changed(call, params);
  }
  if (st == STATUS_SUCCESS && call == 9)
    qr_created(h, ((struct unixcall_generic_obj_uint64_obj_ret *)params)->ret, ((struct unixcall_generic_obj_uint64_obj_ret *)params)->arg);
  keep_autoreleased(h, r->h.slot, call, params);
  return st;
}

/* ------------------------------------------------------------------------------------------- *
 * client-assigned handles (WMTR_F_CLIENT_HANDLE, wmtr_proto.h). Cost for other calls: one compare of the
 * first params word. */
#ifndef STATUS_INVALID_HANDLE
#define STATUS_INVALID_HANDLE ((NTSTATUS)0xC0000008)
#endif

/* offset of `ret` in the params of a call that may carry a client handle */
static int
handle_ret_off(uint16_t call) {
  switch (call) {
  case 10: return offsetof(struct unixcall_generic_obj_ret, ret);
  case 11: case 30: case 66: case 67: return offsetof(struct unixcall_generic_obj_obj_ret, ret);
  case 31: case 32: return offsetof(struct unixcall_generic_obj_uint64_obj_ret, ret);
  default: return -1;
  }
}

/* before the call: note the handle a creation carries (*cid), and give a call whose receiver (or drawable/render-pass
 * texture/command-list/scaler/residency-set/VR arguments) is a client handle the host object (*w0 keeps word 0 for reply).
 * Returns 0 if a required handle names no object (fail with STATUS_INVALID_HANDLE); sets *skip_nil = 1 when a
 * nil-drawable propagation skips the Metal call cleanly with STATUS_SUCCESS. */
static int
handles_in(struct wmtr_host *h, const struct wmtr_req_ext *r, uint8_t *payload, uint64_t *w0, uint64_t *cid, int *skip_nil) {
  *skip_nil = 0;
  if (r->h.flags & WMTR_F_CLIENT_HANDLE) {
    int o = handle_ret_off(r->h.call);
    if (o >= 0 && o + 8 <= (int)r->h.params_size) memcpy(cid, payload + o, 8);
    if ((*cid & WMTR_REF_MASK) != WMTR_HANDLE_TAG ||
        (o == 0 ? !(*cid & WMTR_HANDLE_POOL) : (*cid & WMTR_HANDLE_POOL) != 0)) {
      LOG(0, "call %u: bad client handle %llx\n", r->h.call, (unsigned long long)*cid);
      *cid = 0;
      return 0;
    }
    if (o == 0) return 1; /* NSAutoreleasePool_alloc_init: the first word is the new handle */
  }
  if (r->h.params_size >= 8) {
    uint64_t v;
    memcpy(&v, payload, 8);
    if ((v & WMTR_REF_MASK) == WMTR_HANDLE_TAG) {
      uint64_t obj = 0;
      int knil = 0;
      if (!resolve_client_handle(h, v, &obj, &knil) || !obj) {
        if (knil) {
          switch (r->h.call) {
          case 66: /* MetalDrawable_texture on nil drawable: store known-nil texture handle cleanly */
            if (*cid) handle_store(h, *cid, 0);
            memset(payload + offsetof(struct unixcall_generic_obj_obj_ret, ret), 0, 8);
            *skip_nil = 1;
            return 1;
          case 23: /* MTLTexture_newTextureView on nil texture: store known-nil view handle cleanly */
            if (*cid) handle_store(h, *cid, 0);
            memset(payload + offsetof(struct unixcall_mtltexture_newtextureview, ret), 0, 8);
            *skip_nil = 1;
            return 1;
          case 39: case 40: case 41: case 42: case 43: case 44: /* MTLTexture_* queries on nil texture -> 0 */
            memset(payload + offsetof(struct unixcall_generic_obj_uint64_ret, ret), 0, 8);
            *skip_nil = 1;
            return 1;
          case 0: case 1: case 33: case 36: case 37: case 38: case 45: case 86: case 145:
            /* retain/release, skipped-encoder uses, texture upload/readback on known-nil: skip cleanly */
            *skip_nil = 1;
            return 1;
          default:
            break;
          }
        }
        LOG(1, "call %u: client handle %llx names no object (its creation failed); call skipped\n", r->h.call,
            (unsigned long long)v);
        return 0;
      }
      *w0 = v;
      memcpy(payload, &obj, 8);
    }
  }
  switch (r->h.call) {
  case 36: case 37: case 38:
    if (!object_checks(h)) {
      struct object_walk walk = {h, payload, r->payload_size, OBJECT_RESOLVE_CLIENT, r->h.call};
      if (!objects_walk(&walk, payload, 0)) {
        LOG(1, "call %u: client handle %llx unknown; call skipped\n", r->h.call, (unsigned long long)walk.bad_handle);
        return 0;
      }
      if (r->h.call == 36 && walk.saw_nil &&
          !((struct unixcall_generic_obj_cmd_noret *)payload)->cmd_head.ptr) {
        *skip_nil = 1;
        return 1;
      }
    }
    break;
  case 32: case 47: case 48: case 58: case 59: case 133: case 134: case 146: {
    struct object_walk walk = {h, payload, r->payload_size, OBJECT_RESOLVE_CLIENT, r->h.call};
    if (!objects_walk(&walk, payload, 0)) {
      LOG(1, "call %u: client handle %llx unknown; call skipped\n", r->h.call, (unsigned long long)walk.bad_handle);
      return 0;
    }
    if (r->h.call == 32) {
      struct WMTRenderPassInfo *info = (void *)(uintptr_t)((struct unixcall_generic_obj_uint64_obj_ret *)payload)->arg;
      if (walk.saw_nil) {
        for (int i = 0; i < 8; i++) {
          if (!info->colors[i].texture) {
            info->colors[i].resolve_texture = 0;
            info->colors[i].load_action = WMTLoadActionDontCare;
            info->colors[i].store_action = WMTStoreActionDontCare;
          } else if (!info->colors[i].resolve_texture) {
            if (info->colors[i].store_action == WMTStoreActionMultisampleResolve)
              info->colors[i].store_action = WMTStoreActionDontCare;
            else if (info->colors[i].store_action == WMTStoreActionStoreAndMultisampleResolve)
              info->colors[i].store_action = WMTStoreActionStore;
          }
        }
      }
      if (info && (walk.saw_nil || (info->render_target_width == 0 && info->render_target_height == 0))) {
        int any_live = info->depth.texture != 0 || info->stencil.texture != 0;
        for (int i = 0; i < 8 && !any_live; i++)
          any_live = info->colors[i].texture != 0;
        if (!any_live) {
          if (*cid) handle_store(h, *cid, 0);
          memset(payload + offsetof(struct unixcall_generic_obj_uint64_obj_ret, ret), 0, 8);
          *skip_nil = 1;
          return 1;
        }
      }
    } else if ((r->h.call == 58 || r->h.call == 59) && walk.saw_nil) {
      *skip_nil = 1;
      return 1;
    } else if ((r->h.call == 133 || r->h.call == 134) && walk.saw_nil &&
               ((struct unixcall_mtlresidencyset_addallocations *)payload)->count == 0) {
      *skip_nil = 1;
      return 1;
    } else if (r->h.call == 36 && walk.saw_nil &&
               !((struct unixcall_generic_obj_cmd_noret *)payload)->cmd_head.ptr) {
      *skip_nil = 1;
      return 1;
    }
    break;
  }
  default:
    break;
  }
  return 1;
}

/* after a creation that carried client handle `cid` */
static void
handle_created(struct wmtr_host *h, const struct wmtr_req_ext *r, uint8_t *payload, uint64_t cid) {
  uint64_t obj;
  memcpy(&obj, payload + handle_ret_off(r->h.call), 8);
  handle_store(h, cid, obj);
  if (!obj && r->h.call != 67)
    LOG(0, "call %s: creation of client handle %llx failed; the calls using it fail\n", call_name[r->h.call],
        (unsigned long long)cid);
}

/* Published command buffer state (wmtr_proto.h). The completed handler of a buffer can run after the client is
 * gone: like the other Metal blocks it goes through the callback state, which then holds no host. */
static void
cb_publish(WMTRCallbackState *state, uint64_t handle, uint64_t status) {
  if (status < WMTR_CB_STATUS_COMPLETED) return;
  uint64_t idx = WMTR_CB_INDEX(handle), num = WMTR_CB_NUMBER(handle);
  pthread_mutex_lock(&state->lock);
  struct wmtr_host *h = state->host;
  if (h) {
    uint64_t cur = __atomic_load_n(&h->ring->cb_state[idx], __ATOMIC_RELAXED);
    if ((cur >> 8) <= num)
      __atomic_store_n(&h->ring->cb_state[idx], WMTR_CB_WORD(handle, status), __ATOMIC_RELEASE);
  }
  pthread_mutex_unlock(&state->lock);
}

/* the receiver of this call is a command buffer with client handle `handle`: before MTLCommandBuffer_commit (12),
 * ask Metal for its final status; after MTLCommandBuffer_waitUntilCompleted (13), publish it without relying on
 * the handler having run before the wait returned */
static void
cb_watch(struct wmtr_host *h, uint16_t call, uint64_t handle, const uint8_t *payload, int after) {
  if ((handle & WMTR_REF_MASK) != WMTR_HANDLE_TAG || (handle & WMTR_HANDLE_POOL)) return;
  id<MTLCommandBuffer> cb = (id<MTLCommandBuffer>)(uintptr_t)*(const uint64_t *)payload;
  WMTRCallbackState *state = h->callbacks;
  if (call == 12 && !after)
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { cb_publish(state, handle, (uint64_t)done.status); }];
  else if (call == 13 && after)
    cb_publish(state, handle, (uint64_t)cb.status);
}

/* Published display setting (wmtr_proto.h), after a present: guarded by display_lock (executor or present_q). */
_Static_assert(sizeof(struct WMTHDRMetadata) <= sizeof(((struct wmtr_display_state *)0)->hdr_metadata) &&
               sizeof(struct WMTHDRMetadata) % 4 == 0 &&
               offsetof(struct wmtr_display_state, hdr_metadata) % 4 == 0, "hdr metadata");
static void
display_publish(struct wmtr_host *h, id drawable) {
  if (![drawable respondsToSelector:@selector(layer)]) return;
  uint64_t layer = (uint64_t)(uintptr_t)[(id<CAMetalDrawable>)drawable layer];
  if (!layer) return;
  uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  pthread_mutex_lock(&h->display_lock);
  if (!h->display_dirty && h->display_last_layer == layer && h->display_last_publish_ns &&
      (now_ns - h->display_last_publish_ns) < 500000000ull) {
    pthread_mutex_unlock(&h->display_lock);
    return;
  }
  uint32_t gen = h->display_gen;
  pthread_mutex_unlock(&h->display_lock);
  struct WMTHDRMetadata hdr;
  memset(&hdr, 0, sizeof hdr);
  struct unixcall_query_display_setting_for_layer q;
  memset(&q, 0, sizeof q);
  q.layer = (obj_handle_t)layer;
  q.hdr_metadata.ptr = &hdr;
  if (((impl_fn)wmtr_impl_funcs[101])(&q) != STATUS_SUCCESS) return;
  uint64_t pub_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  pthread_mutex_lock(&h->display_lock);
  if (gen != h->display_gen) {
    pthread_mutex_unlock(&h->display_lock);
    return;
  }
  struct wmtr_display_state *d = &h->ring->display;
  uint64_t seq = __atomic_load_n(&d->seq, __ATOMIC_RELAXED);
  __atomic_store_n(&d->seq, seq + 1, __ATOMIC_RELEASE);
  __atomic_thread_fence(__ATOMIC_RELEASE);
  __atomic_store_n(&d->layer, q.layer, __ATOMIC_RELAXED);
  __atomic_store_n(&d->version, q.version, __ATOMIC_RELAXED);
  __atomic_store_n(&d->colorspace, (uint32_t)q.colorspace, __ATOMIC_RELAXED);
  const uint32_t *hm32 = (const uint32_t *)&hdr;
  volatile uint32_t *dst32 = (volatile uint32_t *)d->hdr_metadata;
  for (size_t i = 0; i < sizeof hdr / 4; i++) __atomic_store_n(&dst32[i], hm32[i], __ATOMIC_RELAXED);
  uint32_t edr_raw[2];
  edr_raw[0] = (union { float f; uint32_t u; }){.f = q.edr_value.maximum_edr_color_component_value}.u;
  edr_raw[1] = (union { float f; uint32_t u; }){.f = q.edr_value.maximum_potential_edr_color_component_value}.u;
  __atomic_store_n((volatile uint32_t *)&d->edr[0], edr_raw[0], __ATOMIC_RELAXED);
  __atomic_store_n((volatile uint32_t *)&d->edr[1], edr_raw[1], __ATOMIC_RELAXED);
  __atomic_store_n(&d->seq, seq + 2, __ATOMIC_RELEASE);
  h->display_last_layer = q.layer;
  h->display_last_publish_ns = pub_ns;
  h->display_dirty = 0;
  pthread_mutex_unlock(&h->display_lock);
}

/* ------------------------------------------------------------------------------------------- */
struct job { struct wmtr_host *h; uint8_t *copy; uint32_t len; uint32_t slot; uint8_t compile, dec_slot; };

/* 74 is tracked after it succeeds, 75 before it runs: once SM50Destroy has freed the shader, a concurrent
 * SM50Initialize (compile queue) can get the same address back */
static void
track_sm50(struct wmtr_host *h, uint16_t call, uint8_t *params) {
  if (call != 74 && call != 75) return;
  pthread_mutex_lock(&h->sm50_lock);
  if (call == 74) {
    struct sm50_initialize_params *p = (void *)params;
    if (!p->ret && p->shader && *p->shader) CFSetAddValue(h->sm50_live, *p->shader);
  } else {
    CFSetRemoveValue(h->sm50_live, ((struct sm50_destroy_params *)params)->shader);
  }
  pthread_mutex_unlock(&h->sm50_lock);
}

static inline uint64_t
pending_bloom_mask(uint64_t key) {
  return 1ull << (dhandle_hash(key) & 63u);
}

static void
pending_add_key_locked(struct wmtr_host *h, uint64_t key) {
  if (!key) return;
  if (!h->pending_cap || (h->pending_count + h->pending_tombs + 1) * 10 >= h->pending_cap * 7) {
    uint32_t nc = !h->pending_cap ? 256 : (h->pending_count * 2 >= h->pending_cap ? h->pending_cap * 2 : h->pending_cap);
    struct pending_ref_ent *ns = calloc(nc, sizeof *ns);
    if (ns) {
      uint32_t kept = 0;
      for (uint32_t i = 0; i < h->pending_cap; i++) {
        uint64_t k = h->pending_refs[i].key;
        if (!k || k == UINT64_MAX) continue;
        uint32_t pos = dhandle_hash(k) & (nc - 1);
        while (ns[pos].key) pos = (pos + 1) & (nc - 1);
        ns[pos] = h->pending_refs[i];
        kept++;
      }
      free(h->pending_refs);
      h->pending_refs = ns;
      h->pending_cap = nc;
      h->pending_count = kept;
      h->pending_tombs = 0;
    }
  }
  uint32_t cap = h->pending_cap;
  if (cap) {
    uint32_t hval = dhandle_hash(key);
    uint32_t pos = hval & (cap - 1);
    int32_t tomb = -1;
    int stored = 0;
    for (uint32_t c = 0; c < cap; c++, pos = (pos + 1) & (cap - 1)) {
      uint64_t cur = h->pending_refs[pos].key;
      if (cur == key) { h->pending_refs[pos].count++; return; }
      if (cur == UINT64_MAX) { if (tomb < 0) tomb = (int32_t)pos; }
      else if (!cur) {
        uint32_t ins = tomb >= 0 ? (uint32_t)tomb : pos;
        if (tomb >= 0 && h->pending_tombs) h->pending_tombs--;
        h->pending_refs[ins] = (struct pending_ref_ent){key, 1};
        h->pending_count++;
        stored = 1;
        break;
      }
    }
    if (!stored && tomb >= 0) {
      if (h->pending_tombs) h->pending_tombs--;
      h->pending_refs[tomb] = (struct pending_ref_ent){key, 1};
      h->pending_count++;
      stored = 1;
    }
    if (stored) {
      uint32_t b = hval & 63u;
      if (!h->pending_bloom_cnt[b]++)
        atomic_fetch_or_explicit(&h->pending_bloom, 1ull << b, memory_order_release);
    }
  }
}

static void
pending_del_key_locked(struct wmtr_host *h, uint64_t key) {
  if (!key) return;
  uint32_t cap = h->pending_cap;
  if (cap) {
    uint32_t hval = dhandle_hash(key);
    uint32_t pos = hval & (cap - 1);
    for (uint32_t c = 0; c < cap; c++, pos = (pos + 1) & (cap - 1)) {
      uint64_t cur = h->pending_refs[pos].key;
      if (cur == key) {
        if (!--h->pending_refs[pos].count) {
          h->pending_refs[pos] = (struct pending_ref_ent){UINT64_MAX, 0};
          if (h->pending_count) h->pending_count--;
          h->pending_tombs++;
          uint32_t b = hval & 63u;
          if (h->pending_bloom_cnt[b] && !--h->pending_bloom_cnt[b])
            atomic_fetch_and_explicit(&h->pending_bloom, ~(1ull << b), memory_order_release);
        }
        break;
      }
      if (!cur) break;
    }
  }
}

static int
pending_has_key_locked(struct wmtr_host *h, uint64_t key) {
  if (!key) return 0;
  uint32_t cap = h->pending_cap;
  if (cap && h->pending_count) {
    uint32_t pos = dhandle_hash(key) & (cap - 1);
    for (uint32_t c = 0; c < cap; c++, pos = (pos + 1) & (cap - 1)) {
      uint64_t cur = h->pending_refs[pos].key;
      if (cur == key) return h->pending_refs[pos].count > 0;
      if (!cur) break;
    }
  }
  return 0;
}

static int
pending_has_key(struct wmtr_host *h, uint64_t key) {
  if (!key) return 0;
  uint64_t bloom = atomic_load_explicit(&h->pending_bloom, memory_order_acquire);
  if (!(bloom & pending_bloom_mask(key))) return 0;
  os_unfair_lock_lock(&h->pending_lock);
  int found = pending_has_key_locked(h, key);
  os_unfair_lock_unlock(&h->pending_lock);
  return found;
}

static int
vpool_hits_pending(struct wmtr_host *h, uint64_t w0, uint64_t bloom) {
  struct pool_state *s = h->pools;
  if (!s || !w0) return 0;
  int hit = 0;
  if ((w0 & WMTR_REF_MASK) == WMTR_HANDLE_TAG && (w0 & WMTR_HANDLE_POOL)) {
    uint32_t pslot = (uint32_t)(w0 >> 32) & 0x7fff;
    if (pslot >= WMTR_SLOTS) return 0;
    if (atomic_load_explicit(&h->slot_deferred[pslot], memory_order_acquire) > 0) return 1;
    if (!bloom) return 0;
    wmtr_u_lock(&s->lock);
    struct vpool *target = NULL;
    for (struct vpool *p = s->top[pslot]; p; p = p->parent)
      if (p->cid == w0) { target = p; break; }
    if (target) {
      int locked_pending = 0;
      for (struct vpool *p = s->top[pslot]; p; p = p->parent) {
        for (uint32_t i = 0; i < p->n; i++) {
          uint64_t k = (uint64_t)(uintptr_t)p->objs[i];
          if (!k || !(bloom & pending_bloom_mask(k))) continue;
          if (!locked_pending) { os_unfair_lock_lock(&h->pending_lock); locked_pending = 1; }
          if (pending_has_key_locked(h, k)) { hit = 1; break; }
        }
        if (hit || p == target) break;
      }
      if (locked_pending) os_unfair_lock_unlock(&h->pending_lock);
    }
    wmtr_u_unlock(&s->lock);
    return hit;
  }
  if (is_vpool(h, w0)) {
    struct vpool *target = (struct vpool *)(uintptr_t)w0;
    wmtr_u_lock(&s->lock);
    if (atomic_load_explicit(&target->used, memory_order_relaxed)) {
      uint32_t pslot = target->slot;
      if (pslot < WMTR_SLOTS && atomic_load_explicit(&h->slot_deferred[pslot], memory_order_acquire) > 0) {
        hit = 1;
      } else if (bloom) {
        struct vpool *p = pslot < WMTR_SLOTS ? s->top[pslot] : target;
        struct vpool *chk = p;
        while (chk && chk != target) chk = chk->parent;
        if (chk) {
          int locked_pending = 0;
          while (p) {
            for (uint32_t i = 0; i < p->n; i++) {
              uint64_t k = (uint64_t)(uintptr_t)p->objs[i];
              if (!k || !(bloom & pending_bloom_mask(k))) continue;
              if (!locked_pending) { os_unfair_lock_lock(&h->pending_lock); locked_pending = 1; }
              if (pending_has_key_locked(h, k)) { hit = 1; break; }
            }
            if (hit || p == target) break;
            p = p->parent;
          }
          if (locked_pending) os_unfair_lock_unlock(&h->pending_lock);
        }
      }
    }
    wmtr_u_unlock(&s->lock);
    return hit;
  }
  return 0;
}

static inline int
pending_word_plausible(uint64_t w) {
  if (w < 0x100000ull) return 0;
  return (w & 7u) == 0 || (w & WMTR_REF_MASK) == WMTR_HANDLE_TAG;
}

static int
request_hits_pending(struct wmtr_host *h, const struct wmtr_req_ext *r, const uint8_t *rec, uint32_t len) {
  if (r->h.flags & WMTR_F_CONTROL) return 0;
  uint16_t call = r->h.call;
  if (call == 73) return 1;
  uint64_t bloom = atomic_load_explicit(&h->pending_bloom, memory_order_acquire);
  if (!bloom && call != 1) return 0;
  uint32_t poff = wmtr_req_payload_offset(r);
  if (poff > len || r->payload_size > len - poff) return 0;
  const uint8_t *payload = rec + poff;
  uint32_t ps = r->h.params_size;
  if (ps >= 8) {
    uint64_t w0 = 0; memcpy(&w0, payload, 8);
    if (bloom && pending_has_key(h, w0)) return 1;
    if (call == 1 && vpool_hits_pending(h, w0, bloom)) return 1;
  }
  if (!bloom) return 0;
  if (ps >= 16) {
    uint64_t w1 = 0; memcpy(&w1, payload + 8, 8);
    if (pending_has_key(h, w1)) return 1;
  }
  if (call == 67 || call == 70 || call == 71 || call == 73 || call == 93 || call == 97 || call == 100 || call == 101) {
    if (pending_has_key(h, PENDING_ALL_LAYERS)) return 1;
  }
  if ((call == 32 || call == 36 || call == 37 || call == 38 || call == 47 || call == 48 ||
       call == 58 || call == 59 || call == 129 || call == 133 || call == 134 || call == 146) &&
      call < WMTR_NCALLS && ps >= call_params_size[call]) {
    struct object_walk walk = {h, (uint8_t *)payload, r->payload_size, OBJECT_CHECK_PENDING, call};
    walk.raw_relocs = 1;
    walk.pending_bloom = bloom;
    (void)objects_walk(&walk, (uint8_t *)payload, 0);
    if (walk.pending_hit) return 1;
  }
  return 0;
}

#define PRESENT_JOB_INLINE_KEYS 32
struct present_job {
  struct wmtr_host *h;
  uint8_t *copy;
  uint32_t len, slot;
  uint8_t cls, is_async_drawable, dec_slot, dec_off_drop;
  uint8_t slab_pooled;
  struct present_job *free_next;
  uint64_t pkeys[PRESENT_JOB_INLINE_KEYS];
  uint64_t *extra_pkeys;
  uint32_t n_pkeys, cap_extra_pkeys;
  _Alignas(16) uint8_t inline_copy[];
};

static inline int
call_can_drop_off_executor(uint16_t call) {
  switch (call) {
  case 1: case 73:
  case 2: case 7: case 11: case 28: case 30: case 31: case 32: case 53: case 60: case 62:
  case 66: case 67: case 71: case 89: case 90: case 91: case 129:
    return 1;
  default:
    return 0;
  }
}

static struct present_job *
present_job_alloc(struct wmtr_host *h, uint32_t len) {
  struct present_job *j = NULL;
  uint8_t pooled = 0;
  if (h && len <= PRESENT_JOB_SLAB_BYTES) {
    wmtr_u_lock(&h->present_slab_lock);
    if (h->present_slab_free) {
      j = h->present_slab_free;
      h->present_slab_free = j->free_next;
      if (h->present_slab_cnt) h->present_slab_cnt--;
    }
    wmtr_u_unlock(&h->present_slab_lock);
    if (!j) j = malloc(sizeof(struct present_job) + PRESENT_JOB_SLAB_BYTES + WMTR_COPY_SLACK);
    pooled = 1;
  } else {
    j = malloc(sizeof(struct present_job) + len + WMTR_COPY_SLACK);
  }
  if (!j) return NULL;
  memset(j, 0, offsetof(struct present_job, inline_copy));
  j->h = h;
  j->copy = j->inline_copy;
  j->len = len;
  j->slab_pooled = pooled;
  return j;
}

static void
present_job_free(struct present_job *j) {
  if (!j) return;
  free(j->extra_pkeys);
  j->extra_pkeys = NULL;
  j->cap_extra_pkeys = 0;
  if (j->copy && j->copy != j->inline_copy) free(j->copy);
  if (j->slab_pooled && j->h) {
    struct wmtr_host *h = j->h;
    wmtr_u_lock(&h->present_slab_lock);
    if (h->present_slab_cnt < PRESENT_JOB_SLAB) {
      j->free_next = h->present_slab_free;
      h->present_slab_free = j;
      h->present_slab_cnt++;
      wmtr_u_unlock(&h->present_slab_lock);
      return;
    }
    wmtr_u_unlock(&h->present_slab_lock);
  }
  free(j);
}

static void
present_job_collect_key(struct wmtr_host *h, struct present_job *j, uint64_t key) {
  if (!key) return;
  uint32_t ninl = j->n_pkeys < PRESENT_JOB_INLINE_KEYS ? j->n_pkeys : PRESENT_JOB_INLINE_KEYS;
  for (uint32_t i = 0; i < ninl; i++)
    if (j->pkeys[i] == key) return;
  if (j->n_pkeys < PRESENT_JOB_INLINE_KEYS) {
    j->pkeys[j->n_pkeys++] = key;
  } else {
    uint32_t en = j->n_pkeys - PRESENT_JOB_INLINE_KEYS;
    for (uint32_t i = 0; i < en; i++) if (j->extra_pkeys[i] == key) return;
    if (en == j->cap_extra_pkeys) {
      uint32_t ncap = j->cap_extra_pkeys ? j->cap_extra_pkeys * 2 : 32;
      uint64_t *np = realloc(j->extra_pkeys, ncap * sizeof *np);
      if (!np) return;
      j->extra_pkeys = np;
      j->cap_extra_pkeys = ncap;
    }
    j->extra_pkeys[en] = key;
    j->n_pkeys++;
  }
  if ((key & WMTR_REF_MASK) == WMTR_HANDLE_TAG && !(key & WMTR_HANDLE_POOL)) {
    uint64_t host_obj = 0;
    int knil = 0;
    if (resolve_client_handle(h, key, &host_obj, &knil) && host_obj && host_obj != key)
      present_job_collect_key(h, j, host_obj);
  }
}

static void
present_job_commit_keys(struct wmtr_host *h, struct present_job *j) {
  if (!j || !j->n_pkeys) return;
  os_unfair_lock_lock(&h->pending_lock);
  for (uint32_t i = 0; i < j->n_pkeys; i++) {
    uint64_t k = i < PRESENT_JOB_INLINE_KEYS ? j->pkeys[i] : j->extra_pkeys[i - PRESENT_JOB_INLINE_KEYS];
    pending_add_key_locked(h, k);
  }
  os_unfair_lock_unlock(&h->pending_lock);
}

static void
present_job_clear_keys(struct wmtr_host *h, struct present_job *j) {
  if (!j || !j->n_pkeys) return;
  os_unfair_lock_lock(&h->pending_lock);
  for (uint32_t i = 0; i < j->n_pkeys; i++) {
    uint64_t k = i < PRESENT_JOB_INLINE_KEYS ? j->pkeys[i] : j->extra_pkeys[i - PRESENT_JOB_INLINE_KEYS];
    pending_del_key_locked(h, k);
  }
  os_unfair_lock_unlock(&h->pending_lock);
  j->n_pkeys = 0;
}

static void
vr_signal_fallback(struct wmtr_host *h, const struct unixcall_wmtvr_submit *p) {
  if (!p) return;
  for (int i = 0; i < 2; i++) {
    uint64_t raw = p->info.signal_event[i];
    uint64_t val = p->info.signal_value[i];
    if (!raw || !val) continue;
    uint64_t obj = 0;
    int knil = 0;
    if ((raw & WMTR_REF_MASK) == WMTR_HANDLE_TAG) {
      if (!resolve_client_handle(h, raw, &obj, &knil) || !obj) continue;
    } else {
      obj = raw;
    }
    id<MTLSharedEvent> ev = nil;
    if (object_checks(h)) {
      os_unfair_lock_lock(&h->object_lock);
      struct object_entry *e = object_find(h, obj, 0);
      if (e && e->refs && !e->plain)
        ev = [(id<MTLSharedEvent>)(uintptr_t)obj retain];
      os_unfair_lock_unlock(&h->object_lock);
    } else if (obj > 0xffff && malloc_size((const void *)(uintptr_t)obj) > 0) {
      ev = [(id<MTLSharedEvent>)(uintptr_t)obj retain];
    }
    if (!ev) continue;
    @try {
      if ([ev respondsToSelector:@selector(signaledValue)] && [ev respondsToSelector:@selector(setSignaledValue:)]) {
        wmtr_vr_signal_fallback(atomic_load(&h->vr), (void *)ev, val);
      }
    } @catch (NSException *exception) {
    } @finally {
      [ev release];
    }
  }
}

struct exec_release {
  struct present_job *pj;
  uint8_t dec_present;
  uint8_t dec_off_drop;
  uint8_t release_before_slow_call;
};

static void
exec_release_once(struct wmtr_host *h, struct exec_release *rel) {
  if (!rel) return;
  if (rel->pj) {
    struct present_job *pj = rel->pj;
    rel->pj = NULL;
    present_job_clear_keys(h, pj);
    if (pj->dec_slot && pj->slot < WMTR_SLOTS)
      atomic_fetch_sub_explicit(&h->slot_deferred[pj->slot], 1, memory_order_release);
  }
  if (rel->dec_present) {
    rel->dec_present = 0;
    atomic_fetch_sub_explicit(&h->present_inflight, 1, memory_order_release);
  }
  if (rel->dec_off_drop) {
    rel->dec_off_drop = 0;
    atomic_fetch_sub_explicit(&h->off_drop_inflight, 1, memory_order_release);
  }
}

static void
execute_opts(struct wmtr_host *h, uint8_t *rec, uint32_t len, int inline_exec, struct exec_release *rel);

static void
execute(struct wmtr_host *h, uint8_t *rec, uint32_t len) {
  execute_opts(h, rec, len, 0, NULL);
}

static void
execute_opts(struct wmtr_host *h, uint8_t *rec, uint32_t len, int inline_exec, struct exec_release *rel) {
  if (atomic_load_explicit(&h->n_free_ovf_hint, memory_order_relaxed)) {
    pthread_mutex_lock(&h->callbacks->lock);
    flush_free_ovf_locked(h);
    pthread_mutex_unlock(&h->callbacks->lock);
  }
  if (atomic_load_explicit(&h->n_event_ovf_hint, memory_order_relaxed)) {
    pthread_mutex_lock(&h->callbacks->lock);
    uint32_t flushed_ev = flush_event_ovf_locked(h);
    pthread_mutex_unlock(&h->callbacks->lock);
    if (flushed_ev && h->ops && h->ops->wake) h->ops->wake(h->ctx, WMTR_EVENT_SLOT);
  }
  const struct wmtr_req_ext *r = (const void *)rec;
  const uint32_t *relocs = (const void *)(rec + sizeof *r);
  const struct wmtr_out *outs = (const void *)(rec + sizeof *r + 4u * r->n_reloc);
  uint32_t poff = wmtr_req_payload_offset(r);
  uint8_t *payload = rec + poff;
  /* poff <= 16 + 4 * 65535 + 8 * 65535: no 32-bit overflow; the payload size is checked by subtraction */
  if (poff > len || r->payload_size > len - poff || r->h.params_size > r->payload_size) {
    LOG(0, "malformed request call=%u\n", r->h.call);
    exec_release_once(h, rel);
    reply(h, r, outs, 0, NULL, STATUS_INVALID_PARAMETER);
    return;
  }
  uint64_t orig_small[512];
  uint64_t *orig = r->n_reloc <= 512 ? orig_small : malloc(8u * r->n_reloc);
  int nr = r->n_reloc, resolved_n = 0;
  NTSTATUS st = STATUS_SUCCESS;
  uint64_t w0 = 0, cid = 0, aux[2] = {0, 0};
  for (int i = 0; i < nr; i++) {
    if (r->payload_size < 8 || relocs[i] > r->payload_size - 8) { st = STATUS_INVALID_PARAMETER; break; }
    uint64_t v;
    memcpy(&v, payload + relocs[i], 8);
    orig[i] = v;
    resolved_n = i + 1;
    void *p = v ? resolve(h, v, payload, r->payload_size) : NULL;
    if (v && !p) { st = STATUS_INVALID_PARAMETER; LOG(0, "call %u: bad reference %llx\n", r->h.call, (unsigned long long)v); break; }
    memcpy(payload + relocs[i], &p, 8);
  }
  if (st == STATUS_SUCCESS) {
    if (r->h.flags & WMTR_F_CONTROL) {
      if (r->h.call == WMTR_CTL_VR_QUERY) /* answered from cached state: never blocks the executor */
        st = wmtr_vr_query(atomic_load(&h->vr), payload, r->h.params_size);
      else
        st = STATUS_SUCCESS; /* PING and HELLO need no work */
    } else if (r->h.call < WMTR_NCALLS) {
      if (r->h.params_size < call_params_size[r->h.call]) {
        st = STATUS_INVALID_PARAMETER; /* the implementation would read and write past the params */
        LOG(0, "call %u: params %u bytes, expected %u\n", r->h.call, r->h.params_size, call_params_size[r->h.call]);
      } else if (__atomic_load_n(&h->faulted, __ATOMIC_ACQUIRE)) {
        if (r->h.call == 146) vr_signal_fallback(h, (const struct unixcall_wmtvr_submit *)payload);
        st = STATUS_ACCESS_VIOLATION; /* this client already faulted the executor: refuse further work */
      } else {
        int skip_nil = 0;
        if (!handles_in(h, r, payload, &w0, &cid, &skip_nil)) {
          if (r->h.call == 146) vr_signal_fallback(h, (const struct unixcall_wmtvr_submit *)payload);
          st = STATUS_INVALID_HANDLE; /* a client handle whose creation failed (logged) */
        } else if (skip_nil) {
          st = STATUS_SUCCESS;
        } else {
        int need_lease = !inline_exec || atomic_load_explicit(&h->off_drop_inflight, memory_order_acquire) != 0;
        int is_cmd_enc = (r->h.call == 36 || r->h.call == 37 || r->h.call == 38);
        int walk_mode = is_cmd_enc
                            ? (need_lease ? OBJECT_RESOLVE_AND_LEASE : OBJECT_RESOLVE_AND_VALIDATE)
                            : (need_lease ? OBJECT_VALIDATE_LEASE : OBJECT_VALIDATE);
        id leased_inline[OBJECT_LEASE_INLINE];
        struct object_walk walk = {h, payload, r->payload_size, walk_mode, r->h.call,
                                   leased_inline, 0, OBJECT_LEASE_INLINE, 0};
        if (object_checks(h)) {
          wmtr_u_lock(&h->object_lock);
          int valid = objects_walk(&walk, payload, 0);
          wmtr_u_unlock(&h->object_lock);
          if (!valid) {
            object_unlease_all(&walk, leased_inline);
            if (r->h.call == 146) vr_signal_fallback(h, (const struct unixcall_wmtvr_submit *)payload);
            st = STATUS_INVALID_HANDLE;
            goto call_done;
          }
          if (r->h.call == 36 && walk.saw_nil &&
              !((struct unixcall_generic_obj_cmd_noret *)payload)->cmd_head.ptr) {
            object_unlease_all(&walk, leased_inline);
            st = STATUS_SUCCESS;
            goto call_done;
          }
        }
        if (rel && rel->release_before_slow_call && !(r->h.flags & WMTR_F_CLIENT_HANDLE))
          exec_release_once(h, rel);
        uint16_t scall = r->h.call;
        int skip_jmp = (scall == 10 || (scall == 0 && is_vpool(h, *(const uint64_t *)payload)));
        sigjmp_buf jb;
        void * volatile arp = NULL;
        int jmp_rc = skip_jmp ? 0 : sigsetjmp(jb, 0);
        if (jmp_rc == 0) {
          if (!skip_jmp) fault_jmp = &jb;
          int cs = callstats_on();
          uint64_t t0 = cs ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
          if (!inline_exec) arp = objc_autoreleasePoolPush();
          @try {
            if (r->h.call == 75) track_sm50(h, 75, payload);
            st = host_call(h, r->h.call, payload, r, relocs, orig, w0, walk.cb_has_open_encoders,
                           walk.cb_is_known, walk.cb_committed);
            if (w0 && r->h.call == 13) cb_watch(h, 13, w0, payload, 1);
            if ((r->h.call == 47 || r->h.call == 48) && st == STATUS_SUCCESS)
              display_publish(h, (id)(uintptr_t)((struct unixcall_generic_obj_obj_noret *)payload)->arg);
            if (st == STATUS_SUCCESS && r->h.call == 74) track_sm50(h, 74, payload);
            int dropped_cached = 0;
            uint64_t dropped_val = 0;
            if (r->h.call == 1 && st == STATUS_SUCCESS) {
              dropped_val = *(uint64_t *)payload;
              if (!object_checks(h) && !is_vpool(h, dropped_val) &&
                  atomic_load_explicit(&h->ready_layer_count, memory_order_acquire))
                dropped_cached = 1;
            }
            struct drop_out drop_res = {0};
            if (object_checks(h) && st == STATUS_SUCCESS && call_has_object_export[r->h.call]) {
              walk.mode = OBJECT_EXPORT;
              wmtr_u_lock(&h->object_lock);
              if (r->h.call == 0 && !is_vpool(h, *(uint64_t *)payload))
                object_field(&walk, (void *)payload);
              else if (r->h.call == 1 || r->h.call == 73) {
                object_drop_locked(h, *(uint64_t *)payload, 0, &drop_res);
              } else if (r->h.call == 33) object_encoder_ended(h, *(uint64_t *)payload);
              else if (!objects_walk(&walk, payload, 1)) st = STATUS_UNSUCCESSFUL;
              wmtr_u_unlock(&h->object_lock);
            }
            if (drop_res.dropped_last || drop_res.forget_queue || drop_res.end_enc || drop_res.drop_drawable_cid)
              object_drop_finish(h, dropped_val ? dropped_val : *(uint64_t *)payload, &drop_res);
            if (object_checks(h) && st == STATUS_SUCCESS && walk.saw_end_encoding) {
              wmtr_u_lock(&h->object_lock);
              object_encoder_ended(h, *(uint64_t *)payload);
              wmtr_u_unlock(&h->object_lock);
            }
            if (!object_checks(h) && dropped_val && !is_vpool(h, dropped_val))
              patha_forget_obj(dropped_val);
            if (dropped_cached) {
              ready_layer_clear(h, dropped_val);
              display_invalidate_layer(h, dropped_val);
            }
            if (r->h.call == 67 && st == STATUS_SUCCESS && !(r->h.flags & WMTR_F_CLIENT_HANDLE)) {
              /* Piggyback drawable.texture on sync nextDrawable's reply so MetalDrawable_texture needs no round trip. */
              uint64_t drawable = ((struct unixcall_generic_obj_obj_ret *)payload)->ret;
              if (drawable && [(id)(uintptr_t)drawable respondsToSelector:@selector(texture)]) {
                uint64_t tex = (uint64_t)(uintptr_t)[(id<CAMetalDrawable>)(uintptr_t)drawable texture];
                if (tex) {
                  vpool_keep(h, r->h.slot, tex);
                  int ok = 1;
                  if (object_checks(h)) {
                    struct object_walk tw = {h, payload, r->payload_size, OBJECT_EXPORT, 66};
                    wmtr_u_lock(&h->object_lock);
                    ok = object_field(&tw, (obj_handle_t *)&tex);
                    wmtr_u_unlock(&h->object_lock);
                  }
                  if (ok) { aux[0] = drawable; aux[1] = tex; }
                }
              }
            }
          } @catch (NSException *exception) {
            LOG(0, "call %u slot %u: %s: %s; losing this context\n", r->h.call, r->h.slot,
                exception.name.UTF8String, exception.reason.UTF8String);
            __atomic_store_n(&h->faulted, 1, __ATOMIC_RELEASE);
            st = STATUS_INVALID_PARAMETER;
          }
          if (arp) { void *p_arp = arp; arp = NULL; objc_autoreleasePoolPop(p_arp); }
          if (cs) callstats_add(r->h.call, r->h.flags & WMTR_F_SYNC, clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0);
          fault_jmp = NULL;
          if (cid && st == STATUS_SUCCESS) {
            handle_created(h, r, payload, cid);
            if ((cid & WMTR_HANDLE_DRAWABLE) && object_checks(h)) {
              uint64_t created_obj = 0;
              memcpy(&created_obj, payload + handle_ret_off(r->h.call), 8);
              if (created_obj) {
                wmtr_u_lock(&h->object_lock);
                struct object_entry *ce = object_find(h, created_obj, 0);
                if (ce) {
                  if (ce->drawable_cid && ce->drawable_cid != cid)
                    drawable_handle_delete(h, ce->drawable_cid);
                  ce->drawable_cid = cid;
                }
                wmtr_u_unlock(&h->object_lock);
              }
            }
          }
          uint32_t ti = atomic_fetch_add_explicit(&h->trace_n, 1, memory_order_relaxed) & 127u;
          h->trace[ti].call = r->h.call; h->trace[ti].slot = r->h.slot; h->trace[ti].st = (uint32_t)st;
          for (int k = 0; k < 4; k++) h->trace[ti].q[k] = r->h.params_size >= 8u * (k + 1) ? ((const uint64_t *)payload)[k] : 0;
        } else {
          fault_jmp = NULL;
          if (arp) { void *p_arp = arp; arp = NULL; objc_autoreleasePoolPop(p_arp); }
          while (fault_unfair_n > 0) os_unfair_lock_unlock(fault_unfair_locks[--fault_unfair_n]);
          if (fault_unlock) { pthread_mutex_t *m = fault_unlock; fault_unlock = NULL; pthread_mutex_unlock(m); }
          __atomic_store_n(&h->faulted, 1, __ATOMIC_RELEASE);
          const uint64_t *q = (const uint64_t *)payload;
          LOG(0, "call %u faulted at %p (bad handle from the client?); params %llx %llx %llx %llx; failing this "
                 "client's calls from now on\n", r->h.call, fault_addr, (unsigned long long)(r->h.params_size >= 8 ? q[0] : 0),
              (unsigned long long)(r->h.params_size >= 16 ? q[1] : 0), (unsigned long long)(r->h.params_size >= 24 ? q[2] : 0),
              (unsigned long long)(r->h.params_size >= 32 ? q[3] : 0));
          uint32_t tn = atomic_load_explicit(&h->trace_n, memory_order_relaxed);
          for (uint32_t k = tn > 128 ? tn - 128 : 0; k < tn; k++) {
            uint32_t ti = k & 127u;
            LOG(0, "  before: call %u slot %u st %x: %llx %llx %llx %llx\n", h->trace[ti].call, h->trace[ti].slot, h->trace[ti].st,
                (unsigned long long)h->trace[ti].q[0], (unsigned long long)h->trace[ti].q[1],
                (unsigned long long)h->trace[ti].q[2], (unsigned long long)h->trace[ti].q[3]);
          }
          /* a by-pointer argument struct (e.g. a pipeline info) lives in the payload: show its head */
          if (r->h.params_size >= 16 && q[1] >= (uint64_t)(uintptr_t)payload && q[1] + 32 <= (uint64_t)(uintptr_t)payload + r->payload_size) {
            const uint64_t *in = (const uint64_t *)(uintptr_t)q[1];
            LOG(0, "  arg struct: %llx %llx %llx %llx\n", (unsigned long long)in[0], (unsigned long long)in[1],
                (unsigned long long)in[2], (unsigned long long)in[3]);
          }
          st = STATUS_ACCESS_VIOLATION;
        }
        if (walk.n_leased) object_unlease_all(&walk, leased_inline);
call_done:;
        }
      }
    } else st = STATUS_INVALID_PARAMETER;
  }
  if (st != STATUS_SUCCESS) {
    if (r->h.call == 67 && r->h.params_size >= 8) {
      uint64_t fail_layer = w0;
      if (!fail_layer) memcpy(&fail_layer, payload, 8);
      ready_layer_clear(h, fail_layer);
      if (cid) handle_store(h, cid, 0);
    } else if (cid) {
      handle_store(h, cid, 0);
    }
    if (r->h.call == 12 && r->h.params_size >= 8) {
      uint64_t fail_cb = w0;
      if (!fail_cb) {
        uint64_t v = *(uint64_t *)payload;
        if ((v & WMTR_REF_MASK) == WMTR_HANDLE_TAG && !(v & WMTR_HANDLE_POOL))
          fail_cb = v;
      }
      if (fail_cb && (fail_cb & WMTR_REF_MASK) == WMTR_HANDLE_TAG && !(fail_cb & WMTR_HANDLE_POOL))
        cb_publish(h->callbacks, fail_cb, 5 /* MTLCommandBufferStatusError */);
    }
  }
  if (r->h.call == 100 && !(r->h.flags & WMTR_F_CONTROL)) display_invalidate(h, 1); /* counted whatever its status */
  if (w0) memcpy(payload, &w0, 8); /* the caller gets its own handle back */
  /* Decrement present/slot_deferred BEFORE reply_aux() wakes the client so subsequent requests never race stale state */
  exec_release_once(h, rel);
  reply_aux(h, r, outs, r->n_out, payload, st, aux);
  if (!(r->h.flags & WMTR_F_SYNC) && !(r->h.flags & WMTR_F_CONTROL) && r->h.call != 18 && r->n_out > 0) {
    for (int oi = 0; oi < (int)r->n_out; oi++) {
      uint32_t foff = outs[oi].off, fsz = outs[oi].size;
      if (!fsz || (fsz & (WMTR_PAGE - 1))) continue;
      for (int ri = 0; ri < resolved_n; ri++) {
        if (relocs[ri] != foff || (orig[ri] & WMTR_REF_MASK) != WMTR_REF_ARENA) continue;
        uint32_t blob = (uint32_t)((orig[ri] >> 32) & 0xffff), off = (uint32_t)orig[ri];
        uint64_t bsize = 0;
        if (!(off & (WMTR_PAGE - 1)) && h->ops->blob_ptr(h->ctx, blob, &bsize) && off <= bsize && fsz <= bsize - off)
          push_free(h->callbacks, blob, off, fsz);
        break;
      }
    }
  }
  if (orig != orig_small) free(orig);
}

struct worker_job { struct wmtr_host *h; uint8_t *copy; uint32_t len; uint32_t slot; uint8_t compile, dec_off_drop, dec_present; struct present_job *pj; };

static void
job_run(void *arg) {
  struct worker_job *j = arg;
  struct exec_release rel = {j->pj, j->dec_present, j->dec_off_drop, 1};
  execute_opts(j->h, j->copy, j->len, 0, &rel);
  exec_release_once(j->h, &rel);
  if (j->compile) atomic_fetch_sub(&j->h->compile_inflight, 1);
  if (j->pj) present_job_free(j->pj);
  else free(j->copy);
  free(j);
}

static void
dispatch_compile_job(struct wmtr_host *h, struct worker_job *hj, uint16_t call, uint16_t flags) {
  (void)call;
  if (flags & WMTR_F_LOW_PRIORITY) {
    dispatch_block_t blk = dispatch_block_create_with_qos_class(DISPATCH_BLOCK_ENFORCE_QOS_CLASS, QOS_CLASS_UTILITY, 0, ^{
      job_run(hj);
    });
    dispatch_async(h->compile_low_q, blk);
    Block_release(blk);
  } else {
    dispatch_async_f(h->compile_q, hj, job_run);
  }
}

static void
present_job_run(void *arg) {
  struct present_job *j = arg;
  struct wmtr_host *h = j->h;
  const struct wmtr_req_ext *r = (const void *)j->copy;
  if ((j->cls == WMTR_CLASS_B && !j->is_async_drawable) || j->cls == WMTR_CLASS_C) {
    /* Keep present_q tracking & leases active until job_run finishes object lease acquisition. */
    struct worker_job *hj = calloc(1, sizeof *hj);
    hj->h = h;
    hj->copy = j->copy;
    hj->len = j->len;
    hj->slot = j->slot;
    hj->compile = j->cls == WMTR_CLASS_C;
    hj->dec_off_drop = j->dec_off_drop;
    hj->dec_present = 1;
    hj->pj = j;
    if (hj->compile) { atomic_fetch_add(&h->n_compile, 1); atomic_fetch_add(&h->compile_inflight, 1); }
    if (hj->compile) dispatch_compile_job(h, hj, r->h.call, r->h.flags);
    else dispatch_async_f(h->block_q, hj, job_run);
    return;
  }
  struct exec_release rel = {j, 1, j->dec_off_drop, 0};
  execute_opts(h, j->copy, j->len, 0, &rel);
  exec_release_once(h, &rel);
  present_job_free(j);
}

static uint64_t
host_ns_to_spin_ticks(uint64_t ns) {
#if defined(__aarch64__)
  uint64_t freq = 0;
  __asm__ __volatile__("mrs %0, cntfrq_el0" : "=r"(freq));
  if (!freq) freq = 24000000ull;
  return (uint64_t)(((__uint128_t)ns * freq) / 1000000000ull);
#else
  static mach_timebase_info_data_t tb;
  static pthread_once_t once = PTHREAD_ONCE_INIT;
  pthread_once(&once, ^{ mach_timebase_info(&tb); });
  return ns * tb.denom / tb.numer;
#endif
}

static inline uint64_t
host_read_spin_clock(void) {
#if defined(__aarch64__)
  uint64_t v;
  __asm__ __volatile__("mrs %0, cntvct_el0" : "=r"(v));
  return v;
#else
  return mach_absolute_time();
#endif
}

static void *
executor(void *arg) {
  struct wmtr_host *h = arg;
  struct wmtr_ring *R = h->ring;
  uint32_t scratch_cap = 1 << 20;
  uint8_t *scratch = calloc(1, scratch_cap + WMTR_COPY_SLACK);
  /* Track dirty range [0..dirty_hi) minus clean hole [clean_lo..clean_hi).
   * Bytes >= dirty_hi and in [clean_lo..clean_hi) are zero. */
  uint32_t dirty_hi = 0, clean_lo = 0, clean_hi = 0;
  uint64_t tail_pending_next = __atomic_load_n(&R->tail, __ATOMIC_RELAXED);
  uint32_t tail_batch = 0;
  void *exec_arp = NULL;
  uint32_t exec_arp_calls = 0;
  h->cur_spin_ticks = atomic_load_explicit(&h->spin_ticks, memory_order_relaxed);
  pthread_setname_np("wmtr-executor");

  #define FLUSH_TAIL() do {     if (tail_batch) {       __atomic_store_n(&R->tail, tail_pending_next, __ATOMIC_RELEASE);       tail_batch = 0;     }   } while (0)

  for (;;) {
    uint64_t tail = tail_pending_next;
    uint64_t head = __atomic_load_n(&R->head, __ATOMIC_ACQUIRE);
    if (tail == head) {
      FLUSH_TAIL();
      if (exec_arp) { objc_autoreleasePoolPop(exec_arp); exec_arp = NULL; exec_arp_calls = 0; }
      int got = 0;
      uint64_t fresh0 = atomic_load_explicit(&h->spin_ticks, memory_order_relaxed);
      if (!fresh0) h->cur_spin_ticks = 0;
      else if (fresh0 > h->cur_spin_ticks) h->cur_spin_ticks = fresh0;
      uint64_t budget = h->force_zero_spin_once ? 0 : h->cur_spin_ticks;
      h->force_zero_spin_once = 0;
      if (budget) {
        uint64_t end = host_read_spin_clock() + budget;
        uint32_t iters = 0;
        do {
          if (__atomic_load_n(&R->head, __ATOMIC_ACQUIRE) != tail) { got = 1; break; }
          __asm__ __volatile__("yield");
        } while ((++iters & 63u) != 0 || (int64_t)(host_read_spin_clock() - end) < 0);
      }
      if (got) {
        /* Active burst: grow spin budget toward precomputed burst cap (default 100 us) */
        uint64_t target = atomic_load_explicit(&h->spin_burst_cap_ticks, memory_order_relaxed);
        if (target) {
          uint64_t cur = h->cur_spin_ticks ? h->cur_spin_ticks : atomic_load_explicit(&h->spin_min_step_ticks, memory_order_relaxed);
          cur += cur >> 1;
          h->cur_spin_ticks = cur > target ? target : cur;
        }
        continue;
      }
      /* Exponential decay down to precomputed 15 us idle floor when base_ns > 0 */
      uint64_t floor_ticks = atomic_load_explicit(&h->spin_floor_ticks, memory_order_relaxed);
      if (!floor_ticks) {
        h->cur_spin_ticks = 0;
      } else {
        uint64_t decayed = h->cur_spin_ticks >> 1;
        h->cur_spin_ticks = decayed > floor_ticks ? decayed : floor_ticks;
      }
      pthread_mutex_lock(&h->lock);
      __atomic_store_n(&R->host_idle, 1, __ATOMIC_SEQ_CST);
      __atomic_thread_fence(__ATOMIC_SEQ_CST);
      while (!h->quit && !h->kicked && __atomic_load_n(&R->head, __ATOMIC_ACQUIRE) == tail) {
        atomic_fetch_add(&h->n_sleep, 1);
        if (__atomic_load_n(&cs_state, __ATOMIC_RELAXED) == 1) atomic_fetch_add_explicit(&cs_sleeps, 1, memory_order_relaxed);
        pthread_cond_wait(&h->cond, &h->lock);
      }
      h->kicked = 0;
      __atomic_store_n(&R->host_idle, 0, __ATOMIC_SEQ_CST);
      int quit = h->quit;
      pthread_mutex_unlock(&h->lock);
      if (quit) break;
      /* Pick up fresh set_spin target after wakeup if configured higher than decayed */
      uint64_t fresh = atomic_load_explicit(&h->spin_ticks, memory_order_relaxed);
      if (!fresh) h->cur_spin_ticks = 0;
      else if (fresh > h->cur_spin_ticks) h->cur_spin_ticks = fresh;
      continue;
    }
    uint32_t pos = (uint32_t)(tail % WMTR_RING_BYTES);
    uint32_t to_end = WMTR_RING_BYTES - pos;
    if (to_end < sizeof(struct wmtr_req_ext)) {
      tail_pending_next = tail + to_end;
      tail_batch++;
      FLUSH_TAIL();
      continue;
    }
    struct wmtr_req hdr;
    memcpy(&hdr, h->data + pos, sizeof hdr);
    if (hdr.flags & WMTR_F_WRAP) {
      tail_pending_next = tail + to_end;
      tail_batch++;
      FLUSH_TAIL();
      continue;
    }
    if (hdr.size < sizeof(struct wmtr_req_ext) || hdr.size > to_end || (hdr.size & 7)) {
      FLUSH_TAIL();
      LOG(0, "ring corrupt at %llu (size %u); stopping\n", (unsigned long long)tail, hdr.size);
      break;
    }
    if (hdr.size > scratch_cap) {
      uint32_t old_cap = scratch_cap;
      scratch_cap = hdr.size;
      scratch = realloc(scratch, scratch_cap + WMTR_COPY_SLACK);
      memset(scratch + old_cap + WMTR_COPY_SLACK, 0, scratch_cap - old_cap);
    }
    memcpy(scratch, h->data + pos, hdr.size);
    /* [0, S) was just overwritten; clip clean hole to [S, inf), then zero uncovered [S, min(dirty_hi, S + SLACK)) */
    uint32_t S = hdr.size;
    uint32_t need_hi = S + WMTR_COPY_SLACK;
    if (clean_hi <= S) { clean_lo = clean_hi = 0; }
    else if (clean_lo < S) { clean_lo = S; }
    if (dirty_hi > S) {
      uint32_t zend = dirty_hi < need_hi ? dirty_hi : need_hi;
      if (!clean_hi || clean_lo >= zend) {
        memset(scratch + S, 0, zend - S);
        clean_lo = S; clean_hi = zend;
      } else {
        if (S < clean_lo) memset(scratch + S, 0, clean_lo - S);
        if (clean_hi < zend) memset(scratch + clean_hi, 0, zend - clean_hi);
        clean_lo = S;
        if (zend > clean_hi) clean_hi = zend;
      }
      if (clean_hi >= dirty_hi) {
        dirty_hi = clean_lo;
        clean_lo = clean_hi = 0;
      }
    } else {
      dirty_hi = S;
      clean_lo = clean_hi = 0;
    }
    tail_pending_next = tail + hdr.size;
    tail_batch++;
    if ((hdr.flags & WMTR_F_SYNC) || tail_batch >= 16) FLUSH_TAIL();
    atomic_fetch_add(&h->n_req, 1);
    atomic_fetch_add(&h->n_bytes, hdr.size);
    if (hdr.flags & WMTR_F_SYNC) atomic_fetch_add(&h->n_sync, 1);
    uint8_t cls = hdr.call < WMTR_NCALLS && !(hdr.flags & WMTR_F_CONTROL) ? call_class[hdr.call] : WMTR_CLASS_S;
    if ((hdr.flags & WMTR_F_CONTROL) && hdr.call == WMTR_CTL_VR_QUERY) {
      const struct wmtr_req_ext *re_vr = (const void *)scratch;
      uint32_t vr_poff = wmtr_req_payload_offset(re_vr);
      if (vr_poff + 4 <= hdr.size && re_vr->h.params_size >= 4) {
        uint32_t svr_op = 0;
        memcpy(&svr_op, scratch + vr_poff, 4);
        if (svr_op == SVR_WAIT_FRAME) cls = WMTR_CLASS_B;
      }
    }
    int is_async_drawable = !(hdr.flags & WMTR_F_CONTROL) && hdr.call == 67 &&
                            (hdr.flags & WMTR_F_CLIENT_HANDLE) && !(hdr.flags & WMTR_F_SYNC);
    int defer_present = is_async_drawable ||
                        (hdr.slot < WMTR_SLOTS && atomic_load_explicit(&h->slot_deferred[hdr.slot], memory_order_acquire) > 0);
    if (!defer_present && atomic_load_explicit(&h->present_inflight, memory_order_acquire) > 0)
      defer_present = request_hits_pending(h, (const struct wmtr_req_ext *)scratch, scratch, hdr.size);
    if (defer_present) {
      FLUSH_TAIL();
      struct present_job *j = present_job_alloc(h, hdr.size);
      j->h = h; j->slot = hdr.slot;
      j->cls = cls; j->is_async_drawable = (uint8_t)is_async_drawable;
      j->dec_slot = 1;
      j->dec_off_drop = (!(hdr.flags & WMTR_F_CONTROL) && call_can_drop_off_executor(hdr.call));
      memcpy(j->copy, scratch, hdr.size);
      memset(j->copy + hdr.size, 0, WMTR_COPY_SLACK);
      const struct wmtr_req_ext *re = (const void *)scratch;
      uint32_t rpoff = wmtr_req_payload_offset(re);
      const uint8_t *rpay = (rpoff <= hdr.size && re->payload_size <= hdr.size - rpoff) ? scratch + rpoff : NULL;
      if ((hdr.flags & WMTR_F_CLIENT_HANDLE) && rpay) {
        int ro = handle_ret_off(hdr.call);
        if (ro >= 0 && (uint32_t)ro + 8 <= re->h.params_size) {
          uint64_t new_cid = 0; memcpy(&new_cid, rpay + ro, 8);
          present_job_collect_key(h, j, new_cid);
        }
      }
      if (rpay && !(hdr.flags & WMTR_F_CONTROL)) {
        if (hdr.call == 73 || hdr.call == 100)
          present_job_collect_key(h, j, PENDING_ALL_LAYERS);
        if (hdr.call < WMTR_NCALLS && re->h.params_size >= call_params_size[hdr.call]) {
          struct object_walk walk = {h, (uint8_t *)rpay, re->payload_size, OBJECT_COLLECT_PENDING, hdr.call};
          walk.raw_relocs = 1;
          walk.pending_job = j;
          (void)objects_walk(&walk, (uint8_t *)rpay, 0);
        } else if (re->h.params_size >= 8) {
          uint64_t pw0 = 0; memcpy(&pw0, rpay, 8);
          present_job_collect_key(h, j, pw0);
        }
      }
      present_job_commit_keys(h, j);
      atomic_fetch_add(&h->n_worker, 1);
      atomic_fetch_add_explicit(&h->present_inflight, 1, memory_order_relaxed);
      if (j->dec_off_drop) atomic_fetch_add_explicit(&h->off_drop_inflight, 1, memory_order_relaxed);
      if (hdr.slot < WMTR_SLOTS) atomic_fetch_add_explicit(&h->slot_deferred[hdr.slot], 1, memory_order_relaxed);
      dispatch_async_f(h->present_q, j, present_job_run);
      continue;
    }
    if (cls == WMTR_CLASS_B || cls == WMTR_CLASS_C) {
      FLUSH_TAIL();
      struct worker_job *j = calloc(1, sizeof *j);
      j->h = h; j->len = hdr.size; j->slot = hdr.slot; j->compile = cls == WMTR_CLASS_C;
      j->dec_off_drop = (!(hdr.flags & WMTR_F_CONTROL) && hdr.call == 67);
      j->copy = calloc(1, hdr.size + WMTR_COPY_SLACK);
      memcpy(j->copy, scratch, hdr.size);
      atomic_fetch_add(&h->n_worker, 1);
      if (j->dec_off_drop) atomic_fetch_add_explicit(&h->off_drop_inflight, 1, memory_order_relaxed);
      if (j->compile) { atomic_fetch_add(&h->n_compile, 1); atomic_fetch_add(&h->compile_inflight, 1); }
      if (j->compile) dispatch_compile_job(h, j, hdr.call, hdr.flags);
      else dispatch_async_f(h->block_q, j, job_run);
      continue;
    }
    const struct wmtr_req_ext *re = (const void *)scratch;
    int dirtied_slack = (re->n_reloc > 0 || re->n_out > 0);
#ifdef WMTR_TESTING
    if (hdr.call == 65) dirtied_slack = 1;
#endif
    if (!exec_arp) exec_arp = objc_autoreleasePoolPush();
    if (h->frames_on && (hdr.flags & WMTR_F_SYNC)) {
      uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
      execute_opts(h, scratch, hdr.size, 1, NULL);
      uint64_t dt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0;
      uint64_t prev = atomic_load_explicit(&h->fr_sync_max_ns, memory_order_relaxed);
      while (dt > prev && !atomic_compare_exchange_weak_explicit(&h->fr_sync_max_ns, &prev, dt, memory_order_relaxed, memory_order_relaxed)) {}
    } else {
      execute_opts(h, scratch, hdr.size, 1, NULL);
    }
    if (++exec_arp_calls >= 32) {
      objc_autoreleasePoolPop(exec_arp);
      exec_arp = NULL;
      exec_arp_calls = 0;
    }
    if (hdr.call == 13) h->force_zero_spin_once = 1;
    if (dirtied_slack) {
      if (need_hi > dirty_hi) dirty_hi = need_hi;
      if (clean_lo < need_hi && clean_hi > S) {
        /* Slack write inside clean region invalidates [S, need_hi) */
        clean_lo = 0; clean_hi = 0;
      }
    }
  }
  FLUSH_TAIL();
  if (exec_arp) objc_autoreleasePoolPop(exec_arp);
  #undef FLUSH_TAIL
  free(scratch);
  return NULL;
}

/* WMTR_VR_FD: one link per process while contexts are alive. Proton's steam.exe may ask the runtime for the
 * headset before the game creates its device: the contexts share the link instead of the first one claiming
 * it. The last context closes the duplicated fd so the launcher can stop the host; a later context reattaches. */
static struct wmtr_vr *shared_vr;
static unsigned shared_vr_users;
static pthread_mutex_t shared_vr_lock = PTHREAD_MUTEX_INITIALIZER;

struct wmtr_vr *
wmtr_host_vr(struct wmtr_host *h) {
  return atomic_load(&h->vr);
}

static struct wmtr_vr *
vr_shared_link(const char *vf, const char *vm) {
  pthread_mutex_lock(&shared_vr_lock);
  if (!shared_vr) {
    int fd = dup(atoi(vf)); /* a dup: closing it would not end the host's session */
    shared_vr = fd >= 0 ? wmtr_vr_create(fd, vm) : NULL;
    if (!shared_vr && fd >= 0) close(fd);
    LOG(shared_vr ? 1 : 0, "VR link %s (fd %s, %s)\n", shared_vr ? "attached" : "failed", vf, vm);
  }
  struct wmtr_vr *vr = shared_vr;
  if (vr) shared_vr_users++;
  pthread_mutex_unlock(&shared_vr_lock);
  return vr;
}

static void
vr_shared_release(struct wmtr_vr *vr) {
  pthread_mutex_lock(&shared_vr_lock);
  if (vr && vr == shared_vr && shared_vr_users && !--shared_vr_users) {
    shared_vr = NULL;
    callstats_vr(vr, NULL);
    wmtr_vr_destroy(vr);
  }
  pthread_mutex_unlock(&shared_vr_lock);
}

struct wmtr_host *
wmtr_host_create(void *ring, const struct wmtr_host_ops *ops, void *ctx) {
  const char *l = getenv("WMTR_LOG");
  if (l) log_level = atoi(l);
  struct wmtr_ring *R = ring;
  /* the guest sizes blob 0: the executor reads the ring header, the request ring and the reply slots, and writes
   * the slots, all at fixed offsets up to WMTR_RING_BLOB_BYTES */
  uint64_t ring_size = 0;
  if (!ops->blob_ptr || ops->blob_ptr(ctx, 0, &ring_size) != ring || ring_size < WMTR_RING_BLOB_BYTES) {
    LOG(0, "ring blob of %llu bytes, need %llu\n", (unsigned long long)ring_size, (unsigned long long)WMTR_RING_BLOB_BYTES);
    return NULL;
  }
  if (R->magic != WMTR_RING_MAGIC || R->version != WMTR_VERSION) {
    LOG(0, "ring magic/version mismatch (%x/%u)\n", R->magic, R->version);
    return NULL;
  }
  static pthread_once_t fault_once = PTHREAD_ONCE_INIT;
  pthread_once(&fault_once, fault_install);
  struct wmtr_host *h = calloc(1, sizeof *h);
  h->ring = R;
  h->data = (uint8_t *)ring + WMTR_RING_DATA_OFFSET;
  h->slots = (struct wmtr_slot *)((uint8_t *)ring + WMTR_SLOTS_OFFSET);
  h->ops = ops; h->ctx = ctx;
  h->handles = calloc(WMTR_HANDLE_SLOTS, sizeof *h->handles);
  h->object_capacity = WMTR_HANDLE_SLOTS;
  h->objects = calloc(h->object_capacity, sizeof *h->objects);
  h->pools = calloc(1, sizeof *h->pools);
  h->pools->lock = OS_UNFAIR_LOCK_INIT;
  for (uint32_t i = 0; i < VPOOLS - 1; i++)
    h->pools->vpools[i].free_next = &h->pools->vpools[i + 1];
  h->pools->free_head = &h->pools->vpools[0];
  h->object_lock = OS_UNFAIR_LOCK_INIT;
  h->pending_lock = OS_UNFAIR_LOCK_INIT;
  h->present_slab_lock = OS_UNFAIR_LOCK_INIT;
  h->drawable_handle_lock = OS_UNFAIR_LOCK_INIT;
  h->cb_qr_lock = OS_UNFAIR_LOCK_INIT;
  h->display_dirty = 1;
  h->frames_on = frames_out() != NULL;
#ifdef WMTR_TESTING
  h->strict_objects = getenv("WMTR_TEST_STRICT_OBJECTS") != NULL;
#endif
  pthread_mutex_init(&h->lock, NULL); pthread_cond_init(&h->cond, NULL);
  const char *sp = getenv("WMTR_HOST_SPIN_US");
  wmtr_host_set_spin(h, (uint64_t)(sp && *sp ? atoll(sp) : WMTR_HOST_SPIN_US_DEFAULT) * 1000);
  h->callbacks = [[WMTRCallbackState alloc] init];
  pthread_mutex_lock(&h->callbacks->lock);
  h->callbacks->host = h;
  pthread_mutex_unlock(&h->callbacks->lock);
  const char *qr = getenv("WMTR_QUEUE_RECOVERY");
  if (!(qr && qr[0] == '0')) h->queues = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
  pthread_mutex_init(&h->view_lock, NULL);
  pthread_mutex_init(&h->sm50_lock, NULL);
  pthread_mutex_init(&h->cache_lock, NULL);
  pthread_mutex_init(&h->display_lock, NULL);
  pthread_mutex_init(&h->fr_lock, NULL);
  for (size_t i = 0; i < 64; i++) pthread_mutex_init(&h->handle_locks[i], NULL);
  h->sm50_live = CFSetCreateMutable(NULL, 0, NULL);
  dispatch_queue_attr_t qa_ui = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_CONCURRENT, QOS_CLASS_USER_INTERACTIVE, 0);
  dispatch_queue_attr_t qa_serial_ui = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
  dispatch_queue_attr_t qa_util = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_CONCURRENT, QOS_CLASS_UTILITY, 0);
  h->compile_q = dispatch_queue_create("wmtr.compile", qa_ui);
  h->compile_low_q = dispatch_queue_create("wmtr.compile.low", qa_util);
  h->block_q = dispatch_queue_create("wmtr.block", qa_ui);
  h->present_q = dispatch_queue_create("wmtr.present", qa_serial_ui);
  h->fx_present_q = dispatch_queue_create("wmtr.fx.present", qa_serial_ui);
  fx_context_attach();
  pthread_attr_t a;
  pthread_attr_init(&a);
  pthread_attr_set_qos_class_np(&a, QOS_CLASS_USER_INTERACTIVE, 0);
  const char *vs = getenv("WMTR_VR_SOCKET"), *vf = getenv("WMTR_VR_FD"), *vm = getenv("WMTR_VR_MACH_NAME");
  if (vf && *vf && vm && *vm) {
    /* steamac-vm (same process) holds the socketpair end and spawned steamac-vrhost with the other one */
    struct wmtr_vr *vr = vr_shared_link(vf, vm);
    if (vr) { atomic_store(&h->vr, vr); h->owns_vr = 2; callstats_vr(NULL, vr); } /* shared link ref held until destroy */
  } else if (vs && *vs && vm && *vm) {
    struct wmtr_vr *vr = wmtr_vr_connect(vs, vm);
    LOG(vr ? 1 : 0, "VR link %s (%s, %s)\n", vr ? "connected" : "failed", vs, vm);
    if (vr) { atomic_store(&h->vr, vr); h->owns_vr = 1; callstats_vr(NULL, vr); }
  }
  pthread_create(&h->thread, &a, executor, h);
  pthread_attr_destroy(&a);
  return h;
}

void
wmtr_host_set_vr(struct wmtr_host *h, struct wmtr_vr *vr) {
  callstats_vr(atomic_load(&h->vr), vr);
  atomic_store(&h->vr, vr);
}

void
wmtr_host_set_spin(struct wmtr_host *h, uint64_t ns) {
  atomic_store_explicit(&h->spin_base_ns, ns, memory_order_relaxed);
  atomic_store_explicit(&h->spin_ticks, host_ns_to_spin_ticks(ns), memory_order_relaxed);
  uint64_t burst_ns = ns ? (ns > 100000ull ? ns : 100000ull) : 0ull;
  uint64_t floor_ns = ns ? (ns < 15000ull ? ns : 15000ull) : 0ull;
  atomic_store_explicit(&h->spin_burst_cap_ticks, host_ns_to_spin_ticks(burst_ns), memory_order_relaxed);
  atomic_store_explicit(&h->spin_floor_ticks, host_ns_to_spin_ticks(floor_ns), memory_order_relaxed);
  atomic_store_explicit(&h->spin_min_step_ticks, host_ns_to_spin_ticks(15000ull), memory_order_relaxed);
}

void
wmtr_host_kick(struct wmtr_host *h) {
  if (__atomic_load_n(&cs_state, __ATOMIC_RELAXED) == 1) atomic_fetch_add_explicit(&cs_kicks, 1, memory_order_relaxed);
  pthread_mutex_lock(&h->lock);
  h->kicked = 1;
  pthread_cond_signal(&h->cond);
  pthread_mutex_unlock(&h->lock);
}

void
wmtr_host_destroy(struct wmtr_host *h) {
  pthread_mutex_lock(&h->callbacks->lock);
  h->callbacks->host = NULL;
  pthread_mutex_unlock(&h->callbacks->lock);
  while (atomic_load_explicit(&h->callbacks->active_wakes, memory_order_acquire) != 0)
    sched_yield();
  pthread_mutex_lock(&h->lock);
  h->quit = 1;
  pthread_cond_signal(&h->cond);
  pthread_mutex_unlock(&h->lock);
  pthread_join(h->thread, NULL);
  callstats_dump();
  {
    struct wmtr_vr *cur_vr = atomic_load(&h->vr);
    if (h->owns_vr == 1 && cur_vr) wmtr_vr_cancel_waits(cur_vr);
  }
  /* drain present_q first since it can hand off class B/C work onto block_q/compile_q/compile_low_q */
  dispatch_sync(h->present_q, ^{});
  dispatch_sync(h->fx_present_q, ^{});
  dispatch_barrier_sync(h->compile_q, ^{});
  dispatch_barrier_sync(h->compile_low_q, ^{});
  dispatch_barrier_sync(h->block_q, ^{});
  for (struct present_job *pj = h->present_slab_free; pj;) {
    struct present_job *nx = pj->free_next;
    free(pj);
    pj = nx;
  }
  h->present_slab_free = NULL;
  h->present_slab_cnt = 0;
  if (h->queues) { /* before callbacks goes: object_drop below finds no queue state */
    CFDictionaryApplyFunction(h->queues, qr_free, NULL);
    CFRelease(h->queues);
    h->queues = NULL;
  }
  /* overflow frees are of no use to a client that is gone; no deallocator can add one now
   * (push_free saw host == NULL above and the executor has been joined) */
  pthread_mutex_lock(&h->callbacks->lock);
  free(h->free_ovf); h->free_ovf = NULL;
  h->n_free_ovf = h->cap_free_ovf = 0;
  atomic_store_explicit(&h->n_free_ovf_hint, 0, memory_order_relaxed);
  free(h->event_ovf); h->event_ovf = NULL;
  h->n_event_ovf = h->cap_event_ovf = 0;
  atomic_store_explicit(&h->n_event_ovf_hint, 0, memory_order_relaxed);
  pthread_mutex_unlock(&h->callbacks->lock);
  /* the client is gone: take down the views it never released */
  pthread_mutex_lock(&h->view_lock);
  for (uint32_t i = 0; i < h->n_views; i++) {
    object_drop(h, h->views[i], 0);
    if (h->ops->release_view) h->ops->release_view(h->ctx, h->views[i]);
  }
  h->n_views = 0;
  free(h->views); h->views = NULL; h->cap_views = 0;
  pthread_mutex_unlock(&h->view_lock);
  /* and the parsed shaders it never destroyed, as its SM50Destroy calls would (the queues are drained) */
  CFIndex n_sm50 = CFSetGetCount(h->sm50_live);
  const void **sm50 = n_sm50 ? malloc(n_sm50 * sizeof *sm50) : NULL;
  if (sm50) CFSetGetValues(h->sm50_live, sm50);
  for (CFIndex i = 0; sm50 && i < n_sm50; i++) {
    struct sm50_destroy_params dp = {.shader = (sm50_shader_t)sm50[i]};
    ((impl_fn)wmtr_impl_funcs[75])(&dp);
  }
  free(sm50);
  CFRelease(h->sm50_live);
  pthread_mutex_destroy(&h->sm50_lock);
  pthread_mutex_destroy(&h->cache_lock);
  shared_release(h);
  {
    struct wmtr_vr *vr = atomic_exchange(&h->vr, NULL);
    callstats_vr(vr, NULL);
    if (h->owns_vr && vr) {
      if (h->owns_vr == 2) vr_shared_release(vr);
      else wmtr_vr_destroy(vr);
    }
    h->owns_vr = 0;
  }
  [h->callbacks release]; /* pending Metal blocks keep only the retired gate alive */
  dispatch_release(h->compile_q);
  dispatch_release(h->compile_low_q);
  dispatch_release(h->block_q);
  dispatch_release(h->present_q);
  dispatch_release(h->fx_present_q);
  if (object_checks(h)) {
    os_unfair_lock_lock(&h->object_lock);
    objects_end_open_encoders(h);
    os_unfair_lock_unlock(&h->object_lock);
  }
  for (uint32_t slot = 0; slot < WMTR_SLOTS; slot++) {
    while (h->pools->top[slot]) vpool_pop(h, h->pools->top[slot]);
    for (uint32_t i = 0; i < VPOOL_LOOSE; i++) {
      id obj = h->pools->loose[slot][i];
      if (obj) { object_drop(h, (uint64_t)obj, 1); [obj release]; }
    }
  }
  if (object_checks(h)) for (uint32_t i = 0; i < h->object_capacity; i++) {
    struct object_entry *e = &h->objects[i];
    if (!e->value || e->value == UINT64_MAX) continue;
    if (e->plain) {
      struct host_listener *listener = (void *)(uintptr_t)e->value;
      [listener->listener release];
      free(listener);
    } else for (uint32_t n = 0; n < e->refs; n++) [(id)e->value release];
  }
  for (uint32_t i = 0; i < VPOOLS; i++) free(h->pools->vpools[i].objs);
  free(h->pools);
  free(h->objects);
  for (uint32_t i = 0; i < h->cb_qr_cap; i++) {
    uint64_t k = h->cb_qr[i].cb;
    if (k && k != UINT64_MAX) { [h->cb_qr[i].client release]; [h->cb_qr[i].serving release]; }
  }
  free(h->cb_qr); h->cb_qr = NULL; h->cb_qr_cap = h->cb_qr_count = h->cb_qr_tombs = 0;
  free(h->drawable_handles); h->drawable_handles = NULL;
  h->drawable_handle_cap = h->drawable_handle_count = h->drawable_handle_tombs = 0;
  free(h->pending_refs); h->pending_refs = NULL; h->pending_cap = h->pending_count = h->pending_tombs = 0;
  fx_context_detach();
  fx_cleanup_if_idle();
  pthread_mutex_destroy(&h->display_lock);
  pthread_mutex_destroy(&h->fr_lock);
  for (size_t i = 0; i < 64; i++) pthread_mutex_destroy(&h->handle_locks[i]);
  pthread_mutex_destroy(&h->view_lock);
  pthread_cond_destroy(&h->cond);
  pthread_mutex_destroy(&h->lock);
  free(h->handles);
  free(h);
}

uint64_t
wmtr_host_progress(struct wmtr_host *h, uint32_t slot) {
  if (slot < WMTR_SLOTS) return __atomic_load_n(&h->slots[slot].done_seq, __ATOMIC_ACQUIRE);
  return __atomic_load_n(&h->ring->event_head, __ATOMIC_ACQUIRE);
}

void
wmtr_host_get_stats(struct wmtr_host *h, struct wmtr_host_stats *o) {
  o->requests = atomic_load_explicit(&h->n_req, memory_order_relaxed);
  o->sync_requests = atomic_load_explicit(&h->n_sync, memory_order_relaxed);
  o->bytes = atomic_load_explicit(&h->n_bytes, memory_order_relaxed);
  o->worker_calls = atomic_load_explicit(&h->n_worker, memory_order_relaxed);
  o->idle_sleeps = atomic_load_explicit(&h->n_sleep, memory_order_relaxed);
}

/* DXMT's unix side references ntdll's NtSetEvent for the CFRunLoop listener path, which the
 * host replaces (calls 104/108-110 above); this definition only satisfies the linker. */
NTSTATUS NtSetEvent(void *handle, void *prev) { (void)handle; (void)prev; return STATUS_UNSUCCESSFUL; }

/* ------------------------------------------------------------------------------------------- *
 * default presenter: one window per client HWND, created on the main thread of the embedding
 * application (wmtr-server, or the steamac launcher that hosts libkrun). It never activates, so it
 * does not take focus from the user's apps. */
/* WMTR_PRESENT=overlay (used inside the steamac launcher): the game's CAMetalLayer becomes an aspect-fit
 * sublayer of the launcher's VM view (class VMView, a layer-backed NSView whose backing layer shows the
 * guest scanout), so the game appears in the VM window and input keeps going to the guest unchanged.
 * Otherwise (wmtr-server): one window per HWND. */
static NSView *
find_vm_view(NSView *v) {
  if ([NSStringFromClass([v class]) hasSuffix:@"VMView"]) return v;
  for (NSView *c in [v subviews]) {
    NSView *f = find_vm_view(c);
    if (f) return f;
  }
  return nil;
}

__attribute__((visibility("default"))) uint64_t
wmtr_present_create_view(void *ctx, uint64_t hwnd, void *device, uint64_t *layer_out) {
  const char *mode = getenv("WMTR_PRESENT");
  int overlay = mode && !strcmp(mode, "overlay");
  __block NSView *view = nil;
  __block CAMetalLayer *layer = nil;
  __block BOOL usedAttach = NO;
  os_unfair_lock_lock(&fx_lock);
  int want_fi = fx_cfg.frame_interp && fx_fi_supported_on_device((id<MTLDevice>)device);
  os_unfair_lock_unlock(&fx_lock);
  const char *nd = getenv("WMTR_DRAWABLES");
  NSUInteger maxDrawables = want_fi ? 3 : ((nd && atoi(nd) == 3) ? 3 : 2);
  dispatch_sync(dispatch_get_main_queue(), ^{
    layer = [[CAMetalLayer layer] retain];
    layer.device = (id<MTLDevice>)device;
    layer.opaque = YES;
    layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    layer.maximumDrawableCount = maxDrawables;
    if (overlay) {
      for (NSWindow *w in [NSApp windows]) {
        NSView *vm = find_vm_view([w contentView]);
        if (!vm || !vm.layer) continue;
        view = [vm retain];
        layer.frame = vm.layer.bounds;
        layer.contentsScale = w.backingScaleFactor;
        layer.contentsGravity = kCAGravityResizeAspect;
        layer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
        if ([vm respondsToSelector:@selector(attachGameLayer:)]) {
          ((void (*)(id, SEL, id))objc_msgSend)(vm, @selector(attachGameLayer:), layer);
          usedAttach = YES;
        } else {
          /* the launcher shows game layers only while a game has the guest's focus (VMView.gameLayersVisible) */
          if ([vm respondsToSelector:@selector(gameLayersVisible)])
            layer.hidden = ![[vm valueForKey:@"gameLayersVisible"] boolValue];
          [vm.layer addSublayer:layer];
          /* re-apply the view's layer policy (visibility, Metal HUD placement) now that the layer exists */
          if ([vm respondsToSelector:@selector(gameLayersVisible)])
            [vm setValue:[vm valueForKey:@"gameLayersVisible"] forKey:@"gameLayersVisible"];
        }
        break;
      }
      if (!view) NSLog(@"wmtr: no VMView found for the overlay presenter");
      return;
    }
    NSRect r = NSMakeRect(80, 80, 1280, 800);
    NSWindow *w = [[NSWindow alloc] initWithContentRect:r
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    [w setTitle:[NSString stringWithFormat:@"wmtr hwnd %llx", (unsigned long long)hwnd]];
    view = [[NSView alloc] initWithFrame:r];
    view.wantsLayer = YES;
    layer.contentsScale = 1.0;
    view.layer = layer;
    [w setContentView:view];
    [w orderFront:nil]; /* never activate: do not take focus from the user's apps */
  });
  if (!view) { [layer release]; return 0; }
  *layer_out = (uint64_t)layer; /* transfers the +1 retain from dispatch_sync */
  WMTRPresentView *pv = [[WMTRPresentView alloc] init];
  pv->view = view;
  pv->layer = [layer retain];
  pv->overlay = overlay ? YES : NO;
  pv->usedAttachSelector = usedAttach;
  return (uint64_t)pv;
}

__attribute__((visibility("default"))) void
wmtr_present_release_view(void *ctx, uint64_t v) {
  WMTRPresentView *pv = (WMTRPresentView *)v;
  if (!pv) return;
  fx_layer_destroy(pv->layer);
  dispatch_async(dispatch_get_main_queue(), ^{
    if (pv->overlay) {
      if ([pv->view respondsToSelector:@selector(removeGameLayer:)]) {
        ((void (*)(id, SEL, id))objc_msgSend)(pv->view, @selector(removeGameLayer:), pv->layer);
      } else {
        [pv->layer removeFromSuperlayer];
        if ([pv->view respondsToSelector:@selector(gameLayersVisible)])
          [pv->view setValue:[pv->view valueForKey:@"gameLayersVisible"] forKey:@"gameLayersVisible"];
      }
    } else {
      [[pv->view window] close];
    }
    [pv release];
  });
}

/* ring layout for embedders' tests (offsets within blob 0) */
__attribute__((visibility("default"))) void
wmtr_layout(uint64_t *ring_bytes, uint64_t *data_offset, uint64_t *slots_offset, uint64_t *slot_size) {
  *ring_bytes = WMTR_RING_BLOB_BYTES;
  *data_offset = WMTR_RING_DATA_OFFSET;
  *slots_offset = WMTR_SLOTS_OFFSET;
  *slot_size = sizeof(struct wmtr_slot);
}

/* host ABI reported to embedders (libkrun's wmtr context): 1 = blob_ptr + wake ops, wmtr_layout;
 * 2 = ABI 1 + optional create_view/release_view/map_path ops (NULL -> the call fails / path kept) */
__attribute__((visibility("default"))) uint32_t
wmtr_host_abi_version(void) {
  return 2;
}
