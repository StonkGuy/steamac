/* wmtr VR export: see include/wmtr_vr.h. Manual retain/release, like wmtr_host.m. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <IOSurface/IOSurface.h>
#include <dispatch/dispatch.h>
#include <servers/bootstrap.h>
#include <mach/mach.h>
#include <objc/message.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <stdatomic.h>
#include <pthread.h>
#include <os/lock.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define WINEMETAL_API
#include "winemetal_thunks.h"
#include "vrlink.h"
#include "steamac_vr_guest.h"
#include "wmtr_vr.h"

_Static_assert(VRL_INPUT_COUNT == SVR_IN_COUNT, "vrlink.h and the guest protocol disagree on input ids");
_Static_assert((int)VRL_DEV_COUNT == (int)SVR_DEV_COUNT && sizeof(struct vrl_pose) == sizeof(struct svr_pose), "pose layout");
/* the guest runtime builds WMTVRSubmitInfo from its own mirror of the struct */
_Static_assert(sizeof(struct svr_wmtvr_submit) == sizeof(struct WMTVRSubmitInfo) &&
                   offsetof(struct svr_wmtvr_submit, wait_value) == offsetof(struct WMTVRSubmitInfo, wait_value) &&
                   offsetof(struct svr_wmtvr_submit, fov) == offsetof(struct WMTVRSubmitInfo, fov) &&
                   offsetof(struct svr_wmtvr_submit, signal_event) == offsetof(struct WMTVRSubmitInfo, signal_event) &&
                   offsetof(struct svr_wmtvr_submit, signal_value) == offsetof(struct WMTVRSubmitInfo, signal_value) &&
                   offsetof(struct svr_wmtvr_submit, flags) == offsetof(struct WMTVRSubmitInfo, flags) &&
                   offsetof(struct svr_wmtvr_submit, reserved) == offsetof(struct WMTVRSubmitInfo, reserved) &&
                   SVR_SUBMIT_SIGNAL_ONLY == WMTVR_SUBMIT_SIGNAL_ONLY,
               "svr_wmtvr_submit must match DXMT's WMTVRSubmitInfo");

#define STATUS_SUCCESS 0
#define STATUS_INVALID_PARAMETER ((int)0xC000000D)
#define STATUS_NOT_SUPPORTED ((int)0xC00000BB)
#define STATUS_UNSUCCESSFUL ((int)0xC0000001)

#define VR_IMAGES 3 /* Copy #2 fallback images per eye */
#define VR_SIGNALS 64 /* DXMT signals its queue event once per command chunk: several frames' worth */
#define VR_EVENT_CACHE 32

#define VR_POOL_SLOTS 8

struct vr_active_blit {
  uint64_t seq;
  id<MTLSharedEvent> ev[2];
  uint64_t val[2];
  struct vr_active_blit *next;
  int pool_idx;
};

struct vr_eager_state {
  _Atomic int refs;
  int send_done, send_ok, cb_done;
  int pool_idx;
};

struct vr_gate {
  os_unfair_lock lock;
  os_unfair_lock cpu_sig_lock;
  struct wmtr_vr *vr;
  _Atomic int refs;
  _Atomic int cb_active;
  struct vr_active_blit blit_pool[VR_POOL_SLOTS];
  uint8_t blit_used[VR_POOL_SLOTS];
  struct vr_eager_state es_pool[VR_POOL_SLOTS];
  uint8_t es_used[VR_POOL_SLOTS];
};

static struct vr_active_blit *
blit_alloc_locked(struct vr_gate *gate) {
  if (gate) {
    for (int i = 0; i < VR_POOL_SLOTS; i++) {
      if (!gate->blit_used[i]) {
        gate->blit_used[i] = 1;
        struct vr_active_blit *b = &gate->blit_pool[i];
        memset(b, 0, sizeof *b);
        b->pool_idx = i;
        return b;
      }
    }
  }
  struct vr_active_blit *b = calloc(1, sizeof *b);
  if (b) b->pool_idx = -1;
  return b;
}

static void
blit_free_locked(struct vr_gate *gate, struct vr_active_blit *b) {
  if (!b) return;
  if (gate && b->pool_idx >= 0 && b->pool_idx < VR_POOL_SLOTS) {
    gate->blit_used[b->pool_idx] = 0;
  } else {
    free(b);
  }
}

static struct vr_eager_state *
es_alloc_locked(struct vr_gate *gate) {
  if (gate) {
    for (int i = 0; i < VR_POOL_SLOTS; i++) {
      if (!gate->es_used[i]) {
        gate->es_used[i] = 1;
        struct vr_eager_state *es = &gate->es_pool[i];
        memset(es, 0, sizeof *es);
        es->pool_idx = i;
        return es;
      }
    }
  }
  struct vr_eager_state *es = calloc(1, sizeof *es);
  if (es) es->pool_idx = -1;
  return es;
}

static void
es_free_locked(struct vr_gate *gate, struct vr_eager_state *es) {
  if (!es) return;
  if (gate && es->pool_idx >= 0 && es->pool_idx < VR_POOL_SLOTS) {
    gate->es_used[es->pool_idx] = 0;
  } else {
    free(es);
  }
}

struct vr_swapchain {
  _Atomic uint32_t id;
  uint32_t width, height, format, flags;
  IOSurfaceRef surface[VR_IMAGES];
  id<MTLTexture> image[VR_IMAGES];
  _Atomic int busy[VR_IMAGES]; /* between the blit and VRL_RELEASE */
  _Atomic int64_t busy_since_ns[VR_IMAGES];
  _Atomic uint64_t busy_frame_id[VR_IMAGES];
};

struct vr_direct_swapchain {
  _Atomic uint32_t id;
  uint32_t tex_w, tex_h, format, flags;
  uint32_t count;
  IOSurfaceID ios_id[VRL_MAX_IMAGES];
  IOSurfaceRef surface[VRL_MAX_IMAGES];
  _Atomic int busy[VRL_MAX_IMAGES];
  _Atomic int64_t busy_since_ns[VRL_MAX_IMAGES];
  _Atomic uint64_t busy_frame_id[VRL_MAX_IMAGES];
  id<MTLSharedEvent> sig_ev[VRL_MAX_IMAGES];
  uint64_t sig_val[VRL_MAX_IMAGES];
};

struct vr_event_entry {
  id<MTLSharedEvent> ev;
  uint32_t id;
  uint64_t last_used;
};

struct wmtr_vr {
  int fd;
  char mach_name[128];
  mach_port_t service;
  id<MTLDevice> device;
  id<MTLCommandQueue> queue;
  id<MTLCommandBuffer> last_cb;
  id<MTLSharedEvent> copy_ev;
  uint64_t copy_val;
  uint32_t copy_ev_id;
  MTLSharedEventListener *listener;
  dispatch_queue_t listener_queue;
  struct vr_swapchain sc[2]; /* Copy #2 staging swapchains */
  struct vr_direct_swapchain direct_sc[2]; /* zero-copy IOSurface swapchains */
  struct vr_event_entry ev_cache[VR_EVENT_CACHE];
  uint32_t next_ev_id;
  uint64_t ev_lru_seq;
  uint32_t generation;       /* bumps swapchain ids on recreate: id = eye + 1 + 2 * generation */
  _Atomic uint32_t host_caps;
  _Atomic uint64_t submits, sent, dropped, released, errors, swapchains;
  _Atomic int warned;
  _Atomic int inflight; /* command buffers / listeners whose completion handler has not run */
  struct vr_gate *gate;
  struct vr_active_blit *blits_head, *blits_tail;
  uint64_t blit_seq;
  /* submit serialization across multi-context shared_vr */
  pthread_mutex_t submit_lock;
  /* socket send serialization across reader/query/submit/completion threads */
  pthread_mutex_t send_lock;
  /* newest host state for the guest's polls; under `lock` (the reader thread and the executor both drain) */
  pthread_mutex_t lock;
  pthread_cond_t timing_cond;
  int stopping;
  pthread_t reader;
  _Atomic int quit;
  struct vrl_state state;
  struct vrl_timing timing;
  struct wmtr_vr_cadence cadence; /* SVR_FRAME ids/times (wmtr_vr_frame_cadence), under `lock` */
  /* poll deduplication for SVR_FRAME retries while awaiting pacer frame */
  int poll_valid;
  uint64_t poll_guest, poll_host, poll_id;
  int64_t poll_wake, poll_disp;
  struct vrl_poses poses;
  struct vrl_input input;
  _Atomic uint64_t queries, haptics;
  _Atomic int have_state; /* a VRL_STATE arrived on this link */
  _Atomic int vr_connected;
  _Atomic int64_t last_submit_ns;
  int64_t state_wait_ns;  /* when a hello last waited for it */
  /* where a frame's time between WMTVRSubmit and VRL_SUBMIT goes (wmtr_vr_stats.stage_ns) */
  _Atomic uint64_t stage_frames, stage_ns[WMTR_VR_STAGES];
  /* the newest shared-event signals the executor encoded for the guest (wmtr_vr_note_signal), under sig_lock */
  os_unfair_lock sig_lock;
  struct vr_signal { uint64_t event, value; int64_t t; } sig[VR_SIGNALS];
  unsigned sig_n;
};

/* a runtime hello on a link without host state yet: how long it waits, how often it asks the host again, and how
 * long until the next hello waits again (a host that never answers must not slow every hello down) */
#define VR_STATE_WAIT_NS 250000000ll
#define VR_STATE_ASK_NS 50000000ll
#define VR_STATE_WAIT_AGAIN_NS 2000000000ll

_Static_assert(WMTR_VR_FRAME_FROM_PACER == SVR_FRAME_FROM_PACER && WMTR_VR_FRAME_PACER_LIVE == SVR_FRAME_PACER_LIVE,
               "cadence flags are the guest's SVR_FRAME_* flags");

static int64_t
now_ns(void) {
  return (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static void
vr_log(struct wmtr_vr *vr, const char *msg) {
  if (atomic_fetch_add(&vr->warned, 1) < 16) fprintf(stderr, "wmtr-vr: %s\n", msg);
}

/* IOSurface layout for the pixel formats VR eye textures use */
static int
format_info(uint32_t mtl, uint32_t *fourcc, uint32_t *bpe) {
  switch (mtl) {
  case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: *fourcc = 'RGBA'; *bpe = 4; return 1;
  case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB: *fourcc = 'BGRA'; *bpe = 4; return 1;
  case MTLPixelFormatRGBA16Float: *fourcc = 'RGhA'; *bpe = 8; return 1;
  case MTLPixelFormatRGB10A2Unorm: *fourcc = 0; *bpe = 4; return 1;
  default: return 0;
  }
}

static ssize_t
vr_send_dgram(struct wmtr_vr *vr, const void *p, size_t n, int flags, int *err_out) {
  ssize_t r;
  int err = 0;
  pthread_mutex_lock(&vr->send_lock);
  do r = send(vr->fd, p, n, flags); while (r < 0 && errno == EINTR);
  if (r < 0) err = errno;
  pthread_mutex_unlock(&vr->send_lock);
  if (err_out) *err_out = err;
  return r;
}

static int
send_packet(struct wmtr_vr *vr, const void *p, size_t n) {
  ssize_t r = vr_send_dgram(vr, p, n, 0, NULL);
  if (r != (ssize_t)n) { atomic_fetch_add(&vr->errors, 1); return 0; }
  return 1;
}

static mach_port_t
service_port(struct wmtr_vr *vr) {
  if (vr->service == MACH_PORT_NULL &&
      bootstrap_look_up(bootstrap_port, vr->mach_name, &vr->service) != KERN_SUCCESS)
    vr->service = MACH_PORT_NULL;
  return vr->service;
}

static struct vr_gate *
gate_ref(struct vr_gate *g) {
  if (g) atomic_fetch_add(&g->refs, 1);
  return g;
}

static void
gate_unref(struct vr_gate *g) {
  if (g && atomic_fetch_sub(&g->refs, 1) == 1) free(g);
}

static os_unfair_lock null_cpu_sig_lock = OS_UNFAIR_LOCK_INIT;

static void
signal_cpu_event(struct vr_gate *gate, id<MTLSharedEvent> ev, uint64_t val) {
  if (!ev || !val) return;
  os_unfair_lock *lk = gate ? &gate->cpu_sig_lock : &null_cpu_sig_lock;
  os_unfair_lock_lock(lk);
  if (ev.signaledValue < val) ev.signaledValue = val;
  os_unfair_lock_unlock(lk);
}

static void
swapchain_free(struct vr_swapchain *s) {
  for (int i = 0; i < VR_IMAGES; i++) {
    [s->image[i] release]; s->image[i] = nil;
    if (s->surface[i]) CFRelease(s->surface[i]);
    s->surface[i] = NULL;
    atomic_store(&s->busy_frame_id[i], 0);
    atomic_store(&s->busy_since_ns[i], 0);
    atomic_store(&s->busy[i], 0);
  }
  atomic_store(&s->id, 0);
}

static void
direct_swapchain_reset(struct vr_direct_swapchain *s, pthread_mutex_t *lock, struct vr_gate *gate) {
  id<MTLSharedEvent> evs[VRL_MAX_IMAGES];
  uint64_t vals[VRL_MAX_IMAGES];
  IOSurfaceRef surfs[VRL_MAX_IMAGES];
  if (lock) pthread_mutex_lock(lock);
  atomic_store(&s->id, 0);
  for (uint32_t i = 0; i < VRL_MAX_IMAGES; i++) {
    evs[i] = s->sig_ev[i];
    vals[i] = s->sig_val[i];
    surfs[i] = s->surface[i];
    s->sig_ev[i] = nil;
    s->sig_val[i] = 0;
    s->surface[i] = NULL;
    s->ios_id[i] = 0;
    atomic_store(&s->busy_frame_id[i], 0);
    atomic_store(&s->busy_since_ns[i], 0);
    atomic_store(&s->busy[i], 0);
  }
  s->count = 0;
  s->tex_w = s->tex_h = s->format = s->flags = 0;
  if (lock) pthread_mutex_unlock(lock);
  for (uint32_t i = 0; i < VRL_MAX_IMAGES; i++) {
    if (evs[i]) {
      signal_cpu_event(gate, evs[i], vals[i]);
      [evs[i] release];
    }
    if (surfs[i]) CFRelease(surfs[i]);
  }
}

static int
send_mach_swapchain(struct wmtr_vr *vr, uint32_t sc_id, IOSurfaceRef const *surfaces, uint32_t count,
                    uint32_t width, uint32_t height, uint32_t format, uint32_t flags) {
  mach_port_t svc = service_port(vr);
  if (svc == MACH_PORT_NULL) { vr_log(vr, "vrhost mach service not found"); return 0; }
  struct vrl_mach_swapchain m;
  memset(&m, 0, sizeof m);
  for (uint32_t i = 0; i < count; i++) {
    m.ports[i].name = IOSurfaceCreateMachPort(surfaces[i]);
    m.ports[i].disposition = MACH_MSG_TYPE_MOVE_SEND;
    m.ports[i].type = MACH_MSG_PORT_DESCRIPTOR;
  }
  for (uint32_t i = count; i < VRL_MAX_IMAGES; i++) {
    m.ports[i].name = MACH_PORT_NULL;
    m.ports[i].disposition = MACH_MSG_TYPE_COPY_SEND;
    m.ports[i].type = MACH_MSG_PORT_DESCRIPTOR;
  }
  m.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0) | MACH_MSGH_BITS_COMPLEX;
  m.header.msgh_size = sizeof m;
  m.header.msgh_remote_port = svc;
  m.header.msgh_id = VRL_MACH_SWAPCHAIN_ID;
  m.body.msgh_descriptor_count = VRL_MAX_IMAGES;
  m.swapchain_id = sc_id;
  m.image_count = count;
  kern_return_t kr = mach_msg(&m.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof m, 0, MACH_PORT_NULL, 1000, MACH_PORT_NULL);
  if (kr != KERN_SUCCESS) {
    for (uint32_t i = 0; i < count; i++) mach_port_deallocate(mach_task_self(), m.ports[i].name);
    mach_port_deallocate(mach_task_self(), vr->service);
    vr->service = MACH_PORT_NULL;
    vr_log(vr, "mach send of swapchain ports failed");
    return 0;
  }
  struct vrl_swapchain p = {{VRL_SWAPCHAIN, sizeof p}, sc_id, count, width, height, format, flags};
  if (!send_packet(vr, &p, sizeof p)) return 0;
  atomic_fetch_add(&vr->swapchains, 1);
  return 1;
}

/* (re)create eye `eye`'s Copy #2 swapchain: images, ports to the host (Mach first), then VRL_SWAPCHAIN */
static int
swapchain_make(struct wmtr_vr *vr, int eye, uint32_t w, uint32_t h, uint32_t format, uint32_t flags) {
  struct vr_swapchain *s = &vr->sc[eye];
  uint32_t fourcc, bpe;
  if (!format_info(format, &fourcc, &bpe)) { vr_log(vr, "unsupported eye texture format"); return 0; }
  if (service_port(vr) == MACH_PORT_NULL) { vr_log(vr, "vrhost mach service not found"); return 0; }
  swapchain_free(s);
  vr->generation++;
  uint32_t sc_id = (uint32_t)eye + 1 + 2 * vr->generation;
  s->width = w; s->height = h; s->format = format; s->flags = flags;
  for (int i = 0; i < VR_IMAGES; i++) {
    NSMutableDictionary *props = [NSMutableDictionary dictionaryWithObjectsAndKeys:
      @(w), (id)kIOSurfaceWidth,
      @(h), (id)kIOSurfaceHeight,
      @(bpe), (id)kIOSurfaceBytesPerElement,
      nil];
    if (fourcc) [props setObject:@(fourcc) forKey:(id)kIOSurfacePixelFormat];
    s->surface[i] = IOSurfaceCreate((CFDictionaryRef)props);
    if (!s->surface[i]) { swapchain_free(s); vr_log(vr, "IOSurfaceCreate failed"); return 0; }
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeShared;
    s->image[i] = [vr->device newTextureWithDescriptor:d iosurface:s->surface[i] plane:0];
    if (!s->image[i]) { swapchain_free(s); vr_log(vr, "IOSurface texture failed"); return 0; }
  }
  if (!send_mach_swapchain(vr, sc_id, s->surface, VR_IMAGES, w, h, format, flags)) {
    swapchain_free(s);
    return 0;
  }
  atomic_store(&s->id, sc_id);
  return 1;
}

static uint32_t
export_shared_event_locked(struct wmtr_vr *vr, id<MTLSharedEvent> ev) {
  if (!vr || !ev) return 0;
  if (!(atomic_load(&vr->host_caps) & VRL_CAP_SHARED_EVENT)) return 0;
  SEL port_sel = @selector(eventPort);
  if (![ev respondsToSelector:port_sel]) return 0;
  mach_port_t svc = service_port(vr);
  if (svc == MACH_PORT_NULL) return 0;

  uint64_t seq = ++vr->ev_lru_seq;
  int empty = -1, oldest = 0;
  for (int i = 0; i < VR_EVENT_CACHE; i++) {
    if (vr->ev_cache[i].ev == ev) {
      vr->ev_cache[i].last_used = seq;
      return vr->ev_cache[i].id;
    }
    if (!vr->ev_cache[i].ev && empty < 0) empty = i;
    if (vr->ev_cache[i].ev && vr->ev_cache[i].last_used < vr->ev_cache[oldest].last_used) oldest = i;
  }

  mach_port_t ev_port = ((mach_port_t (*)(id, SEL))objc_msgSend)((id)ev, port_sel);
  if (ev_port == MACH_PORT_NULL) return 0;

  uint32_t eid = ++vr->next_ev_id;
  if (!eid) eid = ++vr->next_ev_id;

  struct vrl_mach_event m;
  memset(&m, 0, sizeof m);
  m.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0) | MACH_MSGH_BITS_COMPLEX;
  m.header.msgh_size = sizeof m;
  m.header.msgh_remote_port = svc;
  m.header.msgh_id = VRL_MACH_EVENT_ID;
  m.body.msgh_descriptor_count = 1;
  m.port.name = ev_port;
  m.port.disposition = MACH_MSG_TYPE_COPY_SEND;
  m.port.type = MACH_MSG_PORT_DESCRIPTOR;
  m.event_id = eid;

  kern_return_t kr = mach_msg(&m.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof m, 0, MACH_PORT_NULL, 1000, MACH_PORT_NULL);
  if (kr != KERN_SUCCESS) {
    if (vr->service) {
      mach_port_deallocate(mach_task_self(), vr->service);
      vr->service = MACH_PORT_NULL;
    }
    for (int i = 0; i < VR_EVENT_CACHE; i++) {
      [vr->ev_cache[i].ev release];
      vr->ev_cache[i].ev = nil;
      vr->ev_cache[i].id = 0;
      vr->ev_cache[i].last_used = 0;
    }
    vr->copy_ev_id = 0;
    return 0;
  }

  int slot = empty >= 0 ? empty : oldest;
  if (vr->ev_cache[slot].ev) {
    [vr->ev_cache[slot].ev release];
    vr->ev_cache[slot].ev = nil;
  }
  vr->ev_cache[slot].ev = [ev retain];
  vr->ev_cache[slot].id = eid;
  vr->ev_cache[slot].last_used = seq;
  return eid;
}

/* host packets (non-blocking): VRL_RELEASE marks images free; state, timing, poses and input replace the cached
 * copies the guest's polls are answered from. Called by the reader thread and on the executor before a submit or
 * query (recursive lock: wmtr_vr_query holds it while answering). */
static void
drain_releases(struct wmtr_vr *vr) {
  struct {
    id<MTLSharedEvent> ev;
    uint64_t val;
  } rel_sigs[32];
  int n_rel_sigs = 0;
  int wake_timing = 0;

  pthread_mutex_lock(&vr->lock);
  union {
    struct vrl_header h; struct vrl_hello hello; struct vrl_release r; struct vrl_state s;
    struct vrl_timing t; struct vrl_poses p; struct vrl_input i; uint8_t raw[2048];
  } u;
  for (;;) {
    ssize_t n;
    do n = recv(vr->fd, &u, sizeof u, MSG_DONTWAIT); while (n < 0 && errno == EINTR);
    if (n <= 0) break;
    if (n < (ssize_t)sizeof u.h || u.h.size != (uint32_t)n) continue;
    switch (u.h.type) {
    case VRL_HELLO:
      if (n >= (ssize_t)(offsetof(struct vrl_hello, caps) + sizeof u.hello.caps) && u.hello.version == VRL_VERSION)
        atomic_store(&vr->host_caps, u.hello.caps);
      break;
    case VRL_RELEASE:
      if (n < (ssize_t)sizeof u.r) break;
      for (int e = 0; e < 2; e++) {
        if (atomic_load(&vr->sc[e].id) == u.r.swapchain && u.r.image < VR_IMAGES) {
          if (atomic_load(&vr->sc[e].busy[u.r.image]) &&
              atomic_load(&vr->sc[e].busy_frame_id[u.r.image]) == u.r.frame_id) {
            atomic_store(&vr->sc[e].busy_frame_id[u.r.image], 0);
            atomic_store(&vr->sc[e].busy_since_ns[u.r.image], 0);
            atomic_store(&vr->sc[e].busy[u.r.image], 0);
          }
        }
        if (atomic_load(&vr->direct_sc[e].id) == u.r.swapchain && u.r.image < VRL_MAX_IMAGES) {
          struct vr_direct_swapchain *ds = &vr->direct_sc[e];
          if (atomic_load(&ds->busy[u.r.image]) &&
              atomic_load(&ds->busy_frame_id[u.r.image]) == u.r.frame_id) {
            if (ds->sig_ev[u.r.image]) {
              if (n_rel_sigs < 32) {
                rel_sigs[n_rel_sigs].ev = ds->sig_ev[u.r.image];
                rel_sigs[n_rel_sigs].val = ds->sig_val[u.r.image];
                n_rel_sigs++;
              } else {
                [ds->sig_ev[u.r.image] release];
              }
              ds->sig_ev[u.r.image] = nil;
              ds->sig_val[u.r.image] = 0;
            }
            atomic_store(&ds->busy_frame_id[u.r.image], 0);
            atomic_store(&ds->busy_since_ns[u.r.image], 0);
            atomic_store(&ds->busy[u.r.image], 0);
          }
        }
      }
      atomic_fetch_add(&vr->released, 1);
      break;
    case VRL_STATE:
      if (n == sizeof u.s) {
        vr->state = u.s;
        atomic_store_explicit(&vr->vr_connected, u.s.connected ? 1 : 0, memory_order_release);
        if (!u.s.connected) { vr->poll_valid = 0; vr->timing.frame_id = 0; wake_timing = 1; }
        atomic_store(&vr->have_state, 1);
      }
      break;
    case VRL_TIMING: if (n == sizeof u.t) { vr->timing = u.t; wake_timing = 1; } break;
    case VRL_POSES: if (n == sizeof u.p) vr->poses = u.p; break;
    case VRL_INPUT: if (n == sizeof u.i) vr->input = u.i; break;
    default: break;
    }
  }
  if (atomic_load_explicit(&vr->have_state, memory_order_acquire) && !vr->state.connected) {
    int64_t now = now_ns();
    int inflight = atomic_load(&vr->inflight);
    if (inflight == 0 && pthread_mutex_trylock(&vr->submit_lock) == 0) {
      int reclaimed = 0;
      for (int e = 0; e < 2; e++) {
        for (int i = 0; i < VR_IMAGES; i++) {
          if (atomic_load(&vr->sc[e].busy[i])) {
            int64_t since = atomic_load(&vr->sc[e].busy_since_ns[i]);
            int64_t age = (since > 0 && now > since) ? (now - since) : 0;
            if (age >= 500000000ll) {
              atomic_store(&vr->sc[e].busy_frame_id[i], 0);
              atomic_store(&vr->sc[e].busy_since_ns[i], 0);
              atomic_store(&vr->sc[e].busy[i], 0);
              reclaimed++;
            }
          }
        }
        struct vr_direct_swapchain *ds = &vr->direct_sc[e];
        for (uint32_t i = 0; i < VRL_MAX_IMAGES; i++) {
          if (atomic_load(&ds->busy[i])) {
            int64_t since = atomic_load(&ds->busy_since_ns[i]);
            int64_t age = (since > 0 && now > since) ? (now - since) : 0;
            if (age >= 500000000ll) {
              if (ds->sig_ev[i]) {
                if (n_rel_sigs < 32) {
                  rel_sigs[n_rel_sigs].ev = ds->sig_ev[i];
                  rel_sigs[n_rel_sigs].val = ds->sig_val[i];
                  n_rel_sigs++;
                } else {
                  [ds->sig_ev[i] release];
                }
                ds->sig_ev[i] = nil;
                ds->sig_val[i] = 0;
              }
              atomic_store(&ds->busy_frame_id[i], 0);
              atomic_store(&ds->busy_since_ns[i], 0);
              atomic_store(&ds->busy[i], 0);
              reclaimed++;
            }
          }
        }
      }
      pthread_mutex_unlock(&vr->submit_lock);
      if (reclaimed > 0)
        fprintf(stderr, "wmtr-vr: reclaimed %d stale busy slot(s) on disconnect (inflight=%d)\n", reclaimed, inflight);
    }
  }
  if (wake_timing) pthread_cond_broadcast(&vr->timing_cond);
  pthread_mutex_unlock(&vr->lock);

  for (int i = 0; i < n_rel_sigs; i++) {
    signal_cpu_event(vr->gate, rel_sigs[i].ev, rel_sigs[i].val);
    [rel_sigs[i].ev release];
  }
}

/* The host sends timing and poses every frame whether or not the guest calls in; read them as they come so they
 * never fill the socket and hold up VRL_RELEASE (a full receive buffer blocks the host's sends). One wake-up per
 * host packet (about three per frame), only while VR is on. */
static void *
reader_main(void *arg) {
  struct wmtr_vr *vr = arg;
  pthread_setname_np("wmtr-vr-link");
  pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
  while (!atomic_load(&vr->quit)) {
    struct pollfd pf = {vr->fd, POLLIN, 0};
    int r = poll(&pf, 1, 100);
    if (r > 0 && (pf.revents & POLLIN)) drain_releases(vr);
    else if (r > 0) usleep(10000); /* peer gone: nothing to read, keep the loop cheap until destroy */
  }
  return NULL;
}

unsigned
wmtr_vr_frame_cadence(struct wmtr_vr_cadence *c, uint64_t host_id, int64_t host_wake, int64_t host_display,
                      uint64_t guest_last, int64_t now, int64_t period, int64_t render_period, uint64_t *id,
                      int64_t *wake, int64_t *display) {
  int64_t window = 4 * period > WMTR_VR_PACER_LIVE_NS ? 4 * period : WMTR_VR_PACER_LIVE_NS;
  int live = host_id && host_wake > now - window;                               /* the pacer is running */
  int fresh = host_id && host_id != c->host_last && host_wake > now - 4 * period; /* a new, current pacer frame */
  if (fresh) {
    if (host_id < c->host_last || (int64_t)host_id + c->offset <= (int64_t)guest_last)
      c->offset = (int64_t)guest_last + 1 - (int64_t)host_id; /* host restarted: continue after the guest's id */
    c->host_last = host_id;
    *id = (uint64_t)((int64_t)host_id + c->offset);
    *wake = host_wake, *display = host_display;
  } else if (live) {
    /* the pacer's next frame is not out yet: a local one at the time it is due, for a guest that does not wait;
     * a period after the last one at least, or a guest that asks again at once (one that does not wait, or a
     * runtime that gave up waiting) renders a burst of frames, all due now, faster than it can display them */
    *id = guest_last + 1;
    int64_t w = host_wake + (render_period > period ? render_period : period);
    if (w < now) w = now;
    if (c->last_wake && w < c->last_wake + period) w = c->last_wake + period;
    *wake = w, *display = host_display + (w - host_wake);
  } else {
    /* no new host frame: the next local one, a period after the last, never in the past by more than a frame */
    *id = guest_last + 1;
    int64_t w = c->last_wake ? c->last_wake + period : now;
    if (w < now - period) w = now;
    *wake = w, *display = w + 2 * period;
  }
  if (*id <= guest_last) *id = guest_last + 1;
  if (*wake > now + 2 * period) { /* never sleep on a timing far ahead */
    *display -= *wake - now;
    *wake = now;
  }
  c->last_wake = *wake;
  return (fresh ? WMTR_VR_FRAME_FROM_PACER : 0) | (live ? WMTR_VR_FRAME_PACER_LIVE : 0);
}

static void
fill_view(const struct vrl_state *st, float fov[2][4], float *ipd) {
  memcpy(fov, st->fov, sizeof st->fov);
  *ipd = st->ipd_m;
}

static void
build_frame_rep_locked(struct wmtr_vr *vr, int connected, const struct vrl_state *st, uint64_t last, int64_t now,
                       struct svr_frame_rep *r) {
  float hz = vr && vr->timing.refresh_hz > 0 ? vr->timing.refresh_hz : st && st->refresh_hz > 0 ? st->refresh_hz : 90.0f;
  int64_t period = (int64_t)(1e9f / hz);
  int64_t render_period = vr && vr->timing.render_divisor > 1 ? period * vr->timing.render_divisor : period;
  uint64_t f;
  int64_t wake, disp;
  if (vr) {
    uint64_t hid = vr->timing.frame_id;
    int64_t hw = vr->timing.wake_up;
    int64_t win = 4 * period > WMTR_VR_PACER_LIVE_NS ? 4 * period : WMTR_VR_PACER_LIVE_NS;
    int live = hid && hw > now - win;
    int fresh = hid && hid != vr->cadence.host_last && hw > now - 4 * period;
    if (live && !fresh && vr->poll_valid && vr->poll_guest == last && vr->poll_host == hid) {
      /* Repeated poll while awaiting the live pacer's next frame: do NOT push c->last_wake out by another period. */
      f = vr->poll_id;
      wake = vr->poll_wake > now ? vr->poll_wake : now;
      disp = vr->poll_disp + (wake - vr->poll_wake);
      r->flags = SVR_FRAME_PACER_LIVE;
    } else {
      r->flags = wmtr_vr_frame_cadence(&vr->cadence, hid, hw, vr->timing.predicted_display, last, now,
                                       period, render_period, &f, &wake, &disp);
      if ((r->flags & WMTR_VR_FRAME_PACER_LIVE) && !(r->flags & WMTR_VR_FRAME_FROM_PACER)) {
        vr->poll_valid = 1;
        vr->poll_guest = last;
        vr->poll_host = hid;
        vr->poll_id = f;
        vr->poll_wake = wake;
        vr->poll_disp = disp;
      } else {
        vr->poll_valid = 0;
      }
    }
  } else {
    struct wmtr_vr_cadence none = {0};
    r->flags = wmtr_vr_frame_cadence(&none, 0, 0, 0, last, now, period, render_period, &f, &wake, &disp);
  }
  r->frame_id = f; r->host_now = now; r->wake_up = wake; r->predicted_display = disp;
  r->refresh_hz = hz;
  r->connected = connected;
  if (st) r->profile = st->profile, fill_view(st, r->fov, &r->ipd_m);
  if (vr && vr->poses.time) {
    memcpy(r->pose, vr->poses.pose, sizeof r->pose);
    r->pose_time = vr->poses.time;
  } else {
    r->pose_time = disp;
  }
  if (vr && vr->input.time) {
    memcpy(r->input, vr->input.value, sizeof r->input);
    if (vr->input.profile) r->profile = vr->input.profile;
  }
}

static int
query_locked(struct wmtr_vr *vr, void *buf, uint32_t size) {
  struct svr_hdr *q = buf;
  if (size < sizeof *q || q->size > size) return STATUS_INVALID_PARAMETER;
  if (vr) {
    drain_releases(vr);
    atomic_fetch_add(&vr->queries, 1);
  }
  const struct vrl_state *st = vr ? &vr->state : NULL;
  int connected = st && st->connected;
  switch (q->op) {
  case SVR_HELLO: {
    if (q->size != sizeof(struct svr_hello_req) || size < sizeof(struct svr_hello_rep)) return STATUS_INVALID_PARAMETER;
    struct svr_hello_rep r = {.h = {SVR_HELLO, sizeof r}};
    r.version = SVR_VERSION;
    r.connected = connected;
    r.flags = vr ? SVR_HELLO_CAP_WAIT_FRAME : 0u;
    if (st) {
      r.eye_width = st->eye_width, r.eye_height = st->eye_height, r.refresh_hz = st->refresh_hz, r.profile = st->profile;
      fill_view(st, r.fov, &r.ipd_m);
      memcpy(r.name, st->name, sizeof r.name);
      r.name[sizeof r.name - 1] = 0;
    }
    memcpy(buf, &r, sizeof r);
    return STATUS_SUCCESS;
  }
  case SVR_FRAME: {
    if (q->size != sizeof(struct svr_frame_req) || size < sizeof(struct svr_frame_rep)) return STATUS_INVALID_PARAMETER;
    uint64_t last = ((struct svr_frame_req *)buf)->last_frame_id;
    struct svr_frame_rep r = {.h = {SVR_FRAME, sizeof r}};
    build_frame_rep_locked(vr, connected, st, last, now_ns(), &r);
    memcpy(buf, &r, sizeof r);
    return STATUS_SUCCESS;
  }
  case SVR_WAIT_FRAME: {
    if (q->size != sizeof(struct svr_wait_frame_req) || size < sizeof(struct svr_frame_rep)) return STATUS_INVALID_PARAMETER;
    const struct svr_wait_frame_req *wr = buf;
    uint64_t last = wr->last_frame_id;
    uint64_t timeout_ns = wr->timeout_ns;
    if (timeout_ns > 150000000ull) timeout_ns = 150000000ull;
    int64_t now = now_ns();
    if (vr && timeout_ns > 0 && !vr->stopping && !atomic_load(&vr->quit) && connected) {
      int64_t deadline = now + (int64_t)timeout_ns;
      for (;;) {
        float hz = vr->timing.refresh_hz > 0 ? vr->timing.refresh_hz : st && st->refresh_hz > 0 ? st->refresh_hz : 90.0f;
        int64_t period = (int64_t)(1e9f / hz);
        uint64_t hid = vr->timing.frame_id;
        int64_t hw = vr->timing.wake_up;
        int64_t win = 4 * period > WMTR_VR_PACER_LIVE_NS ? 4 * period : WMTR_VR_PACER_LIVE_NS;
        int live = hid && hw > now - win;
        int fresh = hid && hid != vr->cadence.host_last && hw > now - 4 * period;
        if (fresh || !live) break;
        int64_t rem = deadline - now;
        if (rem <= 0) break;
        struct timespec ts = {(time_t)(rem / 1000000000ll), (long)(rem % 1000000000ll)};
        pthread_cond_timedwait_relative_np(&vr->timing_cond, &vr->lock, &ts);
        now = now_ns();
        connected = vr->state.connected != 0;
        st = connected ? &vr->state : NULL;
        if (vr->stopping || atomic_load(&vr->quit) || !connected) break;
      }
    }
    struct svr_frame_rep r = {.h = {SVR_FRAME, sizeof r}};
    build_frame_rep_locked(vr, connected, st, last, now, &r);
    if (!connected || vr->stopping || atomic_load(&vr->quit)) r.flags &= ~SVR_FRAME_PACER_LIVE;
    memcpy(buf, &r, sizeof r);
    return STATUS_SUCCESS;
  }
  case SVR_HAPTIC: {
    if (q->size != sizeof(struct svr_haptic_req) || size < sizeof(struct svr_ack)) return STATUS_INVALID_PARAMETER;
    const struct svr_haptic_req *h = buf;
    struct vrl_haptics p = {{VRL_HAPTICS, sizeof p}, h->hand, h->duration_s, h->frequency, h->amplitude};
    int ok = vr && connected && send_packet(vr, &p, sizeof p);
    if (ok) atomic_fetch_add(&vr->haptics, 1);
    struct svr_ack a = {{SVR_HAPTIC, sizeof a}, ok ? 0 : -107 /* ENOTCONN */, 0};
    memcpy(buf, &a, sizeof a);
    return STATUS_SUCCESS;
  }
  default:
    return STATUS_INVALID_PARAMETER;
  }
}

int
wmtr_vr_query(struct wmtr_vr *vr, void *buf, uint32_t size) {
  if (!vr) return query_locked(NULL, buf, size);
  /* The host answers VRL_HELLO with its state (headset connected, eye size). A runtime that starts with the link
   * (VR_Init right after the process attached: Proton's steam.exe, a relaunched game) would read "no headset,
   * 0x0" before that state arrives, or for good when the host's answer was lost (it is sent without waiting, and a
   * link socket left full by the previous link drops it): its hello waits for the state and asks the host again. */
  if (size >= sizeof(struct svr_hdr) && ((struct svr_hdr *)buf)->op == SVR_HELLO && !atomic_load(&vr->have_state)) {
    pthread_mutex_lock(&vr->lock);
    int64_t start = now_ns(), asked = start;
    int wait = !vr->state_wait_ns || start - vr->state_wait_ns > VR_STATE_WAIT_AGAIN_NS;
    if (wait) vr->state_wait_ns = start;
    pthread_mutex_unlock(&vr->lock);
    while (wait && !atomic_load(&vr->have_state) && now_ns() - start < VR_STATE_WAIT_NS) {
      drain_releases(vr);
      if (atomic_load(&vr->have_state)) break;
      usleep(1000);
      if (now_ns() - asked > VR_STATE_ASK_NS) {
        struct vrl_hello hello = {{VRL_HELLO, sizeof hello}, VRL_VERSION, (uint32_t)getpid(),
                                  VRL_CAP_SHARED_EVENT | VRL_CAP_DIRECT_IOSURFACE, 0};
        send_packet(vr, &hello, sizeof hello);
        asked = now_ns();
      }
    }
  }
  pthread_mutex_lock(&vr->lock);
  int r = query_locked(vr, buf, size);
  pthread_mutex_unlock(&vr->lock);
  return r;
}

void
wmtr_vr_note_signal(struct wmtr_vr *vr, uint64_t event, uint64_t value) {
  if (!vr) return;
  int64_t t = now_ns();
  os_unfair_lock_lock(&vr->sig_lock);
  vr->sig[vr->sig_n++ % VR_SIGNALS] = (struct vr_signal){event, value, t};
  os_unfair_lock_unlock(&vr->sig_lock);
}

/* when the executor encoded the signal that takes `event` to `value` (the first one at or past it); 0 = not seen */
static int64_t
signal_time(struct wmtr_vr *vr, uint64_t event, uint64_t value) {
  int64_t t = 0;
  uint64_t best = UINT64_MAX;
  os_unfair_lock_lock(&vr->sig_lock);
  for (int i = 0; i < VR_SIGNALS; i++)
    if (vr->sig[i].event == event && vr->sig[i].value >= value && vr->sig[i].value < best) best = vr->sig[i].value, t = vr->sig[i].t;
  os_unfair_lock_unlock(&vr->sig_lock);
  return t;
}

/* One frame's stages from its submit to the completion handler of its copy. The copy's command buffer waits for
 * the guest's event, so its GPU start is the end of the guest's rendering. */
static void
stage_account(struct wmtr_vr *vr, int64_t t_submit, int64_t t_signal, id<MTLCommandBuffer> cb, int64_t t_done) {
  int64_t gs = (int64_t)(cb.GPUStartTime * 1e9), ge = (int64_t)(cb.GPUEndTime * 1e9);
  if (gs < t_submit || gs > t_done) gs = t_done; /* no GPU times: the whole wait counts as the guest's */
  if (ge < gs || ge > t_done) ge = gs;
  if (t_signal < t_submit || t_signal > gs) t_signal = t_submit; /* encoded before the submit, or not seen */
  atomic_fetch_add_explicit(&vr->stage_ns[WMTR_VR_STAGE_ENCODE], (uint64_t)(t_signal - t_submit), memory_order_relaxed);
  atomic_fetch_add_explicit(&vr->stage_ns[WMTR_VR_STAGE_RENDER], (uint64_t)(gs - t_signal), memory_order_relaxed);
  atomic_fetch_add_explicit(&vr->stage_ns[WMTR_VR_STAGE_COPY], (uint64_t)(ge - gs), memory_order_relaxed);
  atomic_fetch_add_explicit(&vr->stage_ns[WMTR_VR_STAGE_NOTIFY], (uint64_t)(t_done - ge), memory_order_relaxed);
  atomic_fetch_add_explicit(&vr->stage_frames, 1, memory_order_relaxed);
}

static void
extract_signal_events(const struct WMTVRSubmitInfo *info, id<MTLSharedEvent> out_ev[2], uint64_t out_val[2]) {
  out_ev[0] = out_ev[1] = nil;
  out_val[0] = out_val[1] = 0;
  if (!info) return;
  id<MTLSharedEvent> e0 = (id<MTLSharedEvent>)(uintptr_t)info->signal_event[0];
  uint64_t v0 = info->signal_value[0];
  id<MTLSharedEvent> e1 = (id<MTLSharedEvent>)(uintptr_t)info->signal_event[1];
  uint64_t v1 = info->signal_value[1];
  if (!e0 || !v0) { e0 = nil; v0 = 0; }
  if (!e1 || !v1) { e1 = nil; v1 = 0; }
  if (e0 && e0 == e1) {
    out_ev[0] = e0;
    out_val[0] = v0 > v1 ? v0 : v1;
    return;
  }
  if (e0) { out_ev[0] = e0; out_val[0] = v0; }
  if (e1) { out_ev[1] = e1; out_val[1] = v1; }
}

/* Schedule non-error deferred / drop / SIGNAL_ONLY signals on FIFO vr->queue so GPU writes to
 * MTLSharedEvent stay strictly ordered with adjacent blits AND wait_ev without CPU-vs-GPU TOCTOU races. */
static void
enqueue_signal_or_cpu(struct wmtr_vr *vr, id<MTLSharedEvent> wait_ev, uint64_t wait_val,
                      id<MTLSharedEvent> sig_ev[2], uint64_t sig_val[2]) {
  if (!sig_ev[0] && !sig_ev[1]) return;
  if (vr && vr->queue) {
    id<MTLCommandBuffer> cb = [vr->queue commandBuffer];
    struct vr_active_blit *blit = cb ? calloc(1, sizeof *blit) : NULL;
    if (cb && blit) {
      if (wait_ev && wait_val) [cb encodeWaitForEvent:wait_ev value:wait_val];
      for (int e = 0; e < 2; e++) {
        if (sig_ev[e] && sig_val[e]) {
          blit->ev[e] = [sig_ev[e] retain];
          blit->val[e] = sig_val[e];
          [cb encodeSignalEvent:sig_ev[e] value:sig_val[e]];
        }
      }
      struct vr_gate *gate = gate_ref(vr->gate);
      os_unfair_lock_lock(&gate->lock);
      uint64_t blit_seq = blit->seq = ++vr->blit_seq;
      if (vr->blits_tail) vr->blits_tail->next = blit;
      else vr->blits_head = blit;
      vr->blits_tail = blit;
      atomic_fetch_add(&vr->inflight, 1);
      os_unfair_lock_unlock(&gate->lock);
      [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        id<MTLSharedEvent> ev[2] = {nil, nil};
        uint64_t val[2] = {0, 0};
        BOOL failed = (done.status != MTLCommandBufferStatusCompleted);
        os_unfair_lock_lock(&gate->lock);
        struct wmtr_vr *v = gate->vr;
        if (!v) {
          os_unfair_lock_unlock(&gate->lock);
          gate_unref(gate);
          return;
        }
        struct vr_active_blit *prev = NULL, *cur = v->blits_head;
        while (cur && cur->seq != blit_seq) { prev = cur; cur = cur->next; }
        if (cur) {
          if (prev) prev->next = cur->next;
          else v->blits_head = cur->next;
          if (v->blits_tail == cur) v->blits_tail = prev;
          for (int e = 0; e < 2; e++) {
            ev[e] = cur->ev[e];
            val[e] = cur->val[e];
          }
          free(cur);
        }
        os_unfair_lock_unlock(&gate->lock);
        for (int e = 0; e < 2; e++) {
          if (ev[e]) {
            if (failed) signal_cpu_event(gate, ev[e], val[e]);
            [ev[e] release];
          }
        }
        os_unfair_lock_lock(&gate->lock);
        if (gate->vr) atomic_fetch_sub(&gate->vr->inflight, 1);
        os_unfair_lock_unlock(&gate->lock);
        gate_unref(gate);
      }];
      if (vr->last_cb != cb) { [vr->last_cb release]; vr->last_cb = [cb retain]; }
      [cb commit];
      return;
    }
    free(blit);
  }
  if (vr && vr->last_cb && [vr->last_cb respondsToSelector:@selector(waitUntilCompleted)] &&
      vr->last_cb.status < MTLCommandBufferStatusCompleted) {
    [vr->last_cb waitUntilCompleted];
  }
  struct vr_gate *gate = vr ? vr->gate : NULL;
  for (int e = 0; e < 2; e++) {
    if (sig_ev[e] && sig_val[e]) {
      [sig_ev[e] retain];
      signal_cpu_event(gate, sig_ev[e], sig_val[e]);
      [sig_ev[e] release];
    }
  }
}

static void
release_direct_pending(struct wmtr_vr *vr, int const img[2], int clear_busy) {
  pthread_mutex_lock(&vr->lock);
  for (int e = 0; e < 2; e++) {
    if (img[e] >= 0) {
      struct vr_direct_swapchain *ds = &vr->direct_sc[e];
      if (ds->sig_ev[img[e]]) {
        [ds->sig_ev[img[e]] release];
        ds->sig_ev[img[e]] = nil;
        ds->sig_val[img[e]] = 0;
      }
      if (clear_busy) {
        atomic_store(&ds->busy_frame_id[img[e]], 0);
        atomic_store(&ds->busy_since_ns[img[e]], 0);
        atomic_store(&ds->busy[img[e]], 0);
      }
    }
  }
  pthread_mutex_unlock(&vr->lock);
}

static int
try_direct_submit_locked(struct wmtr_vr *vr, const struct WMTVRSubmitInfo *info, int64_t t_submit,
                         id<MTLTexture> const src[2], uint32_t const rx[2], uint32_t const ry[2],
                         uint32_t const rw[2], uint32_t const rh[2],
                         id<MTLSharedEvent> wait_ev, uint64_t wait_val,
                         id<MTLSharedEvent> sig_ev[2], uint64_t sig_val[2], int *out_rc) {
  if (!(atomic_load(&vr->host_caps) & VRL_CAP_DIRECT_IOSURFACE)) return 0;
  SEL ios_sel = @selector(iosurface);
  IOSurfaceRef surf[2] = {NULL, NULL};
  uint32_t tex_w[2] = {0, 0}, tex_h[2] = {0, 0}, fmt[2] = {0, 0}, flags[2] = {0, 0};
  for (int e = 0; e < 2; e++) {
    if (src[e].arrayLength != 1 || info->eye[e].slice != 0) return 0;
    if (![src[e] respondsToSelector:ios_sel]) return 0;
    surf[e] = [src[e] iosurface];
    if (!surf[e]) return 0;
    uint32_t fourcc = 0, bpe = 0;
    fmt[e] = (uint32_t)src[e].pixelFormat;
    if (!format_info(fmt[e], &fourcc, &bpe)) return 0;
    tex_w[e] = (uint32_t)src[e].width;
    tex_h[e] = (uint32_t)src[e].height;
    flags[e] = (info->eye[e].flags & WMTVR_EYE_SRGB) || fmt[e] == MTLPixelFormatRGBA8Unorm_sRGB ||
                       fmt[e] == MTLPixelFormatBGRA8Unorm_sRGB
                   ? VRL_SWAPCHAIN_SRGB : 0;
  }

  /* Pre-check BOTH eyes before mutating either direct_sc[0] or direct_sc[1]. */
  int img[2] = {-1, -1};
  int need_reset[2] = {0, 0};
  int need_export[2] = {0, 0};
  IOSurfaceID sids[2] = {IOSurfaceGetID(surf[0]), IOSurfaceGetID(surf[1])};
  for (int e = 0; e < 2; e++) {
    struct vr_direct_swapchain *ds = &vr->direct_sc[e];
    uint32_t cur_id = atomic_load(&ds->id);
    if (!cur_id || ds->tex_w != tex_w[e] || ds->tex_h != tex_h[e] || ds->format != fmt[e] || ds->flags != flags[e]) {
      need_reset[e] = 1;
    } else {
      for (uint32_t i = 0; i < ds->count; i++) {
        if (ds->ios_id[i] == sids[e]) { img[e] = (int)i; break; }
      }
      if (img[e] < 0 && ds->count >= VRL_MAX_IMAGES)
        return 0; /* caller rotates >4 surfaces: fall back to Copy #2 without mutating either eye */
    }
  }

  for (int e = 0; e < 2; e++) {
    struct vr_direct_swapchain *ds = &vr->direct_sc[e];
    if (need_reset[e]) {
      direct_swapchain_reset(ds, &vr->lock, vr->gate);
      pthread_mutex_lock(&vr->lock);
      vr->generation++;
      uint32_t cur_id = (uint32_t)e + 1 + 2 * vr->generation;
      atomic_store(&ds->id, cur_id);
      ds->tex_w = tex_w[e]; ds->tex_h = tex_h[e]; ds->format = fmt[e]; ds->flags = flags[e];
      pthread_mutex_unlock(&vr->lock);
    }
    if (img[e] < 0) {
      pthread_mutex_lock(&vr->lock);
      uint32_t idx = ds->count++;
      ds->ios_id[idx] = sids[e];
      ds->surface[idx] = (IOSurfaceRef)CFRetain(surf[e]);
      atomic_store(&ds->busy_frame_id[idx], 0);
      atomic_store(&ds->busy_since_ns[idx], 0);
      atomic_store(&ds->busy[idx], 0);
      pthread_mutex_unlock(&vr->lock);
      img[e] = (int)idx;
      need_export[e] = 1;
    }
  }

  for (int e = 0; e < 2; e++) {
    if (need_export[e]) {
      struct vr_direct_swapchain *ds = &vr->direct_sc[e];
      if (!send_mach_swapchain(vr, atomic_load(&ds->id), ds->surface, ds->count, ds->tex_w, ds->tex_h, ds->format, ds->flags)) {
        direct_swapchain_reset(&vr->direct_sc[0], &vr->lock, vr->gate);
        direct_swapchain_reset(&vr->direct_sc[1], &vr->lock, vr->gate);
        atomic_fetch_add(&vr->errors, 1);
        enqueue_signal_or_cpu(vr, wait_ev, wait_val, sig_ev, sig_val);
        *out_rc = STATUS_UNSUCCESSFUL;
        return 1;
      }
    }
  }

  pthread_mutex_lock(&vr->lock);
  int64_t direct_host_id = (int64_t)info->frame_id - vr->cadence.offset;
  pthread_mutex_unlock(&vr->lock);
  uint64_t submit_frame_id = direct_host_id > 0 ? (uint64_t)direct_host_id : info->frame_id;

  int claimed[2] = {-1, -1};
  for (int attempt = 0; attempt < 2; attempt++) {
    for (int e = 0; e < 2; e++) {
      int expect = 0;
      if (atomic_compare_exchange_strong(&vr->direct_sc[e].busy[img[e]], &expect, 1)) {
        atomic_store(&vr->direct_sc[e].busy_frame_id[img[e]], submit_frame_id);
        atomic_store(&vr->direct_sc[e].busy_since_ns[img[e]], t_submit);
        claimed[e] = img[e];
      }
    }
    if (claimed[0] >= 0 && claimed[1] >= 0) break;
    for (int e = 0; e < 2; e++) {
      if (claimed[e] >= 0) {
        atomic_store(&vr->direct_sc[e].busy_frame_id[claimed[e]], 0);
        atomic_store(&vr->direct_sc[e].busy_since_ns[claimed[e]], 0);
        atomic_store(&vr->direct_sc[e].busy[claimed[e]], 0);
      }
      claimed[e] = -1;
    }
    if (attempt == 0) drain_releases(vr);
  }
  if (claimed[0] < 0 || claimed[1] < 0) {
    atomic_fetch_add(&vr->dropped, 1);
    enqueue_signal_or_cpu(vr, wait_ev, wait_val, sig_ev, sig_val);
    *out_rc = STATUS_SUCCESS;
    return 1;
  }

  struct vrl_submit p;
  memset(&p, 0, sizeof p);
  p.h.type = VRL_SUBMIT;
  p.h.size = sizeof p;
  pthread_mutex_lock(&vr->lock);
  for (int e = 0; e < 2; e++) {
    if (sig_ev[e] && sig_val[e]) {
      struct vr_direct_swapchain *ds = &vr->direct_sc[e];
      if (ds->sig_ev[img[e]]) [ds->sig_ev[img[e]] release];
      ds->sig_ev[img[e]] = [sig_ev[e] retain];
      ds->sig_val[img[e]] = sig_val[e];
    }
  }
  pthread_mutex_unlock(&vr->lock);

  p.frame_id = submit_frame_id;
  p.display_time = (int64_t)info->display_time;
  p.app_submit_time = t_submit;
  for (int e = 0; e < 2; e++) {
    p.eye[e] = (struct vrl_eye){atomic_load(&vr->direct_sc[e].id), (uint32_t)img[e], rx[e], ry[e], rw[e], rh[e],
                                (info->eye[e].flags & WMTVR_EYE_FLIP_Y) ? VRL_EYE_FLIP_Y : 0, 0};
  }
  memcpy(p.pose, info->pose, sizeof p.pose);
  memcpy(p.fov, info->fov, sizeof p.fov);

  p.wait_event_id = wait_ev && wait_val ? export_shared_event_locked(vr, wait_ev) : 0;
  p.wait_value = p.wait_event_id ? wait_val : 0;
  for (int e = 0; e < 2; e++) {
    if (sig_ev[e] && sig_val[e]) {
      p.signal_event_id[e] = export_shared_event_locked(vr, sig_ev[e]);
      p.signal_value[e] = p.signal_event_id[e] ? sig_val[e] : 0;
    }
  }

  if (!wait_ev || !wait_val || p.wait_event_id != 0) {
    p.ready_time = p.wait_event_id ? 0 : now_ns();
    int send_err = 0;
    ssize_t r = vr_send_dgram(vr, &p, sizeof p, MSG_DONTWAIT, &send_err);
    if (r == (ssize_t)sizeof p) {
      atomic_fetch_add(&vr->sent, 1);
    } else {
      if (r < 0 && (send_err == EAGAIN || send_err == ENOBUFS)) atomic_fetch_add(&vr->dropped, 1);
      else atomic_fetch_add(&vr->errors, 1);
      release_direct_pending(vr, img, 1);
      enqueue_signal_or_cpu(vr, wait_ev, wait_val, sig_ev, sig_val);
    }
    *out_rc = STATUS_SUCCESS;
    return 1;
  }

  /* Mach event export unavailable: wait asynchronously on listener before sending VRL_SUBMIT. */
  if (!vr->listener) {
    vr->listener_queue = dispatch_queue_create("com.steamac.wmtr.vr.ev", DISPATCH_QUEUE_SERIAL);
    vr->listener = [[MTLSharedEventListener alloc] initWithDispatchQueue:vr->listener_queue];
  }
  struct vr_gate *gate = gate_ref(vr->gate);
  atomic_fetch_add(&vr->inflight, 1);
  [wait_ev notifyListener:vr->listener atValue:wait_val block:^(id<MTLSharedEvent> ev, uint64_t val) {
    (void)ev; (void)val;
    struct vrl_submit q = p;
    q.ready_time = now_ns();
    id<MTLSharedEvent> fail_ev[2] = {nil, nil};
    uint64_t fail_val[2] = {0, 0};
    os_unfair_lock_lock(&gate->lock);
    struct wmtr_vr *v = gate->vr;
    if (v) atomic_fetch_add(&gate->cb_active, 1);
    os_unfair_lock_unlock(&gate->lock);
    if (v) {
      pthread_mutex_lock(&v->lock);
      int valid_sc = (atomic_load(&v->direct_sc[0].id) == q.eye[0].swapchain &&
                      atomic_load(&v->direct_sc[1].id) == q.eye[1].swapchain);
      pthread_mutex_unlock(&v->lock);
      if (valid_sc) {
        int send_err = 0;
        ssize_t r = vr_send_dgram(v, &q, sizeof q, MSG_DONTWAIT, &send_err);
        if (r == (ssize_t)sizeof q) {
          atomic_fetch_add(&v->sent, 1);
        } else {
          if (r < 0 && (send_err == EAGAIN || send_err == ENOBUFS)) atomic_fetch_add(&v->dropped, 1);
          else atomic_fetch_add(&v->errors, 1);
          pthread_mutex_lock(&v->lock);
          for (int e = 0; e < 2; e++) {
            if (atomic_load(&v->direct_sc[e].id) == q.eye[e].swapchain && q.eye[e].image < VRL_MAX_IMAGES &&
                atomic_load(&v->direct_sc[e].busy_frame_id[q.eye[e].image]) == q.frame_id) {
              fail_ev[e] = v->direct_sc[e].sig_ev[q.eye[e].image];
              fail_val[e] = v->direct_sc[e].sig_val[q.eye[e].image];
              v->direct_sc[e].sig_ev[q.eye[e].image] = nil;
              v->direct_sc[e].sig_val[q.eye[e].image] = 0;
              atomic_store(&v->direct_sc[e].busy_frame_id[q.eye[e].image], 0);
              atomic_store(&v->direct_sc[e].busy_since_ns[q.eye[e].image], 0);
              atomic_store(&v->direct_sc[e].busy[q.eye[e].image], 0);
            }
          }
          pthread_mutex_unlock(&v->lock);
        }
      }
      atomic_fetch_sub(&v->inflight, 1);
      atomic_fetch_sub(&gate->cb_active, 1);
    }
    for (int e = 0; e < 2; e++) {
      if (fail_ev[e]) {
        signal_cpu_event(gate, fail_ev[e], fail_val[e]);
        [fail_ev[e] release];
      }
    }
    gate_unref(gate);
  }];
  *out_rc = STATUS_SUCCESS;
  return 1;
}

int
wmtr_vr_submit(struct wmtr_vr *vr, const struct WMTVRSubmitInfo *info) {
  id<MTLSharedEvent> sig_ev[2];
  uint64_t sig_val[2];
  extract_signal_events(info, sig_ev, sig_val);
  id<MTLSharedEvent> wait_ev = info && info->wait_event && info->wait_value
                                   ? (id<MTLSharedEvent>)(uintptr_t)info->wait_event
                                   : nil;
  uint64_t wait_val = wait_ev ? info->wait_value : 0;

  if (!vr) {
    enqueue_signal_or_cpu(NULL, wait_ev, wait_val, sig_ev, sig_val);
    return STATUS_NOT_SUPPORTED;
  }
  if (!info) {
    atomic_fetch_add(&vr->errors, 1);
    return STATUS_INVALID_PARAMETER;
  }
  int64_t t_submit = now_ns();
  atomic_fetch_add(&vr->submits, 1);
  pthread_mutex_lock(&vr->submit_lock);
  if (info->flags & WMTVR_SUBMIT_SIGNAL_ONLY) {
    enqueue_signal_or_cpu(vr, wait_ev, wait_val, sig_ev, sig_val);
    pthread_mutex_unlock(&vr->submit_lock);
    return STATUS_SUCCESS;
  }

  id<MTLTexture> src[2];
  uint32_t rx[2], ry[2], rw[2], rh[2];
  for (int e = 0; e < 2; e++) {
    const struct WMTVREye *in = &info->eye[e];
    src[e] = (id<MTLTexture>)in->texture;
    if (!src[e] || src[e].sampleCount != 1 || in->slice >= src[e].arrayLength) {
      atomic_fetch_add(&vr->errors, 1); vr_log(vr, "bad eye texture");
      enqueue_signal_or_cpu(vr, wait_ev, wait_val, sig_ev, sig_val);
      pthread_mutex_unlock(&vr->submit_lock);
      return STATUS_INVALID_PARAMETER;
    }
    uint32_t tw = (uint32_t)src[e].width, th = (uint32_t)src[e].height;
    rx[e] = in->x; ry[e] = in->y;
    if (rx[e] >= tw || ry[e] >= th) {
      atomic_fetch_add(&vr->errors, 1); vr_log(vr, "eye rect origin out of bounds");
      enqueue_signal_or_cpu(vr, wait_ev, wait_val, sig_ev, sig_val);
      pthread_mutex_unlock(&vr->submit_lock);
      return STATUS_INVALID_PARAMETER;
    }
    rw[e] = in->w ? in->w : tw - rx[e];
    rh[e] = in->h ? in->h : th - ry[e];
    if (!rw[e] || !rh[e] || (uint64_t)rx[e] + rw[e] > tw || (uint64_t)ry[e] + rh[e] > th) {
      atomic_fetch_add(&vr->errors, 1); vr_log(vr, "eye rect out of bounds");
      enqueue_signal_or_cpu(vr, wait_ev, wait_val, sig_ev, sig_val);
      pthread_mutex_unlock(&vr->submit_lock);
      return STATUS_INVALID_PARAMETER;
    }
    if (!vr->device) { vr->device = [src[e].device retain]; vr->queue = [vr->device newCommandQueue]; }
  }
  atomic_store_explicit(&vr->last_submit_ns, t_submit, memory_order_release);

  int direct_rc = STATUS_SUCCESS;
  if (try_direct_submit_locked(vr, info, t_submit, src, rx, ry, rw, rh, wait_ev, wait_val, sig_ev, sig_val, &direct_rc)) {
    pthread_mutex_unlock(&vr->submit_lock);
    return direct_rc;
  }

  for (int e = 0; e < 2; e++) {
    const struct WMTVREye *in = &info->eye[e];
    uint32_t fmt = (uint32_t)src[e].pixelFormat;
    uint32_t flags = (in->flags & WMTVR_EYE_SRGB) || fmt == MTLPixelFormatRGBA8Unorm_sRGB || fmt == MTLPixelFormatBGRA8Unorm_sRGB
                         ? VRL_SWAPCHAIN_SRGB : 0;
    struct vr_swapchain *s = &vr->sc[e];
    if (!atomic_load(&s->id) || s->width != rw[e] || s->height != rh[e] || s->format != fmt || s->flags != flags) {
      if (!swapchain_make(vr, e, rw[e], rh[e], fmt, flags)) {
        atomic_fetch_add(&vr->errors, 1);
        enqueue_signal_or_cpu(vr, wait_ev, wait_val, sig_ev, sig_val);
        pthread_mutex_unlock(&vr->submit_lock);
        return STATUS_UNSUCCESSFUL;
      }
    }
  }

  pthread_mutex_lock(&vr->lock);
  int64_t host_id = (int64_t)info->frame_id - vr->cadence.offset;
  pthread_mutex_unlock(&vr->lock);
  uint64_t submit_frame_id = host_id > 0 ? (uint64_t)host_id : info->frame_id;

  int img[2] = {-1, -1};
  for (int attempt = 0; attempt < 2; attempt++) {
    for (int e = 0; e < 2; e++) {
      img[e] = -1;
      for (int i = 0; i < VR_IMAGES && img[e] < 0; i++) {
        int expect = 0;
        if (atomic_compare_exchange_strong(&vr->sc[e].busy[i], &expect, 1)) {
          atomic_store(&vr->sc[e].busy_frame_id[i], submit_frame_id);
          atomic_store(&vr->sc[e].busy_since_ns[i], t_submit);
          img[e] = i;
        }
      }
    }
    if (img[0] >= 0 && img[1] >= 0) break;
    for (int e = 0; e < 2; e++) {
      if (img[e] >= 0) {
        atomic_store(&vr->sc[e].busy_frame_id[img[e]], 0);
        atomic_store(&vr->sc[e].busy_since_ns[img[e]], 0);
        atomic_store(&vr->sc[e].busy[img[e]], 0);
      }
      img[e] = -1;
    }
    if (attempt == 0) drain_releases(vr);
  }
  if (img[0] < 0 || img[1] < 0) {
    atomic_fetch_add(&vr->dropped, 1);
    enqueue_signal_or_cpu(vr, wait_ev, wait_val, sig_ev, sig_val);
    pthread_mutex_unlock(&vr->submit_lock);
    return STATUS_SUCCESS;
  }

  struct vrl_submit p;
  memset(&p, 0, sizeof p);
  p.h.type = VRL_SUBMIT; p.h.size = sizeof p;
  p.frame_id = submit_frame_id;
  p.display_time = (int64_t)info->display_time;
  p.app_submit_time = t_submit;
  memcpy(p.pose, info->pose, sizeof p.pose);
  memcpy(p.fov, info->fov, sizeof p.fov);

  id<MTLCommandBuffer> cb = [vr->queue commandBuffer];
  if (!cb) {
    for (int e = 0; e < 2; e++) {
      atomic_store(&vr->sc[e].busy_frame_id[img[e]], 0);
      atomic_store(&vr->sc[e].busy_since_ns[img[e]], 0);
      atomic_store(&vr->sc[e].busy[img[e]], 0);
    }
    atomic_fetch_add(&vr->errors, 1);
    enqueue_signal_or_cpu(vr, wait_ev, wait_val, sig_ev, sig_val);
    pthread_mutex_unlock(&vr->submit_lock);
    return STATUS_UNSUCCESSFUL;
  }
  if (wait_ev && wait_val) [cb encodeWaitForEvent:wait_ev value:wait_val];
  id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
  if (!be) {
    for (int e = 0; e < 2; e++) {
      atomic_store(&vr->sc[e].busy_frame_id[img[e]], 0);
      atomic_store(&vr->sc[e].busy_since_ns[img[e]], 0);
      atomic_store(&vr->sc[e].busy[img[e]], 0);
    }
    atomic_fetch_add(&vr->errors, 1);
    enqueue_signal_or_cpu(vr, wait_ev, wait_val, sig_ev, sig_val);
    pthread_mutex_unlock(&vr->submit_lock);
    return STATUS_UNSUCCESSFUL;
  }
  for (int e = 0; e < 2; e++) {
    [be copyFromTexture:src[e] sourceSlice:info->eye[e].slice sourceLevel:0 sourceOrigin:MTLOriginMake(rx[e], ry[e], 0)
             sourceSize:MTLSizeMake(rw[e], rh[e], 1) toTexture:vr->sc[e].image[img[e]] destinationSlice:0
       destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    p.eye[e] = (struct vrl_eye){atomic_load(&vr->sc[e].id), (uint32_t)img[e], 0, 0, rw[e], rh[e],
                                (info->eye[e].flags & WMTVR_EYE_FLIP_Y) ? VRL_EYE_FLIP_Y : 0, 0};
  }
  [be endEncoding];

  struct vr_gate *gate = gate_ref(vr->gate);
  struct vr_active_blit *blit = NULL;
  if (sig_ev[0] || sig_ev[1]) {
    os_unfair_lock_lock(&gate->lock);
    blit = blit_alloc_locked(gate);
    os_unfair_lock_unlock(&gate->lock);
    if (!blit) {
      gate_unref(gate);
      for (int e = 0; e < 2; e++) {
        atomic_store(&vr->sc[e].busy_frame_id[img[e]], 0);
        atomic_store(&vr->sc[e].busy_since_ns[img[e]], 0);
        atomic_store(&vr->sc[e].busy[img[e]], 0);
      }
      atomic_fetch_add(&vr->errors, 1);
      enqueue_signal_or_cpu(vr, wait_ev, wait_val, sig_ev, sig_val);
      pthread_mutex_unlock(&vr->submit_lock);
      return STATUS_UNSUCCESSFUL;
    }
    for (int e = 0; e < 2; e++) {
      if (sig_ev[e] && sig_val[e]) {
        blit->ev[e] = [sig_ev[e] retain];
        blit->val[e] = sig_val[e];
        [cb encodeSignalEvent:sig_ev[e] value:sig_val[e]];
      }
    }
  }

  /* When host supports Mach SharedEvents, signal copy_ev and send VRL_SUBMIT eagerly so EyeCompositor
   * waits directly on GPU without Copy #2 completion callback latency. */
  BOOL eager_send = NO;
  id<MTLSharedEvent> eager_copy_ev = nil;
  uint64_t eager_copy_val = 0;
  struct vr_eager_state *es = NULL;
  if ((atomic_load(&vr->host_caps) & VRL_CAP_SHARED_EVENT) && [vr->device respondsToSelector:@selector(newSharedEvent)]) {
    if (!vr->copy_ev) vr->copy_ev = [vr->device newSharedEvent];
    if (vr->copy_ev) vr->copy_ev_id = export_shared_event_locked(vr, vr->copy_ev);
    if (vr->copy_ev && vr->copy_ev_id) {
      eager_copy_val = ++vr->copy_val;
      [cb encodeSignalEvent:vr->copy_ev value:eager_copy_val];
      p.wait_event_id = vr->copy_ev_id;
      p.wait_value = eager_copy_val;
      p.ready_time = 0;
      os_unfair_lock_lock(&gate->lock);
      es = es_alloc_locked(gate);
      os_unfair_lock_unlock(&gate->lock);
      if (es) {
        atomic_init(&es->refs, 2);
        eager_copy_ev = [vr->copy_ev retain];
        eager_send = YES;
      }
    }
  }

  uint64_t blit_seq = 0;
  os_unfair_lock_lock(&gate->lock);
  if (blit) {
    blit->seq = blit_seq = ++vr->blit_seq;
    if (vr->blits_tail) vr->blits_tail->next = blit;
    else vr->blits_head = blit;
    vr->blits_tail = blit;
  }
  atomic_fetch_add(&vr->inflight, 1);
  os_unfair_lock_unlock(&gate->lock);

  uint64_t raw_wait_ev = (uint64_t)(uintptr_t)wait_ev;
  [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
    struct vrl_submit q = p;
    id<MTLSharedEvent> ev[2] = {nil, nil};
    uint64_t val[2] = {0, 0};
    BOOL failed = (done.status != MTLCommandBufferStatusCompleted);
    int need_signal_copy_ev = 0;
    int need_send_q = 0;
    os_unfair_lock_lock(&gate->lock);
    struct wmtr_vr *v = gate->vr;
    if (!v) {
      if (es && atomic_fetch_sub(&es->refs, 1) == 1) es_free_locked(gate, es);
      os_unfair_lock_unlock(&gate->lock);
      gate_unref(gate);
      return;
    }
    if (blit_seq) {
      struct vr_active_blit *prev = NULL, *cur = v->blits_head;
      while (cur && cur->seq != blit_seq) { prev = cur; cur = cur->next; }
      if (cur) {
        if (prev) prev->next = cur->next;
        else v->blits_head = cur->next;
        if (v->blits_tail == cur) v->blits_tail = prev;
        for (int e = 0; e < 2; e++) {
          ev[e] = cur->ev[e];
          val[e] = cur->val[e];
        }
        blit_free_locked(gate, cur);
      }
    }
    if (es) es->cb_done = 1;
    if (failed) {
      atomic_fetch_add(&v->errors, 1);
      if (!eager_send || (es && es->send_done && !es->send_ok)) {
        for (int e = 0; e < 2; e++)
          if (atomic_load(&v->sc[e].id) == q.eye[e].swapchain &&
              atomic_load(&v->sc[e].busy_frame_id[q.eye[e].image]) == q.frame_id) {
            atomic_store(&v->sc[e].busy_frame_id[q.eye[e].image], 0);
            atomic_store(&v->sc[e].busy_since_ns[q.eye[e].image], 0);
            atomic_store(&v->sc[e].busy[q.eye[e].image], 0);
          }
      } else if (eager_send && eager_copy_ev) {
        need_signal_copy_ev = 1;
      }
    } else {
      int64_t t_done = now_ns();
      stage_account(v, q.app_submit_time, raw_wait_ev && wait_val ? signal_time(v, raw_wait_ev, wait_val) : 0, done, t_done);
      if (eager_send) {
        if (es && es->send_done && !es->send_ok) {
          for (int e = 0; e < 2; e++)
            if (atomic_load(&v->sc[e].id) == q.eye[e].swapchain &&
                atomic_load(&v->sc[e].busy_frame_id[q.eye[e].image]) == q.frame_id) {
              atomic_store(&v->sc[e].busy_frame_id[q.eye[e].image], 0);
              atomic_store(&v->sc[e].busy_since_ns[q.eye[e].image], 0);
              atomic_store(&v->sc[e].busy[q.eye[e].image], 0);
            }
        }
      } else {
        q.ready_time = t_done;
        need_send_q = 1;
        atomic_fetch_add(&gate->cb_active, 1);
      }
    }
    if (es && atomic_fetch_sub(&es->refs, 1) == 1) es_free_locked(gate, es);
    if (!need_send_q) atomic_fetch_sub(&v->inflight, 1);
    os_unfair_lock_unlock(&gate->lock);
    if (need_send_q) {
      int send_err = 0;
      ssize_t r = vr_send_dgram(v, &q, sizeof q, MSG_DONTWAIT, &send_err);
      if (r == (ssize_t)sizeof q) {
        atomic_fetch_add(&v->sent, 1);
      } else {
        if (r < 0 && (send_err == EAGAIN || send_err == ENOBUFS)) atomic_fetch_add(&v->dropped, 1);
        else atomic_fetch_add(&v->errors, 1);
        for (int e = 0; e < 2; e++)
          if (atomic_load(&v->sc[e].id) == q.eye[e].swapchain &&
              atomic_load(&v->sc[e].busy_frame_id[q.eye[e].image]) == q.frame_id) {
            atomic_store(&v->sc[e].busy_frame_id[q.eye[e].image], 0);
            atomic_store(&v->sc[e].busy_since_ns[q.eye[e].image], 0);
            atomic_store(&v->sc[e].busy[q.eye[e].image], 0);
          }
      }
      atomic_fetch_sub(&v->inflight, 1);
      atomic_fetch_sub(&gate->cb_active, 1);
    }
    if (need_signal_copy_ev && eager_copy_ev)
      signal_cpu_event(gate, eager_copy_ev, eager_copy_val);
    for (int e = 0; e < 2; e++) {
      if (ev[e]) {
        if (failed) signal_cpu_event(gate, ev[e], val[e]);
        [ev[e] release];
      }
    }
    gate_unref(gate);
  }];
  if (vr->last_cb != cb) { [vr->last_cb release]; vr->last_cb = [cb retain]; }
  [cb commit];
  if (eager_send) {
    int send_err = 0;
    ssize_t r = vr_send_dgram(vr, &p, sizeof p, MSG_DONTWAIT, &send_err);
    int sent_ok = (r == (ssize_t)sizeof p);
    if (sent_ok) {
      atomic_fetch_add(&vr->sent, 1);
    } else {
      if (r < 0 && (send_err == EAGAIN || send_err == ENOBUFS)) atomic_fetch_add(&vr->dropped, 1);
      else atomic_fetch_add(&vr->errors, 1);
    }
    os_unfair_lock_lock(&gate->lock);
    if (es) {
      es->send_done = 1;
      es->send_ok = sent_ok;
      if (!sent_ok && es->cb_done) {
        for (int e = 0; e < 2; e++)
          if (atomic_load(&vr->sc[e].id) == p.eye[e].swapchain &&
              atomic_load(&vr->sc[e].busy_frame_id[img[e]]) == p.frame_id) {
            atomic_store(&vr->sc[e].busy_frame_id[img[e]], 0);
            atomic_store(&vr->sc[e].busy_since_ns[img[e]], 0);
            atomic_store(&vr->sc[e].busy[img[e]], 0);
          }
      }
      if (atomic_fetch_sub(&es->refs, 1) == 1) es_free_locked(gate, es);
    }
    os_unfair_lock_unlock(&gate->lock);
    [eager_copy_ev release];
  }
  pthread_mutex_unlock(&vr->submit_lock);
  return STATUS_SUCCESS;
}

struct wmtr_vr *
wmtr_vr_create(int link_fd, const char *mach_name) {
  if (link_fd < 0 || !mach_name) return NULL;
  struct wmtr_vr *vr = calloc(1, sizeof *vr);
  struct vr_gate *gate = calloc(1, sizeof *gate);
  if (!vr || !gate) { free(vr); free(gate); return NULL; }
  gate->lock = OS_UNFAIR_LOCK_INIT;
  gate->cpu_sig_lock = OS_UNFAIR_LOCK_INIT;
  gate->vr = vr;
  atomic_init(&gate->refs, 1);
  vr->gate = gate;
  vr->fd = link_fd;
  vr->sig_lock = OS_UNFAIR_LOCK_INIT;
  snprintf(vr->mach_name, sizeof vr->mach_name, "%s", mach_name);
  int on = 1;
  setsockopt(link_fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
  pthread_mutex_init(&vr->submit_lock, NULL);
  pthread_mutex_init(&vr->send_lock, NULL);
  pthread_cond_init(&vr->timing_cond, NULL);
  pthread_mutexattr_t ma;
  pthread_mutexattr_init(&ma);
  pthread_mutexattr_settype(&ma, PTHREAD_MUTEX_RECURSIVE);
  pthread_mutex_init(&vr->lock, &ma);
  pthread_mutexattr_destroy(&ma);
  int space = VRL_SOCKET_BUFFER;
  setsockopt(link_fd, SOL_SOCKET, SO_RCVBUF, &space, sizeof space);
  uint8_t stale[2048];
  for (int i = 0; i < 65536 && recv(link_fd, stale, sizeof stale, MSG_DONTWAIT) > 0; i++) {}
  struct vrl_hello hello = {{VRL_HELLO, sizeof hello}, VRL_VERSION, (uint32_t)getpid(),
                            VRL_CAP_SHARED_EVENT | VRL_CAP_DIRECT_IOSURFACE, 0};
  send_packet(vr, &hello, sizeof hello);
  pthread_create(&vr->reader, NULL, reader_main, vr);
  return vr;
}

struct wmtr_vr *
wmtr_vr_connect(const char *path, const char *mach_name) {
  int s = socket(AF_UNIX, SOCK_STREAM, 0);
  if (s < 0) return NULL;
  struct sockaddr_un a = {.sun_family = AF_UNIX};
  snprintf(a.sun_path, sizeof a.sun_path, "%s", path);
  int fd = -1;
  if (connect(s, (struct sockaddr *)&a, sizeof a) == 0) {
    char byte;
    struct iovec iov = {&byte, 1};
    union { struct cmsghdr h; char buf[CMSG_SPACE(sizeof(int))]; } c;
    struct msghdr m = {.msg_iov = &iov, .msg_iovlen = 1, .msg_control = c.buf, .msg_controllen = sizeof c.buf};
    if (recvmsg(s, &m, 0) == 1) {
      struct cmsghdr *ch = CMSG_FIRSTHDR(&m);
      if (ch && ch->cmsg_level == SOL_SOCKET && ch->cmsg_type == SCM_RIGHTS) memcpy(&fd, CMSG_DATA(ch), sizeof fd);
    }
  }
  close(s);
  if (fd < 0) return NULL;
  struct wmtr_vr *vr = wmtr_vr_create(fd, mach_name);
  if (!vr) close(fd);
  return vr;
}

void
wmtr_vr_cancel_waits(struct wmtr_vr *vr) {
  if (!vr) return;
  pthread_mutex_lock(&vr->lock);
  vr->stopping = 1;
  pthread_cond_broadcast(&vr->timing_cond);
  pthread_mutex_unlock(&vr->lock);
}

void
wmtr_vr_destroy(struct wmtr_vr *vr) {
  if (!vr) return;
  atomic_store(&vr->quit, 1);
  wmtr_vr_cancel_waits(vr);
  pthread_join(vr->reader, NULL);
  for (int i = 0; i < 2000 && atomic_load(&vr->inflight); i++) usleep(1000);
  struct vr_gate *gate = vr->gate;
  struct vr_active_blit *orphans = NULL;
  if (gate) {
    os_unfair_lock_lock(&gate->lock);
    orphans = vr->blits_head;
    vr->blits_head = vr->blits_tail = NULL;
    gate->vr = NULL;
    os_unfair_lock_unlock(&gate->lock);
    while (atomic_load(&gate->cb_active) > 0) usleep(100);
  }
  while (orphans) {
    struct vr_active_blit *next = orphans->next;
    for (int e = 0; e < 2; e++) {
      if (orphans->ev[e]) {
        signal_cpu_event(gate, orphans->ev[e], orphans->val[e]);
        [orphans->ev[e] release];
      }
    }
    if (gate) {
      os_unfair_lock_lock(&gate->lock);
      blit_free_locked(gate, orphans);
      os_unfair_lock_unlock(&gate->lock);
    } else {
      free(orphans);
    }
    orphans = next;
  }
  for (int e = 0; e < 2; e++) direct_swapchain_reset(&vr->direct_sc[e], &vr->lock, gate);
  gate_unref(gate);
  [vr->last_cb release];
  [vr->copy_ev release];
  [vr->listener release];
  if (vr->listener_queue) dispatch_release(vr->listener_queue);
  for (int i = 0; i < VR_EVENT_CACHE; i++) {
    [vr->ev_cache[i].ev release];
    vr->ev_cache[i].ev = nil;
  }
  [vr->queue release];
  close(vr->fd);
  for (int e = 0; e < 2; e++) swapchain_free(&vr->sc[e]);
  if (vr->service) mach_port_deallocate(mach_task_self(), vr->service);
  [vr->device release];
  pthread_mutex_destroy(&vr->submit_lock);
  pthread_mutex_destroy(&vr->send_lock);
  pthread_cond_destroy(&vr->timing_cond);
  pthread_mutex_destroy(&vr->lock);
  free(vr);
}

void
wmtr_vr_signal_fallback(struct wmtr_vr *vr, void *ev, uint64_t val) {
  if (!ev || !val) return;
  signal_cpu_event(vr ? vr->gate : NULL, (id<MTLSharedEvent>)ev, val);
}

void
wmtr_vr_get_stats(struct wmtr_vr *vr, struct wmtr_vr_stats *o) {
  o->submits = vr->submits; o->sent = vr->sent; o->dropped = vr->dropped;
  o->released = vr->released; o->errors = vr->errors; o->swapchains = vr->swapchains;
  o->queries = vr->queries; o->haptics = vr->haptics;
  o->stage_frames = vr->stage_frames;
  for (int i = 0; i < WMTR_VR_STAGES; i++) o->stage_ns[i] = vr->stage_ns[i];
}

int
wmtr_vr_is_streaming(struct wmtr_vr *vr) {
  if (!vr) return 0;
  if (!atomic_load_explicit(&vr->vr_connected, memory_order_acquire)) return 0;
  int64_t last = atomic_load_explicit(&vr->last_submit_ns, memory_order_acquire);
  if (!last) return 0;
  return (now_ns() - last) < 2000000000ll ? 1 : 0;
}
