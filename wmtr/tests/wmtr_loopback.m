/* wmtr_loopback: client and host executor in one process over an in-memory transport.
 * Oracle: each test calls a winemetal entry once directly (the native path: the implementation
 * reads the caller's memory) and once through __wine_unix_call_funcs of the wmtr client (params
 * relocated into the ring, executed by the host, outputs copied back). Results must be identical.
 * The implementations are small fakes with the real param layouts, plus real Metal for newBuffer. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sched.h>
#include <pthread.h>
#include <stdatomic.h>
#include <unistd.h>
#include <libproc.h>
#include <sys/mman.h>
#include <time.h>

#define WINEMETAL_API
#include "winemetal_thunks.h"
#include "airconv_thunks.h"
#include "wmtr_wire.h"
#include "wmtr_transport.h"
#include "wmtr_host.h"
#include "wmtr_vr.h"
#include "vrlink.h"
#include "steamac_vr_guest.h"
#include <IOSurface/IOSurface.h>
#include <servers/bootstrap.h>
#include <sys/socket.h>
#include <poll.h>

typedef int NTSTATUS;
typedef NTSTATUS (*fn_t)(void *);
extern const void *__wine_unix_call_funcs[];
extern int wmtr_vr_call(const void *req, uint32_t req_size, void *rep, uint32_t rep_cap);

static int failures;
#define CHECK(c, ...) do { if (!(c)) { failures++; fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)
/* the free-ring burst below deadlocks before the fix, and a deadlocked test would otherwise hang forever */
static _Atomic int burst_done;
static void *
burst_watchdog(void *arg) {
  (void)arg;
  for (int i = 0; i < 200; i++) {
    usleep(100000);
    if (atomic_load_explicit(&burst_done, memory_order_relaxed)) return NULL;
  }
  fprintf(stderr, "FAIL %s:%d: the executor waited for a client drain with a full free ring (deadlock)\n", __FILE__, __LINE__);
  _exit(1);
  return NULL;
}

/* ---------------- fake implementations (the "host Metal") ---------------- */
static NTSTATUS remote_call(int call, void *p);
static NTSTATUS f_getcstring(void *a) {
  struct unixcall_nsstring_getcstring *p = a;
  const char *s = (const char *)p->str; /* the fake NSString handle is a C string */
  strncpy((char *)(uintptr_t)p->buffer_ptr, s, p->max_length);
  p->ret = 1;
  return 0;
}
static uint64_t encode_sum; static uint32_t encode_cmds, encode_vp;
static NTSTATUS f_render_encode(void *a) {
  struct unixcall_generic_obj_cmd_noret *p = a;
  for (const struct wmtcmd_base *c = p->cmd_head.ptr; c; c = c->next.ptr) {
    encode_cmds++;
    if (c->type == WMTRenderCommandSetFragmentBytes) {
      const struct wmtcmd_render_setbytes *b = (const void *)c;
      for (uint64_t i = 0; i < b->length; i++) encode_sum += ((const uint8_t *)b->bytes.ptr)[i];
    } else if (c->type == WMTRenderCommandSetViewports) {
      const struct wmtcmd_render_setviewports *v = (const void *)c;
      for (int i = 0; i < v->viewport_count; i++) encode_vp += (uint32_t)((const struct WMTViewport *)v->viewports.ptr)[i].width;
    }
  }
  return 0;
}
static NTSTATUS f_getbytes(void *a) {
  struct unixcall_mtltexture_replaceregion *p = a;
  uint8_t *d = p->data.ptr;
  for (uint64_t i = 0; i < p->bytes_per_row * p->size.height; i++) d[i] = (uint8_t)(i * 7 + p->level);
  return 0;
}
static uint64_t replace_sum;
static NTSTATUS f_replace(void *a) {
  struct unixcall_mtltexture_replaceregion *p = a;
  const uint8_t *d = p->data.ptr;
  for (uint64_t i = 0; i < p->bytes_per_row * p->size.height; i++) replace_sum += d[i] * (i + 1);
  return 0;
}
static NTSTATUS f_argsinfo(void *a) { (void)a; return 0; }
static NTSTATUS f_noop(void *a) { (void)a; return 0; }
static NTSTATUS f_fault(void *a) { (void)a; return *(volatile int *)(uintptr_t)0x10; }
/* an autoreleased result whose lifetime the test watches */
static _Atomic int probe_alive;
@interface Probe : NSObject
@end
@implementation Probe
- (instancetype)init { if ((self = [super init])) atomic_fetch_add(&probe_alive, 1); return self; }
- (void)dealloc { atomic_fetch_sub(&probe_alive, 1); [super dealloc]; }
@end
/* A shared event keeps the actual notification block registered by host_call(104). Delivering it
 * explicitly makes the after-destroy race deterministic, without depending on Metal queue timing. */
@interface DelayedSharedEvent : NSObject {
  MTLSharedEventNotificationBlock notification;
}
- (void)notifyListener:(MTLSharedEventListener *)listener atValue:(uint64_t)value block:(MTLSharedEventNotificationBlock)block;
- (void)fire;
@end
@implementation DelayedSharedEvent
- (void)notifyListener:(MTLSharedEventListener *)listener atValue:(uint64_t)value block:(MTLSharedEventNotificationBlock)block {
  [notification release];
  notification = [block copy];
}
- (void)fire { if (notification) notification((id<MTLSharedEvent>)self, 1); }
- (void)dealloc { [notification release]; [super dealloc]; }
@end
static NTSTATUS f_autoreleased(void *a) { ((struct unixcall_generic_obj_ret *)a)->ret = (obj_handle_t)[[[Probe alloc] init] autorelease]; return 0; }
/* DXMT's out-errors: autoreleased NSError retained before the handle is returned (+1, owned by the caller) */
static int err_alive;
@interface ErrProbe : NSObject
@end
@implementation ErrProbe
- (instancetype)init { if ((self = [super init])) err_alive = 1; return self; }
- (void)dealloc { err_alive = 0; [super dealloc]; }
@end
static NTSTATUS f_newlibrary(void *a) {
  struct unixcall_mtldevice_newlibrary *p = a;
  p->ret_library = 0;
  p->ret_error = (obj_handle_t)[[[[ErrProbe alloc] init] autorelease] retain];
  return 0;
}
/* SM50Compile: walks the argument list the way airconv does; sums each root signature's bytecode */
static uint64_t sm50_rs_sum[2]; static uint32_t sm50_rs_len[2];
static NTSTATUS f_sm50compile(void *a) {
  struct sm50_compile_params *p = a;
  memset(sm50_rs_sum, 0, sizeof sm50_rs_sum); memset(sm50_rs_len, 0, sizeof sm50_rs_len);
  for (struct SM50_SHADER_COMPILATION_ARGUMENT_DATA *g = p->args; g; g = g->next) {
    if (g->type != SM50_SHADER_ROOT_SIGNATURE && g->type != SM50_SHADER_ROOT_SIGNATURE2) continue;
    struct SM50_SHADER_ROOT_SIGNATURE_DATA *d = (void *)g;
    int k = g->type == SM50_SHADER_ROOT_SIGNATURE2;
    sm50_rs_len[k] = (uint32_t)d->bytecode_length;
    for (size_t i = 0; i < d->bytecode_length; i++) sm50_rs_sum[k] = sm50_rs_sum[k] * 31 + ((const uint8_t *)d->bytecode)[i];
  }
  *p->bitcode = (sm50_bitcode_t)(uintptr_t)0x5150; p->ret = 0;
  return 0;
}
static NTSTATUS f_pixelformat(void *a) { ((struct unixcall_generic_obj_uint64_ret *)a)->ret = 70; return 0; } /* RGBA8 */
/* values the client may cache (calls 24, 40, 41): the fakes count how often the host is asked */
static uint64_t align_asked, dim_asked[2], tex_w = 640, tex_h = 480, new_tex_handle;
static NTSTATUS f_align(void *a) { struct unixcall_generic_obj_uint64_uint64_ret *p = a; align_asked++; p->ret = 16 * (p->arg + 1) + p->handle; return 0; }
static NTSTATUS f_dim(void *a, int h) { dim_asked[h]++; ((struct unixcall_generic_obj_uint64_ret *)a)->ret = h ? tex_h : tex_w; return 0; }
static NTSTATUS f_width(void *a) { return f_dim(a, 0); }
static NTSTATUS f_height(void *a) { return f_dim(a, 1); }
static NTSTATUS f_newtexture(void *a) { ((struct unixcall_mtldevice_newtexture *)a)->ret = new_tex_handle; return 0; }
/* WMTR_FRAMES counters: a slow synchronous call (42) and a compile job (29, class C) that can be held */
static _Atomic int compile_hold, compile_running;
static NTSTATUS f_slow(void *a) { usleep(20000); ((struct unixcall_generic_obj_uint64_ret *)a)->ret = 1; return 0; }
static NTSTATUS f_compile(void *a) {
  atomic_fetch_add(&compile_running, 1);
  while (atomic_load(&compile_hold)) usleep(1000);
  ((struct unixcall_mtldevice_newcomputepso *)a)->ret_pso = 0;
  atomic_fetch_sub(&compile_running, 1);
  return 0;
}
static struct WMTComputePipelineInfo pso_info;
static void *compile_thread(void *arg) { struct unixcall_mtldevice_newcomputepso pso = {.info = {&pso_info}}; (void)arg; return (void *)(intptr_t)remote_call(29, &pso); }
static _Atomic int cache_get_hold, cache_get_running;
static NTSTATUS f_cache_get(void *a) {
  atomic_fetch_add(&cache_get_running, 1);
  while (atomic_load(&cache_get_hold)) usleep(1000);
  ((struct unixcall_cache_get *)a)->ret_data = 0;
  atomic_fetch_sub(&cache_get_running, 1);
  return 0;
}
static void *cache_get_thread(void *arg) {
  static const uint8_t key[8] = {1, 2, 3, 4, 5, 6, 7, 8};
  struct unixcall_cache_get g = {.cache = 0x55, .key = {(void *)key}, .key_length = sizeof key, .ret_data = 0};
  (void)arg;
  return (void *)(intptr_t)remote_call(116, &g);
}
static NTSTATUS f_retain(void *a) { [(id)*(obj_handle_t *)a retain]; return 0; }
static NTSTATUS f_release(void *a) { [(id)*(obj_handle_t *)a release]; return 0; }
static NTSTATUS f_newfunction(void *a) {
  struct unixcall_generic_obj_uint64_obj_ret *p = a;
  p->ret = strlen((const char *)(uintptr_t)p->arg) * 1000 + p->handle;
  return 0;
}
static NTSTATUS f_signal(void *p) { /* encodeSignalEvent, as DXMT's unix side */
  struct unixcall_generic_obj_obj_uint64_noret *a = p;
  [(id<MTLCommandBuffer>)a->handle encodeSignalEvent:(id<MTLSharedEvent>)a->arg0 value:a->arg1];
  return 0;
}
static NTSTATUS f_commit(void *a) { [(id<MTLCommandBuffer>)((struct unixcall_generic_obj_noret *)a)->handle commit]; return 0; }
/* encoders: autoreleased objects; the log records (call, receiver or result) in execution order */
static mach_port_t new_send_port(void) {
  mach_port_t p = MACH_PORT_NULL;
  mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &p);
  mach_port_insert_right(mach_task_self(), p, p, MACH_MSG_TYPE_MAKE_SEND);
  return p;
}
static mach_port_t shared_imported; /* the port of the last newSharedTexture import */
static NTSTATUS f_newshared(void *a) { /* newSharedTexture: export mints a port, import opens one */
  struct unixcall_mtldevice_newtexture *p = a; struct WMTTextureInfo *info = p->info.ptr;
  if (info->mach_port) { shared_imported = info->mach_port; p->ret = 0x5100; }
  else { info->mach_port = new_send_port(); p->ret = 0x5000; }
  return 0;
}
static NTSTATUS f_eventport(void *a) { ((struct unixcall_mtlsharedevent_createmachport *)a)->ret_mach_port = new_send_port(); return 0; }
static NTSTATUS f_eventwithport(void *a) { ((struct unixcall_mtldevice_newsharedeventwithmachport *)a)->ret_event = 0x5200; return 0; }
static uint64_t enc_log[64][2]; static int n_enc_log;
static void enc_note(uint64_t call, uint64_t v) { if (n_enc_log < 64) { enc_log[n_enc_log][0] = call; enc_log[n_enc_log][1] = v; } n_enc_log++; }
static NTSTATUS f_new_encoder(uint64_t *ret, uint64_t call, int fail) {
  *ret = fail ? 0 : (obj_handle_t)[[[NSObject alloc] init] autorelease];
  enc_note(call, *ret);
  return 0;
}
static NTSTATUS f_command_buffer(void *a) { /* queue 0x98 fails; a real queue gives a real buffer */
  struct unixcall_generic_obj_obj_ret *p = a;
  if (p->handle > 0x10000) { p->ret = (obj_handle_t)[(id<MTLCommandQueue>)p->handle commandBuffer]; return 0; }
  return f_new_encoder(&p->ret, 11, p->handle == 0x98);
}
/* WMTQueryDisplaySettingForLayer: counts what reaches the host; the answer follows display_now */
static int display_asked; static uint32_t display_now = 3;
static NTSTATUS f_update_display(void *a) { display_now = 5; return 0; }
static NTSTATUS f_display(void *a) {
  struct unixcall_query_display_setting_for_layer *p = a;
  struct WMTHDRMetadata *m = p->hdr_metadata.ptr;
  display_asked++;
  p->version = display_now; p->colorspace = (enum WMTColorSpace)(display_now & 1);
  p->edr_value.maximum_edr_color_component_value = display_now * 0.5f;
  p->edr_value.maximum_potential_edr_color_component_value = 16.0f;
  memset(m, 0, sizeof *m); m->max_mastering_luminance = 1000 + display_now; m->white_point[1] = (uint16_t)p->layer;
  return 0;
}
@interface FakeDrawable : NSObject { @public id fakeLayer, fakeTexture; } @end
@implementation FakeDrawable
- (id)layer { return fakeLayer; }
- (id)texture { return fakeTexture; }
@end
static _Atomic int drawable_tex_asked, drawable_hold, drawable_in_flight, force_nil_drawable;
static _Atomic uint64_t last_next_drawable, last_drawable_tex, last_render_color0_tex, last_present_drawable, present_calls;
static id next_drawable_obj;
static NTSTATUS f_next_drawable(void *a) {
  struct unixcall_generic_obj_obj_ret *p = a;
  if (next_drawable_obj) {
    p->ret = (obj_handle_t)next_drawable_obj;
    return 0;
  }
  if (atomic_load(&drawable_hold)) {
    atomic_store(&drawable_in_flight, 1);
    while (atomic_load(&drawable_hold)) usleep(1000);
  }
  p->ret = atomic_load(&force_nil_drawable) ? 0 : (obj_handle_t)[(CAMetalLayer *)p->handle nextDrawable];
  atomic_store(&last_next_drawable, p->ret);
  return 0;
}
static NTSTATUS f_drawable_tex(void *a) {
  struct unixcall_generic_obj_obj_ret *p = a;
  atomic_fetch_add(&drawable_tex_asked, 1);
  p->ret = p->handle ? (obj_handle_t)[(id<CAMetalDrawable>)p->handle texture] : 0;
  atomic_store(&last_drawable_tex, p->ret);
  return 0;
}
static NTSTATUS f_present(void *a) {
  struct unixcall_generic_obj_obj_noret *p = a;
  atomic_store(&last_present_drawable, p->arg);
  atomic_fetch_add(&present_calls, 1);
  return 0;
}
static NTSTATUS f_slack_dirty_async(void *a) {
  memset((uint8_t *)a + sizeof(struct unixcall_generic_obj_obj_noret), 0xbb, 512);
  return 0;
}
static NTSTATUS f_slack_probe(void *a) {
  const uint8_t *p = (const uint8_t *)a + sizeof(struct unixcall_generic_obj_ret);
  for (size_t i = 0; i < 512; i++) if (p[i] != 0) return (NTSTATUS)0xC0000001;
  ((struct unixcall_generic_obj_ret *)a)->ret = 1;
  return 0;
}
/* waitUntilCompleted and status as DXMT's unix side, counting what reaches the host */
static _Atomic int cb_waits, cb_status_asked;
static NTSTATUS f_cb_wait(void *a) { atomic_fetch_add(&cb_waits, 1); [(id<MTLCommandBuffer>)((struct unixcall_generic_obj_noret *)a)->handle waitUntilCompleted]; return 0; }
static NTSTATUS f_cb_status(void *a) {
  struct unixcall_generic_obj_uint64_ret *p = a;
  atomic_fetch_add(&cb_status_asked, 1);
  p->ret = (uint64_t)[(id<MTLCommandBuffer>)p->handle status];
  return 0;
}
static NTSTATUS f_cb_wait_event(void *p) {
  struct unixcall_generic_obj_obj_uint64_noret *a = p;
  [(id<MTLCommandBuffer>)a->handle encodeWaitForEvent:(id<MTLSharedEvent>)a->arg0 value:a->arg1];
  return 0;
}
static void *signal_later(void *ev) { usleep(100000); ((id<MTLSharedEvent>)ev).signaledValue += 1; return NULL; }
static NTSTATUS f_blit_enc(void *a) { return f_new_encoder(&((struct unixcall_generic_obj_obj_ret *)a)->ret, 30, 0); }
static NTSTATUS f_compute_enc(void *a) { struct unixcall_generic_obj_uint64_obj_ret *p = a; return f_new_encoder(&p->ret, 31, p->arg == 99); }
static NTSTATUS f_render_enc(void *a) {
  struct unixcall_generic_obj_uint64_obj_ret *p = a;
  const struct WMTRenderPassInfo *i = (const void *)(uintptr_t)p->arg;
  if (i && i->colors[0].texture) atomic_store(&last_render_color0_tex, i->colors[0].texture);
  return f_new_encoder(&p->ret, 32, !i || (i->render_target_width != 640 && i->render_target_width != 16));
}
static _Atomic int blit_dst_calls, scale_calls;
static _Atomic uint64_t last_blit_dst, residency_added;
static NTSTATUS f_blit_encode(void *a) {
  struct unixcall_generic_obj_cmd_noret *p = a;
  for (const struct wmtcmd_base *c = p->cmd_head.ptr; c; c = c->next.ptr) {
    if (c->type == WMTBlitCommandCopyFromBufferToTexture) {
      atomic_store(&last_blit_dst, ((const struct wmtcmd_blit_copy_from_buffer_to_texture *)c)->dst);
      atomic_fetch_add(&blit_dst_calls, 1);
    } else if (c->type == WMTBlitCommandCopyFromTextureToTexture) {
      atomic_store(&last_blit_dst, ((const struct wmtcmd_blit_copy_from_texture_to_texture *)c)->dst);
      atomic_fetch_add(&blit_dst_calls, 1);
    }
  }
  return 0;
}
static NTSTATUS f_tex_view(void *a) { ((struct unixcall_mtltexture_newtextureview *)a)->ret = 0x5300; return 0; }
static NTSTATUS f_temporal_scale(void *a) { (void)a; atomic_fetch_add(&scale_calls, 1); return 0; }
static NTSTATUS f_residency_add(void *a) {
  struct unixcall_mtlresidencyset_addallocations *p = a;
  atomic_store(&residency_added, p->count);
  return 0;
}
static NTSTATUS f_end_encoding(void *a) { enc_note(33, ((struct unixcall_generic_obj_noret *)a)->handle); return 0; }
static NTSTATUS f_compute_encode(void *a) { enc_note(37, ((struct unixcall_generic_obj_cmd_noret *)a)->encoder); return 0; }
const void *wmtr_impl_funcs[WMTR_NCALLS] = {[0] = f_retain, [120] = f_newshared, [123] = f_eventport, [124] = f_eventwithport, [12] = f_commit, [1] = f_release, [17] = f_signal, [23] = f_tex_view, [25] = f_newlibrary, [76] = f_sm50compile, [11] = f_command_buffer, [101] = f_display, [100] = f_update_display, [13] = f_cb_wait, [14] = f_cb_status, [102] = f_cb_wait_event, [30] = f_blit_enc, [31] = f_compute_enc, [32] = f_render_enc,
                                    [33] = f_end_encoding, [36] = f_blit_encode, [37] = f_compute_encode, [8] = f_getcstring, [26] = f_newfunction, [38] = f_render_encode, [4] = f_slack_probe, [58] = f_temporal_scale, [59] = f_noop, [65] = f_slack_dirty_async, [86] = f_noop, [133] = f_residency_add, [134] = f_residency_add,
                                    [21] = f_newtexture, [24] = f_align, [40] = f_width, [41] = f_height, [29] = f_compile, [116] = f_cache_get, [42] = f_slow, [39] = f_pixelformat, [47] = f_present, [48] = f_present, [53] = f_autoreleased, [5] = f_fault, [66] = f_drawable_tex, [67] = f_next_drawable, [88] = f_argsinfo, [45] = f_replace, [145] = f_getbytes};

/* ---------------- loopback transport ---------------- */
static struct wmtr_host *H;
static void *blob_base[WMTR_MAX_BLOBS]; static uint64_t blob_size[WMTR_MAX_BLOBS];
static void *t_blob_ptr(void *c, uint32_t b, uint64_t *s) { if (b >= WMTR_MAX_BLOBS) return NULL; *s = blob_size[b]; return blob_base[b]; }
static uint64_t wake_count;
static void t_wake(void *c, uint32_t s) { __atomic_fetch_add(&wake_count, 1, __ATOMIC_RELAXED); }
static uint64_t next_view = 0x1000, released[8]; static int n_released;
static uint64_t t_create_view(void *c, uint64_t hwnd, void *dev, uint64_t *layer) { *layer = 0x77; return next_view++; }
static void t_release_view(void *c, uint64_t v) { if (n_released < 8) released[n_released] = v; n_released++; }
static const struct wmtr_host_ops host_ops = {t_blob_ptr, t_wake, t_create_view, t_release_view, NULL};
static void *pages(uint64_t n) { void *p; posix_memalign(&p, WMTR_PAGE, n); memset(p, 0, n); return p; }
static void *t_open_ring(struct wmtr_transport *t, uint64_t size) {
  struct wmtr_ring *R = pages(size);
  R->magic = WMTR_RING_MAGIC; R->version = WMTR_VERSION;
  blob_base[0] = R; blob_size[0] = size;
  H = wmtr_host_create(R, &host_ops, NULL);
  return R;
}
/* arena blobs are their own mappings, like the shm blobs of the real transports */
static void *t_add_blob(struct wmtr_transport *t, uint32_t b, uint64_t size) {
  void *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
  if (p == MAP_FAILED) return NULL;
  blob_base[b] = p; blob_size[b] = size; return p;
}
static int n_blob_released;
static void t_release_blob(struct wmtr_transport *t, uint32_t b, void *base, uint64_t size) {
  if (base == blob_base[b] && size == blob_size[b]) { munmap(blob_base[b], size); blob_base[b] = NULL; blob_size[b] = 0; n_blob_released++; }
}
static uint64_t arena_bytes(void) { uint64_t n = 0; for (int b = 1; b < WMTR_MAX_BLOBS; b++) n += blob_base[b] ? blob_size[b] : 0; return n; }
static uint64_t footprint(void) { struct rusage_info_v2 ri; return proc_pid_rusage(getpid(), RUSAGE_INFO_V2, (rusage_info_t *)&ri) ? 0 : ri.ri_phys_footprint; }
static void t_kick(struct wmtr_transport *t) { wmtr_host_kick(H); }
static void t_wait(struct wmtr_transport *t, volatile uint64_t *d, uint64_t seq, uint32_t slot, uint64_t spin_ns) { (void)spin_ns; while (__atomic_load_n(d, __ATOMIC_ACQUIRE) < seq) sched_yield(); }
struct wmtr_transport *wmtr_transport_create(void) {
  struct wmtr_transport *t = calloc(1, sizeof *t);
  t->open_ring = t_open_ring; t->add_blob = t_add_blob; t->kick = t_kick; t->wait = t_wait;
  t->release_blob = t_release_blob;
  return t;
}
static NTSTATUS remote(int call, void *p) { return ((fn_t)__wine_unix_call_funcs[call])(p); }
static NTSTATUS remote_call(int call, void *p) { return remote(call, p); }
static NTSTATUS native(int call, void *p) { return ((fn_t)wmtr_impl_funcs[call])(p); }


/* ---------------- VR export (call 146) ---------------- */
extern kern_return_t bootstrap_register2(mach_port_t, name_t, mach_port_t, uint64_t);
static mach_port_t vr_port;
static IOSurfaceRef vr_surf[16][VRL_MAX_IMAGES];
static uint32_t vr_fmt[16];
/* the steamac-vrhost end, minimal: next packet; swapchain ports are taken from the Mach port */
static int vr_recv(int fd, void *buf, size_t n, int timeout_ms) {
  struct pollfd pf = {fd, POLLIN, 0};
  if (poll(&pf, 1, timeout_ms) != 1) return -1;
  int r = (int)recv(fd, buf, n, 0);
  struct vrl_header *h = buf;
  if (r >= (int)sizeof(struct vrl_swapchain) && h->type == VRL_SWAPCHAIN) {
    struct vrl_swapchain *sc = buf;
    struct vrl_mach_swapchain_rcv m;
    memset(&m, 0, sizeof m);
    if (mach_msg(&m.msg.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof m, vr_port, 2000, MACH_PORT_NULL) == KERN_SUCCESS &&
        m.msg.swapchain_id == sc->id && sc->id < 16) {
      for (uint32_t i = 0; i < m.msg.image_count; i++) {
        vr_surf[sc->id][i] = IOSurfaceLookupFromMachPort(m.msg.ports[i].name);
        mach_port_deallocate(mach_task_self(), m.msg.ports[i].name);
      }
      vr_fmt[sc->id] = sc->pixel_format;
    }
  }
  return r;
}
static int vr_next(int fd, uint32_t type, void *buf, size_t n) {
  for (int i = 0; i < 16; i++) {
    if (vr_recv(fd, buf, n, 3000) <= 0) return 0;
    if (((struct vrl_header *)buf)->type == type) return 1;
  }
  return 0;
}
static uint32_t pattern(int eye, uint32_t x, uint32_t y) { return 0xff000000u | ((eye ? 0x00ff00u : 0x0000ffu) ^ (((x * 3 + y * 5) & 0xff) << 16)); }
static int surface_matches(IOSurfaceRef s, int eye, uint32_t ox, uint32_t oy, uint32_t w, uint32_t h) {
  IOSurfaceLock(s, kIOSurfaceLockReadOnly, NULL);
  const uint8_t *b = IOSurfaceGetBaseAddress(s); size_t bpr = IOSurfaceGetBytesPerRow(s);
  int ok = IOSurfaceGetWidth(s) == w && IOSurfaceGetHeight(s) == h;
  for (uint32_t y = 0; ok && y < h; y++)
    for (uint32_t x = 0; ok && x < w; x++) ok = ((const uint32_t *)(b + y * bpr))[x] == pattern(eye, ox + x, oy + y);
  IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL);
  return ok;
}
/* guest OpenVR runtime polls (WMTR_CTL_VR_QUERY through the ring, answered from the newest host packets) */
static void test_vr_query(struct wmtr_vr *vr, int host_fd) {
  struct svr_hello_req hq = {{SVR_HELLO, sizeof hq}, SVR_VERSION, 1, "test"};
  struct svr_hello_rep hr;
  CHECK(wmtr_vr_call(&hq, sizeof hq, &hr, sizeof hr) == 0 && hr.h.op == SVR_HELLO && hr.version == SVR_VERSION &&
        !hr.connected, "hello before any host state");
  struct svr_frame_req fq = {{SVR_FRAME, sizeof fq}, 0};
  struct svr_frame_rep fr;
  CHECK(wmtr_vr_call(&fq, sizeof fq, &fr, sizeof fr) == 0 && fr.frame_id == 1 && fr.refresh_hz == 90.0f &&
        fr.wake_up <= fr.predicted_display, "frame without a headset keeps a local cadence");

  struct vrl_state st = {{VRL_STATE, sizeof st}, 1, 1832, 1920, 72.0f, 0.065f, {{-0.9f, 0.8f, 0.85f, -0.85f}, {-0.8f, 0.9f, 0.85f, -0.85f}},
                         VRL_PROFILE_INDEX, 0, "Quest 3"};
  /* host clock = this process's (CLOCK_UPTIME_RAW, as steamac-vrhost): a current pacer frame */
  const int64_t t0 = (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 5000000;
  struct vrl_timing tm = {{VRL_TIMING, sizeof tm}, 500, t0, t0 + 27777778, 72.0f, 0};
  struct vrl_poses po = {{VRL_POSES, sizeof po}, t0 + 27777778};
  for (int d = 0; d < VRL_DEV_COUNT; d++) {
    po.pose[d].orientation[3] = 1;
    po.pose[d].position[0] = (float)d;
    po.pose[d].flags = VRL_POSE_VALID | VRL_POSE_TRACKED;
  }
  struct vrl_input in = {{VRL_INPUT, sizeof in}, 999, VRL_PROFILE_INDEX, 0};
  in.value[1][SVR_IN_TRIGGER_VALUE] = 0.5f;
  in.value[0][SVR_IN_THUMBSTICK_X] = -1.0f;
  send(host_fd, &st, sizeof st, 0); send(host_fd, &tm, sizeof tm, 0);
  send(host_fd, &po, sizeof po, 0); send(host_fd, &in, sizeof in, 0);

  CHECK(wmtr_vr_call(&hq, sizeof hq, &hr, sizeof hr) == 0 && hr.connected && hr.eye_width == 1832 && hr.refresh_hz == 72.0f &&
        hr.profile == SVR_PROFILE_INDEX && !strcmp(hr.name, "Quest 3") && hr.fov[1][1] == 0.9f, "hello from VRL_STATE");
  fq.last_frame_id = 0;
  CHECK(wmtr_vr_call(&fq, sizeof fq, &fr, sizeof fr) == 0 && fr.frame_id == 500 && fr.wake_up == t0 &&
        fr.predicted_display == t0 + 27777778 && fr.pose_time == po.time && fr.pose[SVR_DEV_RIGHT_AIM].position[0] == 4.0f &&
        fr.input[1][SVR_IN_TRIGGER_VALUE] == 0.5f && fr.input[0][SVR_IN_THUMBSTICK_X] == -1.0f && fr.connected,
        "frame from VRL_TIMING/POSES/INPUT");
  fq.last_frame_id = 500; /* the guest already rendered it: continue the cadence */
  /* no newer host frame: the next one a period later (wmtr_vr_frame_cadence). While the pacer is live that is when
     its next frame is due, or now once that has passed (here when this thread took more than ~19 ms since t0 was
     taken, e.g. on a loaded CI runner): bounded by the times measured around the call, not by the machine's speed */
  const int64_t due = t0 + (int64_t)(1e9f / 72.0f);
  const int64_t ask0 = (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  int frc = wmtr_vr_call(&fq, sizeof fq, &fr, sizeof fr);
  const int64_t ask1 = (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  CHECK(frc == 0 && fr.frame_id == 501 && !(fr.flags & SVR_FRAME_FROM_PACER) && fr.wake_up >= due &&
        fr.wake_up <= (ask1 > due ? ask1 : due) && (!(fr.flags & SVR_FRAME_PACER_LIVE) || fr.wake_up >= ask0),
        "frame after the pacer's: flags %u, wake %+lld ns from due, asked %+lld..%+lld ns", fr.flags,
        (long long)(fr.wake_up - due), (long long)(ask0 - due), (long long)(ask1 - due));

  struct svr_haptic_req hp = {{SVR_HAPTIC, sizeof hp}, 1, 0.05f, 160.0f, 0.75f};
  struct svr_ack ack;
  CHECK(wmtr_vr_call(&hp, sizeof hp, &ack, sizeof ack) == 0 && ack.status == 0, "haptic ack");
  union { struct vrl_header h; struct vrl_haptics hx; uint8_t raw[1024]; } u;
  CHECK(vr_next(host_fd, VRL_HAPTICS, &u, sizeof u) && u.hx.hand == 1 && u.hx.duration_s == 0.05f && u.hx.amplitude == 0.75f,
        "VRL_HAPTICS not sent");
  struct svr_hdr bogus = {77, sizeof bogus};
  CHECK(wmtr_vr_call(&bogus, sizeof bogus, &ack, sizeof ack) != 0, "unknown op accepted");
  struct wmtr_vr_stats s; wmtr_vr_get_stats(vr, &s);
  CHECK(s.queries >= 6 && s.haptics == 1, "query stats %llu/%llu", s.queries, s.haptics);
}

static void test_vr(id<MTLDevice> dev) {
  struct unixcall_wmtvr_submit sub;
  memset(&sub, 0, sizeof sub);
  CHECK(wmtr_vr_submit(NULL, &sub.info) == (int)0xC00000BB, "no exporter: not STATUS_NOT_SUPPORTED");
  char name[64]; snprintf(name, sizeof name, "com.steamac.vrhost.test.%d", (int)getpid());
  mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &vr_port);
  mach_port_insert_right(mach_task_self(), vr_port, vr_port, MACH_MSG_TYPE_MAKE_SEND);
  kern_return_t kr = bootstrap_register2(bootstrap_port, name, vr_port, 0);
  CHECK(kr == KERN_SUCCESS, "bootstrap_register2: %d", kr);
  int sv[2]; socketpair(AF_UNIX, SOCK_DGRAM, 0, sv);
  struct wmtr_vr *vr = wmtr_vr_create(sv[0], name);
  wmtr_host_set_vr(H, vr);
  union { struct vrl_header h; struct vrl_hello hello; struct vrl_submit s; uint8_t raw[1024]; } u;
  CHECK(vr_next(sv[1], VRL_HELLO, &u, sizeof u) && u.hello.version == VRL_VERSION, "no VRL_HELLO");
  /* two eye textures: an atlas-style left eye (sub-rect) and a whole right eye */
  id<MTLTexture> tex[2];
  uint32_t TW = 320, TH = 200;
  for (int e = 0; e < 2; e++) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB width:TW height:TH mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    tex[e] = [dev newTextureWithDescriptor:d];
    uint32_t *px = malloc(TW * TH * 4);
    for (uint32_t y = 0; y < TH; y++) for (uint32_t x = 0; x < TW; x++) px[y * TW + x] = pattern(e, x, y);
    [tex[e] replaceRegion:MTLRegionMake2D(0, 0, TW, TH) mipmapLevel:0 withBytes:px bytesPerRow:TW * 4];
    free(px);
  }
  /* the guest's rendering is ordered through a shared event: the export must wait for it */
  id<MTLSharedEvent> ev = [dev newSharedEvent];
  sub.info.frame_id = 7; sub.info.display_time = 123456789;
  sub.info.eye[0] = (struct WMTVREye){(obj_handle_t)tex[0], 16, 8, 256, 128, WMTVR_EYE_FLIP_Y, 0};
  sub.info.eye[1] = (struct WMTVREye){(obj_handle_t)tex[1], 0, 0, 0, 0, 0, 0};
  for (int e = 0; e < 2; e++) {
    float pose[7] = {0, 0, 0, 1, e ? 0.032f : -0.032f, 1.6f, 0};
    float fov[4] = {-0.9f, 0.8f, 0.85f, -0.95f};
    memcpy(sub.info.pose[e], pose, sizeof pose); memcpy(sub.info.fov[e], fov, sizeof fov);
  }
  sub.info.wait_event = (obj_handle_t)ev; sub.info.wait_value = 1;
  remote(146, &sub);
  struct unixcall_generic_obj_uint64_ret sync = {0}; remote(39, &sync);
  /* not signalled yet: nothing may arrive */
  struct pollfd pf = {sv[1], POLLIN, 0};
  int got_early = 0;
  while (poll(&pf, 1, 200) == 1) { vr_recv(sv[1], &u, sizeof u, 0); if (u.h.type == VRL_SUBMIT) got_early = 1; }
  CHECK(!got_early, "VRL_SUBMIT before the guest's work completed");
  ev.signaledValue = 1;
  int ok = vr_next(sv[1], VRL_SUBMIT, &u, sizeof u);
  CHECK(ok && u.s.frame_id == 7 && u.s.display_time == 123456789 && u.s.ready_time >= u.s.app_submit_time, "VRL_SUBMIT");
  if (ok) {
    CHECK(u.s.eye[0].w == 256 && u.s.eye[0].h == 128 && (u.s.eye[0].flags & VRL_EYE_FLIP_Y) && u.s.eye[1].w == TW && u.s.eye[1].h == TH,
          "eye rects %ux%u %ux%u", u.s.eye[0].w, u.s.eye[0].h, u.s.eye[1].w, u.s.eye[1].h);
    CHECK(u.s.pose[1][4] == 0.032f && u.s.fov[0][3] == -0.95f, "pose/fov not passed through");
    for (int e = 0; e < 2; e++) {
      IOSurfaceRef sf = u.s.eye[e].swapchain < 16 ? vr_surf[u.s.eye[e].swapchain][u.s.eye[e].image] : NULL;
      CHECK(sf && vr_fmt[u.s.eye[e].swapchain] == MTLPixelFormatRGBA8Unorm_sRGB, "eye %d: no surface", e);
      if (sf) CHECK(surface_matches(sf, e, e ? 0 : 16, e ? 0 : 8, e ? TW : 256, e ? TH : 128), "eye %d pixels differ", e);
    }
  }
  /* stage split of submit->copied: that frame waited >= 200 ms for the guest's event and no signal was encoded
   * through the executor, so the wait counts as rendering; the stages add up to ready - submit */
  struct wmtr_vr_stats sg; wmtr_vr_get_stats(vr, &sg);
  uint64_t sum = 0; for (int i = 0; i < WMTR_VR_STAGES; i++) sum += sg.stage_ns[i];
  CHECK(sg.stage_frames == 1 && sg.stage_ns[WMTR_VR_STAGE_ENCODE] == 0 && sg.stage_ns[WMTR_VR_STAGE_RENDER] >= 150000000ull &&
        ok && sum == (uint64_t)(u.s.ready_time - u.s.app_submit_time),
        "stages of frame 7: %llu frames, encode %llu render %llu sum %llu", sg.stage_frames, sg.stage_ns[0], sg.stage_ns[1], sum);
  /* a frame whose rendering is still being encoded when the submit arrives (the normal live order): the signal
   * goes through the executor (call 17) 60 ms after the submit, the GPU reaches it 60 ms later. The bounds come from
   * the times measured here, not from the 60 ms sleeps, which overshoot by 2x on loaded CI machines: encode covers
   * at least submit -> call 17 and must not reach the gate (render counted as encode), render at least call 17 ->
   * gate; 2 ms for the host's own timestamps */
  if (ok) {
    struct vrl_release r7 = {{VRL_RELEASE, sizeof r7}, u.s.eye[0].swapchain, u.s.eye[0].image, u.s.frame_id, 0};
    send(sv[1], &r7, sizeof r7, 0);
    r7.swapchain = u.s.eye[1].swapchain; r7.image = u.s.eye[1].image; send(sv[1], &r7, sizeof r7, 0);
    id<MTLSharedEvent> gate = [dev newSharedEvent];
    id<MTLCommandQueue> gq = [dev newCommandQueue];
    id<MTLCommandBuffer> gcb = [gq commandBuffer];
    [gcb encodeWaitForEvent:gate value:1];
    sub.info.frame_id = 30; sub.info.wait_value = 2;
    remote(146, &sub); remote(39, &sync);
    const uint64_t t_sub = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    usleep(60000);
    struct unixcall_generic_obj_obj_uint64_noret se = {(obj_handle_t)gcb, (obj_handle_t)ev, 2};
    const uint64_t t_enc0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    remote(17, &se); remote(39, &sync);
    const uint64_t t_enc1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    [gcb commit];
    usleep(60000);
    const uint64_t t_gate = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    gate.signaledValue = 1;
    int ok30 = vr_next(sv[1], VRL_SUBMIT, &u, sizeof u);
    struct wmtr_vr_stats s2; wmtr_vr_get_stats(vr, &s2);
    uint64_t enc = s2.stage_ns[WMTR_VR_STAGE_ENCODE] - sg.stage_ns[WMTR_VR_STAGE_ENCODE], ren = s2.stage_ns[WMTR_VR_STAGE_RENDER] - sg.stage_ns[WMTR_VR_STAGE_RENDER];
    uint64_t sum2 = 0; for (int i = 0; i < WMTR_VR_STAGES; i++) sum2 += s2.stage_ns[i];
    CHECK(ok30 && u.s.frame_id == 30 && s2.stage_frames == 2 && enc + 2000000 >= t_enc0 - t_sub && enc < t_gate - t_sub &&
          ren + 2000000 >= t_gate - t_enc1 && sum2 - sum == (uint64_t)(u.s.ready_time - u.s.app_submit_time),
          "stages of frame 30: sent %d, encode %llu render %llu (measured: submit->call 17 %llu, call 17->gate %llu)", ok30,
          enc, ren, t_enc0 - t_sub, t_gate - t_enc1);
    [gq release]; [gate release];
  }
  /* back-pressure: 3 images per eye, one still held by the host -> of 3 more frames, 2 go out and 1 drops */
  struct vrl_submit held = u.s;
  sub.info.wait_event = 0; sub.info.wait_value = 0;
  for (int i = 0; i < 3; i++) { sub.info.frame_id = 8 + i; remote(146, &sub); }
  remote(39, &sync);
  int n = 0;
  while (n < 2 && vr_next(sv[1], VRL_SUBMIT, &u, sizeof u)) n++;
  struct wmtr_vr_stats st; wmtr_vr_get_stats(vr, &st);
  CHECK(n == 2 && st.dropped == 1 && st.swapchains == 2, "back-pressure: %d sent, %llu dropped, %llu swapchains", n, st.dropped, st.swapchains);
  /* releasing the held image lets the next frame through */
  struct vrl_release rel = {{VRL_RELEASE, sizeof rel}, held.eye[0].swapchain, held.eye[0].image, held.frame_id, 0};
  send(sv[1], &rel, sizeof rel, 0);
  rel.swapchain = held.eye[1].swapchain; rel.image = held.eye[1].image; send(sv[1], &rel, sizeof rel, 0);
  sub.info.frame_id = 20; remote(146, &sub); remote(39, &sync);
  CHECK(vr_next(sv[1], VRL_SUBMIT, &u, sizeof u) && u.s.frame_id == 20, "frame after release not sent");
  /* a stalled host (link buffer full): the copy's completion handler must not block on the send (it would stall
   * Metal's completion thread for the whole process); the frame is dropped and its images freed */
  {
    rel.swapchain = u.s.eye[0].swapchain; rel.image = u.s.eye[0].image; send(sv[1], &rel, sizeof rel, 0);
    rel.swapchain = u.s.eye[1].swapchain; rel.image = u.s.eye[1].image; send(sv[1], &rel, sizeof rel, 0);
    remote(39, &sync);
    struct vrl_submit junk; memset(&junk, 0, sizeof junk); /* the size of the frame's packet: no room for it after */
    int filled = 0;
    while (send(sv[0], &junk, sizeof junk, MSG_DONTWAIT) > 0) filled++;
    struct wmtr_vr_stats s0; wmtr_vr_get_stats(vr, &s0);
    sub.info.frame_id = 25; remote(146, &sub); remote(39, &sync);
    int64_t t_wait = (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    struct wmtr_vr_stats s1;
    do { usleep(2000); wmtr_vr_get_stats(vr, &s1); }
    while (s1.dropped == s0.dropped && s1.sent == s0.sent && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t_wait < 2000000000ull);
    CHECK(filled > 0 && s1.dropped == s0.dropped + 1 && s1.sent == s0.sent,
          "stalled host: filled %d, dropped %llu -> %llu, sent %llu -> %llu", filled, s0.dropped, s1.dropped, s0.sent, s1.sent);
    char drain[4096];
    while (recv(sv[1], drain, sizeof drain, MSG_DONTWAIT) > 0) {}
  }
  /* a size change recreates the swapchain (new ports, new id) */
  sub.info.eye[0].w = 128; sub.info.eye[0].h = 64; sub.info.frame_id = 21;
  remote(146, &sub); remote(39, &sync);
  /* all images of eye 1 may be busy now; free everything first */
  ok = vr_next(sv[1], VRL_SUBMIT, &u, sizeof u);
  wmtr_vr_get_stats(vr, &st);
  CHECK(st.swapchains == 3, "resize: %llu swapchains", st.swapchains);
  /* a bad handle (MSAA / missing) is rejected without touching the link */
  sub.info.eye[1].texture = 0; uint64_t errs = st.errors;
  CHECK(wmtr_vr_submit(vr, &sub.info) == (int)0xC000000D, "null eye texture accepted");
  wmtr_vr_get_stats(vr, &st);
  CHECK(st.errors == errs + 1, "error not counted");
  test_vr_query(vr, sv[1]);
  wmtr_host_set_vr(H, NULL);
  wmtr_vr_destroy(vr);
  close(sv[1]);
  [tex[0] release]; [tex[1] release]; [ev release];
  printf("vr: submits=%llu sent=%llu dropped=%llu released=%llu swapchains=%llu\n", st.submits, st.sent, st.dropped, st.released, st.swapchains);
}

/* WMTR_VR_FD (steamac-vm's attach path): one link per process (a dup of the launcher's socketpair end, one
 * VRL_HELLO) shared by every context: a second context (the game after Proton's steam.exe did VR_Init) uses the
 * same link instead of being refused; the last context closes its dup, leaving the launcher's end open. */
static void *pages(uint64_t n);
/* an idle context: its own ring blob (ctx), nothing else */
static void *idle_blob_ptr(void *c, uint32_t b, uint64_t *s) { if (b) return NULL; *s = WMTR_RING_BLOB_BYTES; return c; }
static void t_wake(void *c, uint32_t s);
static const struct wmtr_host_ops idle_ops = {idle_blob_ptr, t_wake, NULL, NULL, NULL};
static struct wmtr_host *idle_host(void) {
  struct wmtr_ring *R = pages(WMTR_RING_BLOB_BYTES);
  R->magic = WMTR_RING_MAGIC; R->version = WMTR_VERSION;
  return wmtr_host_create(R, &idle_ops, R);
}
static void test_vr_fd(void) {
  char name[64]; snprintf(name, sizeof name, "com.steamac.vrhost.fdtest.%d", (int)getpid());
  mach_port_t port;
  mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port);
  mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND);
  CHECK(bootstrap_register2(bootstrap_port, name, port, 0) == KERN_SUCCESS, "bootstrap_register2");
  int sv[2]; socketpair(AF_UNIX, SOCK_DGRAM, 0, sv);
  char fd[16]; snprintf(fd, sizeof fd, "%d", sv[0]);
  setenv("WMTR_VR_FD", fd, 1); setenv("WMTR_VR_MACH_NAME", name, 1);
  union { struct vrl_header h; struct vrl_hello hello; uint8_t raw[1024]; } u;
  struct wmtr_host *a = idle_host();
  CHECK(vr_recv(sv[1], &u, sizeof u, 2000) > 0 && u.h.type == VRL_HELLO, "WMTR_VR_FD: first context sent no VRL_HELLO");
  struct wmtr_host *b = idle_host();
  CHECK(vr_recv(sv[1], &u, sizeof u, 300) <= 0, "WMTR_VR_FD: second context opened a second link");
  /* the second context answers VR queries from the shared link (the refused one had no link: hello failed) */
  union { struct svr_hello_req q; struct svr_hello_rep r; } hb = {.q = {{SVR_HELLO, sizeof hb.q}, SVR_VERSION, 1, "test"}};
  CHECK(wmtr_host_vr(b) && wmtr_host_vr(b) == wmtr_host_vr(a), "WMTR_VR_FD: second context has no VR link");
  CHECK(wmtr_vr_query(wmtr_host_vr(b), &hb, sizeof hb) == 0 && hb.r.h.op == SVR_HELLO, "WMTR_VR_FD: second context's hello");
  wmtr_host_destroy(a);
  memset(&hb, 0, sizeof hb);
  hb.q = (struct svr_hello_req){{SVR_HELLO, sizeof hb.q}, SVR_VERSION, 1, "test"};
  CHECK(wmtr_vr_query(wmtr_host_vr(b), &hb, sizeof hb) == 0 && hb.r.h.op == SVR_HELLO,
        "WMTR_VR_FD: link closed while second context was still alive");
  wmtr_host_destroy(b);
  CHECK(fcntl(sv[0], F_GETFD) != -1, "WMTR_VR_FD: launcher's end closed");
  struct wmtr_host *c = idle_host();
  CHECK(vr_recv(sv[1], &u, sizeof u, 2000) > 0 && u.h.type == VRL_HELLO,
        "WMTR_VR_FD: new context did not reattach after the last old context ended");
  CHECK(wmtr_host_vr(c) != NULL, "WMTR_VR_FD: link gone after its first contexts ended");
  /* the host's answer to VRL_HELLO (its state) is on its way when a relaunched game's runtime says hello: the
   * hello must carry the headset, not "no headset, 0x0" */
  int host_fd = sv[1];
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_MSEC), dispatch_get_global_queue(0, 0), ^{
    struct vrl_state st = {{VRL_STATE, sizeof st}, 1, 1832, 1920, 72.0f, 0.065f, {{-0.9f, 0.8f, 0.85f, -0.85f}, {-0.8f, 0.9f, 0.85f, -0.85f}},
                           VRL_PROFILE_INDEX, 0, "Quest 3"};
    send(host_fd, &st, sizeof st, 0);
  });
  memset(&hb, 0, sizeof hb);
  hb.q = (struct svr_hello_req){{SVR_HELLO, sizeof hb.q}, SVR_VERSION, 1, "test"};
  CHECK(wmtr_vr_query(wmtr_host_vr(c), &hb, sizeof hb) == 0 && hb.r.connected && hb.r.eye_width == 1832 && hb.r.eye_height == 1920,
        "WMTR_VR_FD: hello right after reattach: connected %u, %ux%u", hb.r.connected, hb.r.eye_width, hb.r.eye_height);
  wmtr_host_destroy(c);
  /* no context for a while: the host's per-frame packets fill the socket. The next link must still get the host's
   * answer to its hello (sent without waiting, as steamac-vrhost does) */
  struct vrl_timing tm = {{VRL_TIMING, sizeof tm}, 7, 1, 2, 72.0f, 0};
  int filled = 0;
  while (send(sv[1], &tm, sizeof tm, MSG_DONTWAIT) == (ssize_t)sizeof tm && filled < 1000000) filled++;
  CHECK(filled > 0 && filled < 1000000, "WMTR_VR_FD: could not fill the link socket (%d)", filled);
  struct wmtr_host *d = idle_host();
  CHECK(vr_next(sv[1], VRL_HELLO, &u, sizeof u), "WMTR_VR_FD: no VRL_HELLO over a full socket");
  /* the host's answer to that hello was lost (not sent here): the runtime's hello asks again and gets the state */
  dispatch_async(dispatch_get_global_queue(0, 0), ^{
    union { struct vrl_header h; uint8_t raw[1024]; } again;
    if (!vr_next(host_fd, VRL_HELLO, &again, sizeof again)) return;
    struct vrl_state st2 = {{VRL_STATE, sizeof st2}, 1, 2000, 2100, 90.0f, 0.065f, {{-0.9f, 0.8f, 0.85f, -0.85f}, {-0.8f, 0.9f, 0.85f, -0.85f}},
                            VRL_PROFILE_INDEX, 0, "Quest 3"};
    send(host_fd, &st2, sizeof st2, MSG_DONTWAIT);
  });
  memset(&hb, 0, sizeof hb);
  hb.q = (struct svr_hello_req){{SVR_HELLO, sizeof hb.q}, SVR_VERSION, 1, "test"};
  CHECK(wmtr_vr_query(wmtr_host_vr(d), &hb, sizeof hb) == 0 && hb.r.connected && hb.r.eye_width == 2000,
        "WMTR_VR_FD: host state lost after the hello (connected %u, %ux%u)", hb.r.connected, hb.r.eye_width, hb.r.eye_height);
  wmtr_host_destroy(d);
  unsetenv("WMTR_VR_FD"); unsetenv("WMTR_VR_MACH_NAME");
  close(sv[0]); close(sv[1]);
  printf("vr fd attach: ok\n");
}

static char frames_path[64];
/* SVR_FRAME cadence across headset connect / disconnect / reconnect (live 2026-10-17: VRChat started without a
 * headset ran ~9050 locally paced frames; after the reconnect the host pacer restarted at id 1 and the guest was
 * told to wake ~9000 frames later, i.e. froze). Each step: ids grow, wake-up within two frames of now. */
static void test_vr_cadence(void) {
  const int64_t P = 11111111; /* 90 Hz */
  struct wmtr_vr_cadence c = {0};
  int64_t now = 1000000000000ll, wake, disp;
  uint64_t last = 0, id;
  unsigned flags;
  int bad = 0;
#define STEP(hid, hwake) do { \
    flags = wmtr_vr_frame_cadence(&c, (hid), (hwake), (hwake) + 2 * P, last, now, P, P, &id, &wake, &disp); \
    if (id <= last || wake > now + 2 * P || wake < now - 2 * P || disp < wake) bad++; \
    last = id; now += P; } while (0)
  for (int i = 0; i < 9050; i++) STEP(0, 0);                 /* game started, no headset ever connected */
  CHECK(bad == 0 && last == 9050, "no-headset cadence: %d bad, last %llu", bad, (unsigned long long)last);
  for (uint64_t h = 1; h <= 300; h++) STEP(h, now + P / 2);  /* headset connects: pacer ids from 1 */
  CHECK(bad == 0 && last == 9350, "connect: %d bad, last %llu", bad, (unsigned long long)last);
  CHECK(wake == now - P + P / 2, "connect: host wake not used");
  for (int i = 0; i < 500; i++) STEP(300, now - 3 * P - i * P); /* disconnect: the host's last timing goes stale */
  CHECK(bad == 0 && last == 9850, "disconnect: %d bad, last %llu", bad, (unsigned long long)last);
  for (uint64_t h = 1; h <= 300; h++) STEP(h, now + P / 3);  /* reconnect: pacer restarts at 1 again */
  CHECK(bad == 0 && last == 10150, "reconnect: %d bad, last %llu", bad, (unsigned long long)last);
  CHECK(wake == now - P + P / 3, "reconnect: host wake not used");
  STEP(9999, now + 500 * P); /* a timing far ahead is clamped */
  CHECK(bad == 0, "far-ahead timing: wake %lld ms ahead", (long long)((wake - now + P) / 1000000));
#undef STEP
  printf("vr cadence: no headset / connect / disconnect / reconnect / far-ahead ok\n");

  /* Spacewarp: the pacer releases a frame every other display period. In between the guest gets a local frame due
   * at the pacer's next wake-up, flagged so that it waits for that frame instead of rendering an extra one. */
  struct wmtr_vr_cadence s = {0};
  int64_t t = now, hw = 0;
  uint64_t hid = 0, g = 0, pacer = 0, local_live = 0;
  bad = 0;
  for (int i = 0; i < 600; i++, t += P) {
    if (i % 2 == 0) hid++, hw = t;
    flags = wmtr_vr_frame_cadence(&s, hid, hw, hw + 2 * P, g, t, P, 2 * P, &id, &wake, &disp);
    if (i % 2 == 0) {
      pacer += flags == (WMTR_VR_FRAME_FROM_PACER | WMTR_VR_FRAME_PACER_LIVE) && wake == hw;
      g = id; /* the guest renders the pacer's frames only */
    } else {
      local_live += flags == WMTR_VR_FRAME_PACER_LIVE && wake == hw + 2 * P && disp >= wake && id == g + 1;
    }
  }
  CHECK(pacer == 300 && local_live == 300, "spacewarp: pacer frames %llu/300, due local frames %llu/300",
        (unsigned long long)pacer, (unsigned long long)local_live);
  /* the pacer holds its next frame (GPU behind): once it is overdue the local frame wakes now, still flagged live */
  flags = wmtr_vr_frame_cadence(&s, hid, hw, hw + 2 * P, g, hw + 3 * P, P, 2 * P, &id, &wake, &disp);
  CHECK(flags == WMTR_VR_FRAME_PACER_LIVE && wake == hw + 3 * P, "held pacer: flags %u wake %+lld ns", flags,
        (long long)(wake - hw - 3 * P));
  /* and it comes: the pacer's frame, the next id */
  flags = wmtr_vr_frame_cadence(&s, hid + 1, hw + 3 * P, hw + 5 * P, g, hw + 3 * P + 100000, P, 2 * P, &id, &wake, &disp);
  CHECK(flags == (WMTR_VR_FRAME_FROM_PACER | WMTR_VR_FRAME_PACER_LIVE) && id == g + 1 && wake == hw + 3 * P,
        "held pacer frame: flags %u id %+lld", flags, (long long)(id - g));
  g = id, hw += 3 * P;
  /* a GPU-bound game: the host holds the next timing for a 60 ms frame (5+ periods), the guest is still told to wait */
  flags = wmtr_vr_frame_cadence(&s, hid + 1, hw, hw + 2 * P, g, hw + 60000000, P, 2 * P, &id, &wake, &disp);
  CHECK(flags == WMTR_VR_FRAME_PACER_LIVE && id == g + 1, "held 60 ms: flags %u", flags);
  /* a guest that does not wait for the pacer (it sleeps until each frame's wake-up and asks again right after)
   * while the next pacer frame is overdue: one frame a period, not a burst all due now (vr_e2e: four frames in 80 us
   * overran the producer's ring of three eye textures) */
  {
    int64_t q = hw + 60000000, prev = wake;
    int spaced = 0;
    for (int k = 0; k < 4; k++) {
      flags = wmtr_vr_frame_cadence(&s, hid + 1, hw, hw + 2 * P, g, q, P, 2 * P, &id, &wake, &disp);
      spaced += flags == WMTR_VR_FRAME_PACER_LIVE && id == g + 1 && wake >= prev + P;
      prev = wake, g = id;
      q = (wake > q ? wake : q) + 10000;
    }
    CHECK(spaced == 4, "local frames while the pacer is live: %d of 4 a period apart", spaced);
  }
  /* the pacer stopped (headset gone): after WMTR_VR_PACER_LIVE_NS the guest is no longer told to wait */
  flags = wmtr_vr_frame_cadence(&s, hid + 1, hw, hw + 2 * P, g, hw + WMTR_VR_PACER_LIVE_NS + 1, P, 2 * P, &id, &wake, &disp);
  CHECK(flags == 0 && id == g + 1, "stopped pacer: flags %u", flags);
  /* an older host (no render divisor): due one display period after its last frame */
  struct wmtr_vr_cadence o = {0};
  wmtr_vr_frame_cadence(&o, 7, t, t + 2 * P, 0, t, P, P, &id, &wake, &disp);
  flags = wmtr_vr_frame_cadence(&o, 7, t, t + 2 * P, id, t + P / 2, P, P, &id, &wake, &disp);
  CHECK(flags == WMTR_VR_FRAME_PACER_LIVE && wake == t + P, "divisor 1: flags %u wake %+lld ns", flags,
        (long long)(wake - t - P));
  printf("vr cadence: spacewarp / held pacer / stopped pacer / divisor 1 ok\n");
}

/* ---------------- hostile requests (a guest that writes the ring itself) ---------------- */
/* One raw record built here, not by the client: header fields, relocs, outs and payload exactly as given. Sent
 * on reply slot 60 (no client thread uses it); returns the reply status, *out_size the reply's size. */
#define RAW_SLOT 60
static uint32_t
raw_request(uint16_t call, uint32_t params_size, uint32_t payload_size, const uint32_t *relocs, uint16_t n_reloc,
            const struct wmtr_out *outs, uint16_t n_out, const void *payload, uint32_t payload_bytes, uint32_t *out_size) {
  struct wmtr_ring *R = blob_base[0];
  uint8_t *data = (uint8_t *)R + WMTR_RING_DATA_OFFSET;
  struct wmtr_slot *slot = (struct wmtr_slot *)((uint8_t *)R + WMTR_SLOTS_OFFSET) + RAW_SLOT;
  struct wmtr_req_ext hdr = {0};
  hdr.h.call = call; hdr.h.flags = WMTR_F_SYNC; hdr.h.slot = RAW_SLOT; hdr.h.params_size = params_size;
  hdr.h.seq = slot->done_seq + 1;
  hdr.n_reloc = n_reloc; hdr.n_out = n_out; hdr.payload_size = payload_size;
  uint32_t poff = wmtr_req_payload_offset(&hdr);
  uint32_t total = WMTR_ALIGN8(poff + payload_bytes);
  hdr.h.size = total;
  while (__atomic_load_n(&R->tail, __ATOMIC_ACQUIRE) != __atomic_load_n(&R->head, __ATOMIC_ACQUIRE)) sched_yield(); /* the client's own requests are consumed */
  uint64_t head = __atomic_load_n(&R->head, __ATOMIC_RELAXED);
  uint32_t pos = (uint32_t)(head % WMTR_RING_BYTES), to_end = WMTR_RING_BYTES - pos;
  if (to_end < total) {
    struct wmtr_req w = {0}; w.size = to_end; w.flags = WMTR_F_WRAP;
    if (to_end >= sizeof w) memcpy(data + pos, &w, sizeof w);
    head += to_end; pos = 0;
  }
  uint8_t *dst = data + pos;
  memset(dst, 0, total);
  memcpy(dst, &hdr, sizeof hdr);
  memcpy(dst + sizeof hdr, relocs, 4u * n_reloc);
  memcpy(dst + sizeof hdr + 4u * n_reloc, outs, sizeof *outs * n_out);
  memcpy(dst + poff, payload, payload_bytes);
  __atomic_store_n(&R->head, head + total, __ATOMIC_RELEASE);
  wmtr_host_kick(H);
  while (__atomic_load_n(&slot->done_seq, __ATOMIC_ACQUIRE) < hdr.h.seq) sched_yield();
  if (out_size) *out_size = slot->out_size;
  return slot->status;
}

/* Every size, offset and reference in a request is the guest's. Before the checks each of these wrote or read
 * host memory outside the request (32-bit wrap-around, or sizes larger than the reply slot / the arena blob). */
static void
test_hostile_requests(id<MTLDevice> dev) {
  { /* a ring blob smaller than the ring layout: the executor would read and write past it */
    uint64_t sz = WMTR_RING_BLOB_BYTES;
    void *small = pages(sz);
    ((struct wmtr_ring *)small)->magic = WMTR_RING_MAGIC; ((struct wmtr_ring *)small)->version = WMTR_VERSION;
    void *save_b = blob_base[0]; uint64_t save_s = blob_size[0];
    blob_base[0] = small; blob_size[0] = WMTR_PAGE;
    struct wmtr_host *hs = wmtr_host_create(small, &host_ops, NULL);
    CHECK(hs == NULL, "executor started on a %u-byte ring blob", WMTR_PAGE);
    if (hs) wmtr_host_destroy(hs);
    blob_base[0] = save_b; blob_size[0] = save_s;
    free(small);
  }
  const uint32_t inval = 0xC000000D;
  struct wmtr_slot *slots = (struct wmtr_slot *)((uint8_t *)blob_base[0] + WMTR_SLOTS_OFFSET);
  uint64_t payload[64] = {0};
  uint32_t out = 0;
  /* reloc offset near 4 GiB: offset + 8 wrapped below payload_size, the host rewrote 8 bytes 4 GiB away */
  uint32_t far = 0xfffffffcu;
  CHECK(raw_request(39, 16, 64, &far, 1, NULL, 0, payload, 64, NULL) == inval, "reloc offset wrap accepted");
  /* payload_size near 4 GiB: poff + payload_size wrapped below the record size */
  uint32_t r0 = 0;
  CHECK(raw_request(39, 16, 0xfffffff8u, &r0, 1, NULL, 0, payload, 64, NULL) == inval, "payload size wrap accepted");
  /* output range near 4 GiB: off + size wrapped, the reply copied from 4 GiB past the payload */
  struct wmtr_out wrap = {0xffffff00u, 0x200};
  uint32_t st = raw_request(39, 16, 64, NULL, 0, &wrap, 1, payload, 64, &out);
  CHECK(out <= 16, "wrapped output range copied (%u bytes, status %x)", out, st);
  /* params larger than a reply slot: the reply overwrote the next slot (and past the ring blob for the last) */
  static uint8_t big[WMTR_SLOT_BYTES + 4096];
  memset(slots[RAW_SLOT + 1].data, 0x5a, 64);
  st = raw_request(39, sizeof big, sizeof big, NULL, 0, NULL, 0, big, sizeof big, &out);
  CHECK(st == inval && out == 0, "params past the reply slot: status %x, %u bytes", st, out);
  CHECK(slots[RAW_SLOT + 1].data[0] == 0x5a && slots[RAW_SLOT + 1].data[63] == 0x5a, "next reply slot overwritten");
  /* params shorter than the call's struct: the implementation read and wrote past the request */
  CHECK(raw_request(8, 0, 0, NULL, 0, NULL, 0, NULL, 0, NULL) == inval, "short params accepted");
  /* newBuffer over arena memory longer than the blob: the NoCopy MTLBuffer reached host memory past it */
  uint32_t blob = 0;
  for (uint32_t b = 1; b < WMTR_MAX_BLOBS && !blob; b++) if (blob_base[b]) blob = b;
  CHECK(blob != 0, "no arena blob to test with");
  if (blob) {
    struct { struct unixcall_mtldevice_newbuffer p; struct WMTBufferInfo info; } nb;
    memset(&nb, 0, sizeof nb);
    nb.p.device = (obj_handle_t)dev;
    nb.p.info.ptr = (void *)(uintptr_t)(WMTR_REF_EXTRA | sizeof nb.p);
    nb.info.length = blob_size[blob] + WMTR_PAGE;
    nb.info.options = WMTResourceStorageModeShared;
    nb.info.memory.ptr = (void *)(uintptr_t)(WMTR_REF_ARENA | (uint64_t)blob << 32);
    uint32_t rel[2] = {offsetof(struct unixcall_mtldevice_newbuffer, info), sizeof nb.p + offsetof(struct WMTBufferInfo, memory)};
    st = raw_request(18, sizeof nb.p, sizeof nb, rel, 2, NULL, 0, &nb, sizeof nb, NULL);
    CHECK(st == inval, "newBuffer past its arena blob: status %x", st);
    nb.info.length = WMTR_PAGE; /* the same request inside the blob still works */
    st = raw_request(18, sizeof nb.p, sizeof nb, rel, 2, NULL, 0, &nb, sizeof nb, &out);
    CHECK(st == 0, "newBuffer inside its arena blob: status %x", st);
    /* kept alive: its deallocator would hand the client a free range the client never allocated */
  }
}

/* section 9: a stop marker for a listener, written to the event ring the way the host's push_event writes it */
static void ring_push_stop(uint64_t listener) {
  struct wmtr_ring *R = blob_base[0];
  uint64_t head = R->event_head;
  R->event_ring[head % WMTR_EVENT_RING] = (struct wmtr_event){listener, 0};
  __atomic_store_n(&R->event_head, head + 1, __ATOMIC_RELEASE);
}

/* section 9: a listener thread (call 109) until it returns */
struct listener_run { uint64_t id; volatile int done; };
static void *listener_thread(void *arg) {
  struct listener_run *l = arg;
  struct unixcall_generic_obj_noret p = {.handle = l->id};
  remote(109, &p);
  __atomic_store_n(&l->done, 1, __ATOMIC_RELEASE);
  return NULL;
}

int main(void) {
  @autoreleasepool {
    test_vr_cadence();
    snprintf(frames_path, sizeof frames_path, "/tmp/wmtr_frames_%d.csv", (int)getpid());
    unlink(frames_path);
    setenv("WMTR_FRAMES", frames_path, 1);
    setenv("WMTR_ARENA_TRIM_MS", "300", 1); /* section 7 */
    char stats_path[] = "/tmp/wmtr_callstats_XXXXXX";
    close(mkstemp(stats_path));
    /* WMTR_TEST_TRIGGER=1: statistics turned on at runtime through the trigger file instead of the environment */
    int trigger_mode = getenv("WMTR_TEST_TRIGGER") != NULL;
    char trigger_path[64];
    snprintf(trigger_path, sizeof trigger_path, "/tmp/wmtr_trigger_%d", (int)getpid());
    if (trigger_mode) {
      unsetenv("WMTR_CALLSTATS");
      setenv("WMTR_CALLSTATS_TRIGGER", trigger_path, 1);
      setenv("WMTR_CALLSTATS_POLL_MS", "20", 1);
      FILE *tf = fopen(trigger_path, "w");
      fprintf(tf, "%s\n", stats_path);
      fclose(tf);
    } else {
      setenv("WMTR_CALLSTATS", stats_path, 1);
    }
    /* 1. output buffer through a uint64 pointer field */
    char a[32] = {0}, b[32] = {0};
    struct unixcall_nsstring_getcstring pa = {(obj_handle_t)"metal string", (uint64_t)(uintptr_t)a, sizeof a, 4, 0}, pb = pa;
    pb.buffer_ptr = (uint64_t)(uintptr_t)b;
    native(8, &pa); remote(8, &pb);
    CHECK(!strcmp(a, b) && pb.ret == 1 && pb.buffer_ptr == (uint64_t)(uintptr_t)b, "getCString: '%s' vs '%s'", a, b);
    if (trigger_mode) usleep(200000); /* the first call started the statistics thread; it sees the trigger */

    /* 2. C-string input in a uint64 arg, value result */
    struct unixcall_generic_obj_uint64_obj_ret fa = {5, (uint64_t)(uintptr_t)"vertex_main", 0}, fb = fa;
    native(26, &fa); remote(26, &fb);
    CHECK(fa.ret == fb.ret, "newFunction ret %llu vs %llu", fa.ret, fb.ret);

    /* 3. command list with embedded pointers (async call, then a sync call orders it) */
    struct WMTViewport vps[3] = {{0, 0, 640, 480, 0, 1}, {0, 0, 320, 240, 0, 1}, {0, 0, 7, 7, 0, 1}};
    uint8_t bytes[300]; for (int i = 0; i < 300; i++) bytes[i] = (uint8_t)(i * 13);
    struct wmtcmd_render_setviewports cv = {0}; cv.type = WMTRenderCommandSetViewports; cv.viewports.ptr = vps; cv.viewport_count = 3;
    struct wmtcmd_render_setbytes cbytes = {0}; cbytes.type = WMTRenderCommandSetFragmentBytes; cbytes.bytes.ptr = bytes; cbytes.length = 300; cbytes.index = 2;
    struct wmtcmd_base nop = {0}; nop.type = WMTRenderCommandNop;
    cv.next.ptr = &cbytes; cbytes.next.ptr = &nop; nop.next.ptr = NULL;
    struct unixcall_generic_obj_cmd_noret ce = {0x1234, {&cv}};
    native(38, &ce);
    uint64_t n_sum = encode_sum; uint32_t n_cmds = encode_cmds, n_vp = encode_vp;
    encode_sum = 0; encode_cmds = 0; encode_vp = 0;
    remote(38, &ce);
    remote(26, &fb); /* sync: the async encode before it has executed */
    CHECK(n_sum == encode_sum && n_cmds == encode_cmds && n_vp == encode_vp, "encode sum %llu/%llu cmds %u/%u vp %u/%u",
          n_sum, encode_sum, n_cmds, encode_cmds, n_vp, encode_vp);

    /* 3b. a command list longer than any fixed relocation budget (DXMT batches ~100+ draws per call) */
    {
      enum { N = 2000 };
      static struct wmtcmd_render_setbytes cmds[N]; static uint8_t payload[N][16];
      for (int i = 0; i < N; i++) {
        memset(&cmds[i], 0, sizeof cmds[i]); cmds[i].type = WMTRenderCommandSetFragmentBytes;
        for (int k = 0; k < 16; k++) payload[i][k] = (uint8_t)(i + k);
        cmds[i].bytes.ptr = payload[i]; cmds[i].length = 16; cmds[i].next.ptr = i + 1 < N ? &cmds[i + 1] : NULL;
      }
      struct unixcall_generic_obj_cmd_noret cl = {0x1234, {&cmds[0]}};
      encode_sum = 0; encode_cmds = 0; native(38, &cl);
      uint64_t s1 = encode_sum; uint32_t c1 = encode_cmds;
      encode_sum = 0; encode_cmds = 0; NTSTATUS st = remote(38, &cl); remote(26, &fb);
      CHECK(st == 0 && s1 == encode_sum && c1 == encode_cmds, "long list st=%x sum %llu/%llu cmds %u/%u", st, s1, encode_sum, c1, encode_cmds);
    }
    /* 3c. zero-length output array (SM50GetArgumentsInfo of a shader without constant buffers) */
    {
      struct MTL_SM50_SHADER_ARGUMENT none[1];
      struct sm50_get_arguments_info_params ga = {(sm50_shader_t)0x77, none, none};
      NTSTATUS st = remote(88, &ga);
      CHECK(st == 0 && ga.constant_buffers == none, "zero-length output st=%x", st);
    }

    /* 4. large input (arena staging) and large output (arena) */
    uint32_t W = 1024, Hh = 512; uint8_t *src = malloc(W * 4 * Hh), *o1 = malloc(W * 4 * Hh), *o2 = malloc(W * 4 * Hh);
    for (uint32_t i = 0; i < W * 4 * Hh; i++) src[i] = (uint8_t)(i ^ (i >> 9));
    struct unixcall_mtltexture_replaceregion rr = {0}; rr.texture = 0x9000; rr.size = (struct WMTSize){W, Hh, 1};
    rr.data.ptr = src; rr.bytes_per_row = W * 4; rr.level = 3;
    native(45, &rr); uint64_t n_rs = replace_sum; replace_sum = 0;
    remote(45, &rr); remote(26, &fb);
    CHECK(n_rs == replace_sum, "replaceRegion checksum %llu vs %llu", n_rs, replace_sum);
    rr.data.ptr = o1; native(145, &rr); rr.data.ptr = o2; remote(145, &rr);
    CHECK(!memcmp(o1, o2, W * 4 * Hh) && rr.data.ptr == o2, "getBytes output differs");

    /* 5. newBuffer: client arena memory backs a real MTLBuffer; CPU writes are GPU-visible
          (blit to a private buffer and back); release returns the range through the free queue */
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    struct WMTBufferInfo bi = {100000, WMTResourceStorageModeShared, {NULL}, 0};
    struct unixcall_mtldevice_newbuffer nb = {(obj_handle_t)dev, {&bi}, 0};
    remote(18, &nb);
    CHECK(nb.ret && bi.memory.ptr && bi.gpu_address, "newBuffer ret %llx mem %p gpu %llx", nb.ret, bi.memory.ptr, bi.gpu_address);
    if (nb.ret && bi.memory.ptr) {
      id<MTLBuffer> buf = (id<MTLBuffer>)nb.ret;
      memset(bi.memory.ptr, 0x5a, 100000);
      id<MTLBuffer> tmp = [dev newBufferWithLength:100000 options:MTLResourceStorageModeShared];
      id<MTLCommandQueue> q = [dev newCommandQueue];
      id<MTLCommandBuffer> cb = [q commandBuffer];
      id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
      [be copyFromBuffer:buf sourceOffset:0 toBuffer:tmp destinationOffset:0 size:100000];
      [be fillBuffer:buf range:NSMakeRange(0, 64) value:0x11];
      [be endEncoding]; [cb commit]; [cb waitUntilCompleted];
      CHECK(((uint8_t *)tmp.contents)[99999] == 0x5a, "GPU did not see client writes");
      CHECK(((uint8_t *)bi.memory.ptr)[10] == 0x11, "client did not see GPU writes");
      [tmp release]; [q release];
      struct wmtr_ring *R = blob_base[0];
      uint64_t fh = R->free_head;
      obj_handle_t h = nb.ret;
      remote(1, &h); remote(26, &fb);
      for (int i = 0; i < 1000 && R->free_head == fh; i++) usleep(1000);
      CHECK(R->free_head == fh + 1, "buffer range not returned (free_head %llu)", R->free_head);
      /* the range comes back for the next buffer of that size: it reads as zeros, as a new Metal buffer does */
      void *old = bi.memory.ptr;
      struct WMTBufferInfo bi2 = {100000, WMTResourceStorageModeShared, {NULL}, 0};
      struct unixcall_mtldevice_newbuffer nb2 = {(obj_handle_t)dev, {&bi2}, 0};
      remote(18, &nb2);
      int nonzero = 0;
      for (int i = 0; bi2.memory.ptr && i < 100000; i++) nonzero += ((uint8_t *)bi2.memory.ptr)[i] != 0;
      CHECK(nb2.ret && bi2.memory.ptr == old && !nonzero, "reused arena range: same %d, %d nonzero bytes", bi2.memory.ptr == old, nonzero);
      if (nb2.ret) { obj_handle_t h2 = nb2.ret; remote(1, &h2); remote(26, &fb); }
    }
    /* 6. caller-placed memory (DXMT CpuPlaced): initial bytes kept, pointer replaced by arena memory */
    {
      uint8_t *own; posix_memalign((void **)&own, 16384, 65536); memset(own, 0x3c, 65536);
      struct WMTBufferInfo ci = {65536, WMTResourceStorageModeShared, {own}, 0};
      struct unixcall_mtldevice_newbuffer cb2 = {(obj_handle_t)dev, {&ci}, 0};
      remote(18, &cb2);
      CHECK(cb2.ret && ci.memory.ptr && ci.memory.ptr != own && ((uint8_t *)ci.memory.ptr)[65535] == 0x3c,
            "caller-placed buffer ret %llx mem %p", cb2.ret, ci.memory.ptr);
      free(own);
    }
    /* 7. after a peak, idle arena blobs beyond the 128 MiB reserve go back to the host once they have
          been idle for WMTR_ARENA_TRIM_MS; blobs reused within that time are kept */
    {
      enum { NB = 8 };
      struct wmtr_ring *R = blob_base[0];
      uint64_t a0 = arena_bytes();
      obj_handle_t bh[NB];
      for (int i = 0; i < NB; i++) {
        struct WMTBufferInfo pi = {60u << 20, WMTResourceStorageModeShared, {NULL}, 0};
        struct unixcall_mtldevice_newbuffer pb = {(obj_handle_t)dev, {&pi}, 0};
        remote(18, &pb);
        bh[i] = pb.ret;
        if (pi.memory.ptr) memset(pi.memory.ptr, i + 1, 60u << 20);
      }
      uint64_t a_peak = arena_bytes(), fp_peak = footprint();
      CHECK(bh[NB - 1] && a_peak >= a0 + (NB - 1) * (60ull << 20), "peak: %llu arena MiB", a_peak >> 20);
      uint64_t fh = R->free_head;
      for (int i = 0; i < NB; i++) remote(1, &bh[i]);
      remote(26, &fb);
      for (int i = 0; i < 2000 && R->free_head < fh + NB; i++) usleep(1000);
      remote(26, &fb); /* takes the frees: the blobs are idle, but not for long enough yet */
      CHECK(n_blob_released == 0 && arena_bytes() == a_peak, "released %d blobs before the idle time", n_blob_released);
      usleep(400000);
      remote(26, &fb);
      uint64_t a_after = arena_bytes(), fp_after = footprint();
      printf("arena trim: arena %llu -> %llu MiB, footprint %llu -> %llu MiB, %d blobs released\n",
             a_peak >> 20, a_after >> 20, fp_peak >> 20, fp_after >> 20, n_blob_released);
      CHECK(a_after <= a0 + (128ull << 20), "arena kept %llu MiB after the peak (before %llu MiB)", a_after >> 20, a0 >> 20);
      CHECK(fp_after + (256ull << 20) <= fp_peak, "footprint %llu -> %llu MiB", fp_peak >> 20, fp_after >> 20);
      /* the arena still works: a released blob number is reused */
      struct WMTBufferInfo ri = {100u << 20, WMTResourceStorageModeShared, {NULL}, 0};
      struct unixcall_mtldevice_newbuffer rb = {(obj_handle_t)dev, {&ri}, 0};
      remote(18, &rb);
      CHECK(rb.ret && ri.memory.ptr, "newBuffer after trim");
      if (rb.ret) { memset(ri.memory.ptr, 7, 100u << 20); obj_handle_t h = rb.ret; remote(1, &h); }
    }
    /* 7b. more NoCopy frees than the free ring holds, with no client allocation to drain it (quit/logout:
          Metal runs the deallocator inside the release call the client waits on). The executor must queue
          them instead of waiting, and hand every range back as the client drains at its next sync call. */
    {
      enum { N = WMTR_FREE_RING + 512 };
      obj_handle_t bh[N];
      int nbuf = 0;
      struct wmtr_ring *R = blob_base[0];
      for (int i = 0; i < N; i++) {
        struct WMTBufferInfo bi = {WMTR_PAGE, WMTResourceStorageModeShared, {NULL}, 0};
        struct unixcall_mtldevice_newbuffer nb = {(obj_handle_t)dev, {&bi}, 0};
        remote(18, &nb);
        if (!nb.ret || !bi.memory.ptr) { CHECK(nb.ret, "burst: newBuffer %d", i); break; }
        bh[nbuf++] = nb.ret;
      }
      CHECK(nbuf == N, "burst: %d of %d buffers", nbuf, (int)N);
      uint64_t h0 = R->free_head;
      atomic_store_explicit(&burst_done, 0, memory_order_relaxed);
      pthread_t wd;
      if (pthread_create(&wd, NULL, burst_watchdog, NULL) == 0) pthread_detach(wd);
      for (int i = 0; i < nbuf; i++) remote(1, &bh[i]); /* async: no allocation or sync call drains the ring */
      /* a sync call drains the ring and the host moves queued frees into it before handling its request */
      for (int i = 0; i < 8 && __atomic_load_n(&R->free_head, __ATOMIC_ACQUIRE) - h0 < (uint64_t)nbuf; i++) {
        struct unixcall_generic_obj_uint64_ret q = {0};
        remote(39, &q);
        usleep(1000);
      }
      uint64_t fh_after = __atomic_load_n(&R->free_head, __ATOMIC_ACQUIRE);
      CHECK(fh_after - h0 == (uint64_t)nbuf, "burst: %llu of %d frees delivered",
            (unsigned long long)(fh_after - h0), nbuf);
      CHECK(fh_after - __atomic_load_n(&R->free_tail, __ATOMIC_ACQUIRE) <= WMTR_FREE_RING, "free ring overrun: %llu entries",
            (unsigned long long)(fh_after - __atomic_load_n(&R->free_tail, __ATOMIC_ACQUIRE)));
      atomic_store_explicit(&burst_done, 1, memory_order_relaxed);
    }
    test_vr(dev);
    test_vr_fd();
    /* 8. client-assigned handles: a frame's pool + encoder creations do not wait for the host (one sync call
          apart from the calls that return values); each use reaches the host after its creation and gets the object;
          a failed creation makes the calls using its handle no-ops. WMTR_CLIENT_HANDLES=0: every creation waits. */
    {
      int on = !getenv("WMTR_CLIENT_HANDLES") || atoi(getenv("WMTR_CLIENT_HANDLES"));
      struct wmtr_host_stats s0, s1;
      wmtr_host_get_stats(H, &s0);
      n_enc_log = 0;
      struct unixcall_generic_obj_ret pool = {0};
      remote(10, &pool);
      struct unixcall_generic_obj_ret ar = {0};
      remote(53, &ar); /* autoreleased into the pool */
      struct WMTRenderPassInfo rpi; memset(&rpi, 0, sizeof rpi); rpi.render_target_width = 640;
      struct unixcall_generic_obj_uint64_obj_ret re = {0x77, (uint64_t)(uintptr_t)&rpi, 0}, ce = {0x77, 1, 0}, bad = {0x77, 99, 0};
      struct unixcall_generic_obj_obj_ret be = {0x77, 0};
      remote(32, &re);
      struct unixcall_generic_obj_noret end = {re.ret}; remote(33, &end);
      remote(31, &ce);
      struct unixcall_generic_obj_cmd_noret enc = {ce.ret, {NULL}}; remote(37, &enc);
      end.handle = ce.ret; remote(33, &end);
      remote(30, &be);
      end.handle = be.ret; remote(33, &end);
      remote(31, &bad); /* fails on the host */
      enc.encoder = bad.ret; remote(37, &enc);
      end.handle = bad.ret; remote(33, &end);
      obj_handle_t ph = pool.ret;
      int alive_in_pool = 0;
      struct unixcall_generic_obj_uint64_ret q = {0}; remote(39, &q); /* sync: all of the above has executed */
      alive_in_pool = probe_alive;
      remote(1, &ph);
      remote(39, &q);
      wmtr_host_get_stats(H, &s1);
      uint64_t waits = s1.sync_requests - s0.sync_requests;
      CHECK(waits == (on ? 3u : 8u), "pool+encoders: %llu sync requests (want %d)", waits, on ? 3 : 8); /* 53 and 39 twice */
      CHECK(pool.ret && re.ret && ce.ret && be.ret && (on ? bad.ret != 0 : bad.ret == 0), "handles %llx %llx %llx %llx %llx",
            pool.ret, re.ret, ce.ret, be.ret, bad.ret);
      CHECK(alive_in_pool && !probe_alive, "pool handle: object alive in pool %d, after release %d", alive_in_pool, probe_alive);
      /* host order: 32 r, 33 r, 31 c, 37 c, 33 c, 30 b, 33 b, 31 0 (failed; its uses are skipped) */
      static const uint64_t want[8] = {32, 33, 31, 37, 33, 30, 33, 31};
      int ok = n_enc_log == (on ? 8 : 10);
      for (int i = 0; ok && i < 8; i++) ok = enc_log[i][0] == want[i];
      ok = ok && enc_log[0][1] && enc_log[1][1] == enc_log[0][1] && enc_log[3][1] == enc_log[2][1] &&
           enc_log[4][1] == enc_log[2][1] && enc_log[6][1] == enc_log[5][1] && enc_log[7][1] == 0;
      CHECK(ok, "encoder order/objects: %d log entries", n_enc_log);
      CHECK(end.handle == bad.ret, "the caller's receiver handle was changed to %llx", end.handle);
    }
    { /* 24, 40, 41: answers that cannot change are asked of the host once (a sync call each time without the cache) */
      struct wmtr_host_stats s0, s1;
      wmtr_host_get_stats(H, &s0);
      align_asked = 0; dim_asked[0] = dim_asked[1] = 0;
      struct unixcall_generic_obj_uint64_uint64_ret a1 = {0x77, 70, 0}, a2 = a1, a3 = {0x77, 80, 0}, a4 = {0x78, 70, 0};
      remote(24, &a1); remote(24, &a2); remote(24, &a3); remote(24, &a4);
      CHECK(a1.ret == 16 * 71 + 0x77 && a2.ret == a1.ret && a3.ret == 16 * 81 + 0x77 && a4.ret == 16 * 71 + 0x78,
            "alignment %llu %llu %llu %llu", a1.ret, a2.ret, a3.ret, a4.ret);
      CHECK(align_asked == 3, "alignment asked of the host %llu times, want 3 (device, format pairs)", align_asked);
      NSObject *tex = [[NSObject alloc] init]; [tex retain]; /* two references: the release below drops one */
      new_tex_handle = (uint64_t)(uintptr_t)tex;
      struct WMTTextureInfo ti; memset(&ti, 0, sizeof ti); ti.pixel_format = 70; ti.width = 640; ti.height = 480;
      struct unixcall_mtldevice_newtexture nt = {.device = 0x77, .info = {&ti}};
      remote(21, &nt);
      struct unixcall_generic_obj_uint64_ret w = {nt.ret, 0}, h = {nt.ret, 0}, w2 = w, h2 = h;
      remote(40, &w); remote(41, &h); remote(40, &w2); remote(41, &h2);
      CHECK(nt.ret == new_tex_handle && w.ret == 640 && h.ret == 480 && w2.ret == 640 && h2.ret == 480, "texture size %llu x %llu, %llu x %llu", w.ret, h.ret, w2.ret, h2.ret);
      CHECK(dim_asked[0] == 1 && dim_asked[1] == 1, "texture size asked %llu/%llu times, want 1/1", dim_asked[0], dim_asked[1]);
      /* the handle is released: the next object at that address has another size */
      tex_w = 1280; tex_h = 720;
      obj_handle_t th = nt.ret;
      remote(1, &th);
      struct unixcall_generic_obj_uint64_ret w3 = {nt.ret, 0}, h3 = {nt.ret, 0};
      remote(40, &w3); remote(41, &h3);
      CHECK(w3.ret == 1280 && h3.ret == 720 && dim_asked[0] == 2 && dim_asked[1] == 2, "after release: %llu x %llu (asked %llu/%llu)", w3.ret, h3.ret, dim_asked[0], dim_asked[1]);
      /* a creation that returns the handle again is a new texture */
      tex_w = 320; tex_h = 200;
      remote(21, &nt);
      struct unixcall_generic_obj_uint64_ret w4 = {nt.ret, 0}, h4 = {nt.ret, 0};
      remote(40, &w4); remote(41, &h4);
      CHECK(w4.ret == 320 && h4.ret == 200, "after re-creation: %llu x %llu", w4.ret, h4.ret);
      /* a released device forgets its alignments */
      NSObject *dev = [[NSObject alloc] init]; [dev retain];
      struct unixcall_generic_obj_uint64_uint64_ret d1 = {(uint64_t)(uintptr_t)dev, 70, 0}, d2 = d1, d3 = d1;
      uint64_t before = align_asked;
      remote(24, &d1); remote(24, &d2);
      obj_handle_t dh = (uint64_t)(uintptr_t)dev;
      remote(1, &dh);
      remote(24, &d3);
      CHECK(align_asked - before == 2 && d3.ret == d1.ret, "alignment after the device's release: asked %llu times, want 2", align_asked - before);
      wmtr_host_get_stats(H, &s1);
      [tex release]; [dev release];
      CHECK(s1.sync_requests - s0.sync_requests == align_asked + dim_asked[0] + dim_asked[1] + 2, "sync requests %llu, host asked %llu + %llu + %llu + 2 creations",
            s1.sync_requests - s0.sync_requests, align_asked, dim_asked[0], dim_asked[1]);
    }
    { /* 11: a command buffer's creation does not wait either; its uses reach the host after it and get the object, a failed
          creation makes its uses no-ops. WMTR_CLIENT_HANDLES=0: the creation waits. */
      int on = !getenv("WMTR_CLIENT_HANDLES") || atoi(getenv("WMTR_CLIENT_HANDLES"));
      struct wmtr_host_stats s0, s1;
      wmtr_host_get_stats(H, &s0);
      n_enc_log = 0;
      struct unixcall_generic_obj_obj_ret cb = {0x97, 0}, bad = {0x98, 0};
      remote(11, &cb);
      struct unixcall_generic_obj_noret end = {cb.ret}; remote(33, &end); /* any call with the buffer as receiver */
      remote(11, &bad);
      end.handle = bad.ret; remote(33, &end);
      struct unixcall_generic_obj_uint64_ret q = {0}; remote(39, &q); /* sync: all of the above has executed */
      wmtr_host_get_stats(H, &s1);
      CHECK(s1.sync_requests - s0.sync_requests == (on ? 1u : 3u), "command buffers: %llu sync requests (want %d)",
            s1.sync_requests - s0.sync_requests, on ? 1 : 3);
      CHECK(cb.ret && (on ? bad.ret != 0 : bad.ret == 0), "command buffer handles %llx %llx", cb.ret, bad.ret);
      /* host order: 11 ok, 33 on it, 11 fails (its use is skipped) */
      int ok = n_enc_log == (on ? 3 : 4) && enc_log[0][0] == 11 && enc_log[0][1] && enc_log[1][0] == 33 && enc_log[1][1] == enc_log[0][1] &&
               enc_log[2][0] == 11 && enc_log[2][1] == 0;
      if (!on) ok = n_enc_log == 4 && enc_log[3][0] == 33 && enc_log[3][1] == 0;
      CHECK(ok, "command buffer order/objects: %d log entries", n_enc_log);
      CHECK(end.handle == bad.ret, "the caller's receiver handle was changed to %llx", end.handle);
    }
    { /* published display setting (WMTR_VERSION 4): DXMT asks WMTQueryDisplaySettingForLayer before every present.
         The host stores the answer for the presenting layer in the ring after each present; from then on the
         question is no round trip, and a change of the display shows after the next present. Another layer, and
         WMTR_PUBLISHED_STATE=0, ask the host. */
      int on = !getenv("WMTR_PUBLISHED_STATE") || atoi(getenv("WMTR_PUBLISHED_STATE"));
      id<MTLCommandQueue> q = [dev newCommandQueue];
      NSObject *layer = [[NSObject alloc] init], *other = [[NSObject alloc] init];
      FakeDrawable *drawable = [[FakeDrawable alloc] init]; drawable->fakeLayer = layer;
      struct WMTHDRMetadata m;
      struct unixcall_query_display_setting_for_layer dq;
      struct unixcall_generic_obj_uint64_ret flush = {0};
      struct wmtr_host_stats s0, s1;
      #define ASK(l) (memset(&dq, 0, sizeof dq), memset(&m, 0xee, sizeof m), dq.layer = (obj_handle_t)(l), dq.hdr_metadata.ptr = &m, remote(101, &dq))
      #define ANSWER(v, l) (dq.version == (v) && (uint32_t)dq.colorspace == ((v) & 1) && dq.edr_value.maximum_edr_color_component_value == (v) * 0.5f && \
                            dq.edr_value.maximum_potential_edr_color_component_value == 16.0f && m.max_mastering_luminance == 1000 + (v) && \
                            m.white_point[1] == (uint16_t)(obj_handle_t)(l) && m.max_content_light_level == 0 && dq.layer == (obj_handle_t)(l))
      display_asked = 0;
      CHECK(ASK(layer) == 0 && ANSWER(3u, layer) && display_asked == 1, "display setting before a present: asked %d", display_asked);
      struct unixcall_generic_obj_obj_noret present = {.handle = (obj_handle_t)[q commandBuffer], .arg = (obj_handle_t)drawable};
      remote(47, &present); remote(39, &flush); /* the present has executed (and asked for the layer once) */
      int host_side = display_asked;
      wmtr_host_get_stats(H, &s0);
      for (int frame = 0; frame < 100; frame++) CHECK(ASK(layer) == 0 && ANSWER(3u, layer), "published display setting, frame %d", frame);
      wmtr_host_get_stats(H, &s1);
      CHECK(display_asked - host_side == (on ? 0 : 100) && s1.sync_requests - s0.sync_requests == (on ? 0u : 100u),
            "100 display questions: %d reached the host, %llu round trips", display_asked - host_side, s1.sync_requests - s0.sync_requests);
      /* display_publish is throttled to >= 500ms on the same layer unless invalidated */
      host_side = display_asked;
      display_now = 8;
      present.handle = (obj_handle_t)[q commandBuffer];
      present.arg = (obj_handle_t)drawable; remote(48, &present); remote(39, &flush);
      CHECK(display_asked == host_side, "display_publish throttled within 500ms: asked %d != %d", display_asked, host_side);
      CHECK(ASK(layer) == 0 && ANSWER(on ? 3u : 8u, layer), "display setting within 500ms: version %llu", dq.version);
      if (!on) host_side = display_asked;
      usleep(510000);
      present.handle = (obj_handle_t)[q commandBuffer];
      present.arg = (obj_handle_t)drawable; remote(48, &present); remote(39, &flush);
      CHECK(display_asked == host_side + 1, "display_publish refreshed after 500ms: asked %d != %d", display_asked, host_side + 1);
      CHECK(ASK(layer) == 0 && ANSWER(8u, layer), "display setting after 500ms: version %llu", dq.version);
      /* WMTUpdateDisplaySetting changes it at once: the client asks the host until the next present */
      struct WMTHDRMetadata um = {0};
      struct unixcall_update_display_setting upd = {.display_id = 1, .colorspace = (enum WMTColorSpace)1, .hdr_metadata = {&um}};
      struct unixcall_generic_obj_uint64_ret slow = {0};
      remote(42, &slow); /* the executor is busy: only the client's count of updates can tell the setting is stale */
      remote(100, &upd);
      host_side = display_asked;
      CHECK(ASK(layer) == 0 && ANSWER(5u, layer) && display_asked == host_side + 1, "after WMTUpdateDisplaySetting: version %llu, asked %d",
            dq.version, display_asked - host_side);
      CHECK(ASK(layer) == 0 && ANSWER(5u, layer) && display_asked == host_side + 2, "until the next present: asked %d", display_asked - host_side);
      present.handle = (obj_handle_t)[q commandBuffer];
      remote(47, &present); remote(39, &flush);
      host_side = display_asked;
      CHECK(ASK(layer) == 0 && ANSWER(5u, layer) && display_asked == host_side + (on ? 0 : 1), "published again after the present");
      /* ReleaseMetalView: the layer's address may come back for another view */
      struct unixcall_generic_obj_noret rv = {.handle = 0x9999};
      remote(73, &rv); remote(39, &flush);
      host_side = display_asked;
      CHECK(ASK(layer) == 0 && ANSWER(5u, layer) && display_asked == host_side + 1, "after ReleaseMetalView: asked %d", display_asked - host_side);
      display_now = 8;
      present.handle = (obj_handle_t)[q commandBuffer];
      remote(47, &present); remote(39, &flush);
      CHECK(ASK(layer) == 0 && ANSWER(8u, layer), "republished: version %llu", dq.version);
      /* a layer that has not presented last is not answered from another's setting */
      host_side = display_asked;
      CHECK(ASK(other) == 0 && ANSWER(8u, other) && display_asked == host_side + 1, "another layer: asked %d", display_asked - host_side);
      drawable->fakeLayer = other;
      present.handle = (obj_handle_t)[q commandBuffer];
      remote(47, &present); remote(39, &flush);
      host_side = display_asked;
      CHECK(ASK(other) == 0 && ANSWER(8u, other) && display_asked == host_side + (on ? 0 : 1), "the other layer after its present");
      CHECK(ASK(layer) == 0 && ANSWER(8u, layer) && display_asked == host_side + (on ? 1 : 2), "the first layer after the other's present");
      /* a drawable without a layer (nil drawable frames are skipped before) publishes nothing */
      drawable->fakeLayer = nil;
      display_now = 9;
      present.handle = (obj_handle_t)[q commandBuffer];
      remote(47, &present); remote(39, &flush);
      CHECK(ASK(other) == 0 && ANSWER(on ? 8u : 9u, other), "after a present without a layer: version %llu", dq.version);
      #undef ASK
      #undef ANSWER
      [drawable release]; [layer release]; [other release]; [q release];
    }
    { /* published command buffer state (WMTR_VERSION 4): what DXMT asks about each command chunk -- status, wait,
         status -- is one round trip (the wait) while the buffer runs and none once the host has reported it
         finished. WMTR_PUBLISHED_STATE=0 or WMTR_CLIENT_HANDLES=0: every question reaches the host. */
      int on = (!getenv("WMTR_CLIENT_HANDLES") || atoi(getenv("WMTR_CLIENT_HANDLES"))) && (!getenv("WMTR_PUBLISHED_STATE") || atoi(getenv("WMTR_PUBLISHED_STATE")));
      id<MTLCommandQueue> q = [dev newCommandQueue];
      id<MTLSharedEvent> ev = [dev newSharedEvent];
      struct wmtr_host_stats s0, s1;
      struct unixcall_generic_obj_uint64_ret flush = {0};
      for (int round = 0; round < 2; round++) { /* 0: the buffer finishes before it is waited for; 1: while */
        struct unixcall_generic_obj_obj_ret cb = {(obj_handle_t)q, 0};
        remote(11, &cb);
        struct unixcall_generic_obj_uint64_ret status = {cb.ret, 99};
        atomic_store(&cb_status_asked, 0); atomic_store(&cb_waits, 0);
        /* not committed: only the host knows */
        CHECK(remote(14, &status) == 0 && status.ret == MTLCommandBufferStatusNotEnqueued && atomic_load(&cb_status_asked) == 1,
              "status before commit %llu, asked %d", status.ret, atomic_load(&cb_status_asked));
        struct unixcall_generic_obj_obj_uint64_noret wait_ev = {cb.ret, (obj_handle_t)ev, ev.signaledValue + 1};
        remote(102, &wait_ev); /* MTLCommandBuffer_encodeWaitForEvent: the buffer cannot finish before the signal */
        struct unixcall_generic_obj_noret commit = {cb.ret};
        remote(12, &commit);
        remote(39, &flush); /* sync: the commit has executed */
        wmtr_host_get_stats(H, &s0);
        atomic_store(&cb_status_asked, 0);
        status.ret = 99;
        CHECK(remote(14, &status) == 0 && status.ret == (on ? MTLCommandBufferStatusCommitted : status.ret) && status.ret < MTLCommandBufferStatusCompleted,
              "status of a running buffer %llu", status.ret);
        CHECK(atomic_load(&cb_status_asked) == (on ? 0 : 1), "status of a running buffer asked the host %d times", atomic_load(&cb_status_asked));
        struct unixcall_generic_obj_noret wait = {cb.ret};
        if (round == 0) {
          ev.signaledValue += 1;
          if (on) { /* the completed handler publishes the final status: no request involved */
            for (int i = 0; i < 5000 && status.ret < MTLCommandBufferStatusCompleted; i++) { usleep(1000); remote(14, &status); }
            CHECK(status.ret == MTLCommandBufferStatusCompleted && atomic_load(&cb_status_asked) == 0,
                  "finished buffer: status %llu, host asked %d times", status.ret, atomic_load(&cb_status_asked));
          }
          remote(13, &wait);
          if (on) CHECK(atomic_load(&cb_waits) == 0, "waiting for a finished buffer reached the host %d times", atomic_load(&cb_waits));
        } else {
          pthread_t th; pthread_create(&th, NULL, signal_later, ev);
          remote(13, &wait); /* blocks in the host until the signal */
          pthread_join(th, NULL);
          CHECK(atomic_load(&cb_waits) == 1, "waiting for a running buffer reached the host %d times", atomic_load(&cb_waits));
        }
        status.ret = 99;
        remote(14, &status);
        CHECK(status.ret == MTLCommandBufferStatusCompleted, "status after the wait %llu", status.ret);
        wmtr_host_get_stats(H, &s1);
        if (on) {
          CHECK(atomic_load(&cb_status_asked) == 0, "status after the wait asked the host %d times", atomic_load(&cb_status_asked));
          CHECK(s1.sync_requests - s0.sync_requests == (uint64_t)round, "command chunk %d: %llu round trips (want %d)", round,
                s1.sync_requests - s0.sync_requests, round);
        } else
          CHECK(s1.sync_requests - s0.sync_requests >= 3, "state off: %llu round trips (want status, wait, status)", s1.sync_requests - s0.sync_requests);
        CHECK(wait.handle == cb.ret && status.handle == cb.ret, "the caller's receiver handle was changed");
      }
      [ev release]; [q release];
    }
    { /* drawable texture sideband on nextDrawable (call 67 -> 66): 0 extra round trips when published,
         updates when a recycled drawable carries a new texture, and falls back when WMTR_PUBLISHED_STATE=0. */
      int on = !getenv("WMTR_PUBLISHED_STATE") || atoi(getenv("WMTR_PUBLISHED_STATE"));
      NSObject *tex1 = [[NSObject alloc] init], *tex2 = [[NSObject alloc] init];
      FakeDrawable *drawable = [[FakeDrawable alloc] init];
      drawable->fakeTexture = tex1;
      next_drawable_obj = drawable;
      struct wmtr_host_stats s0, s1;
      struct unixcall_generic_obj_obj_ret nd = {.handle = 0x99, .ret = 0};
      CHECK(remote(67, &nd) == 0 && nd.ret == (obj_handle_t)drawable, "nextDrawable 1");
      atomic_store(&drawable_tex_asked, 0);
      wmtr_host_get_stats(H, &s0);
      struct unixcall_generic_obj_obj_ret dt = {.handle = nd.ret, .ret = 0};
      CHECK(remote(66, &dt) == 0 && dt.ret == (obj_handle_t)tex1, "drawable texture 1: %llx", dt.ret);
      struct unixcall_generic_obj_obj_ret dt_nil = {.handle = 0, .ret = 0x123};
      CHECK(remote(66, &dt_nil) == 0 && dt_nil.ret == 0, "nil drawable texture: %llx", dt_nil.ret);
      wmtr_host_get_stats(H, &s1);
      CHECK(atomic_load(&drawable_tex_asked) == (on ? 0 : 2) && s1.sync_requests - s0.sync_requests == (on ? 0u : 2u),
            "drawable texture queries: host %d, sync %llu", atomic_load(&drawable_tex_asked), s1.sync_requests - s0.sync_requests);
      /* same drawable address recycled with a different texture */
      drawable->fakeTexture = tex2;
      nd.ret = 0;
      CHECK(remote(67, &nd) == 0 && nd.ret == (obj_handle_t)drawable, "nextDrawable 2");
      dt.ret = 0;
      CHECK(remote(66, &dt) == 0 && dt.ret == (obj_handle_t)tex2, "recycled drawable texture: %llx", dt.ret);
      next_drawable_obj = nil;
      [drawable release]; [tex1 release]; [tex2 release];
    }
    struct wmtr_host_stats st; wmtr_host_get_stats(H, &st);
    printf("requests=%llu sync=%llu bytes=%llu\n", st.requests, st.sync_requests, st.bytes);
    { /* an autoreleased result outside any client pool must outlive the request (DXMT reads it next) */
      struct unixcall_generic_obj_ret ar = {0};
      remote(53, &ar);
      struct unixcall_generic_obj_uint64_ret pf3 = {0}; remote(39, &pf3);
      CHECK(ar.ret && probe_alive, "autoreleased result without a pool was freed with the request");
    }
    { /* D3D12 pipelines pass serialized root signatures through SM50Compile's argument list */
      uint8_t rs1[300], rs2[77]; for (int i = 0; i < 300; i++) rs1[i] = (uint8_t)(i * 7 + 1); for (int i = 0; i < 77; i++) rs2[i] = (uint8_t)(i ^ 0x5a);
      struct SM50_SHADER_ROOT_SIGNATURE_DATA r2 = {.next = NULL, .type = SM50_SHADER_ROOT_SIGNATURE2, .bytecode = rs2, .bytecode_length = 77};
      struct SM50_SHADER_ROOT_SIGNATURE_DATA r1 = {.next = &r2, .type = SM50_SHADER_ROOT_SIGNATURE, .bytecode = rs1, .bytecode_length = 300};
      struct SM50_SHADER_COMMON_DATA cm = {0}; cm.next = &r1; cm.type = SM50_SHADER_COMMON;
      sm50_bitcode_t bc = 0; sm50_error_t er = 0;
      struct sm50_compile_params cp = {.shader = 0, .args = &cm, .func_name = "main", .bitcode = &bc, .error = &er};
      native(76, &cp); uint64_t n0 = sm50_rs_sum[0], n1 = sm50_rs_sum[1];
      bc = 0; NTSTATUS st = remote(76, &cp);
      CHECK(st == 0 && bc == (sm50_bitcode_t)(uintptr_t)0x5150 && sm50_rs_len[0] == 300 && sm50_rs_len[1] == 77 &&
            sm50_rs_sum[0] == n0 && sm50_rs_sum[1] == n1, "root signature args: st=%x len %u/%u", st, sm50_rs_len[0], sm50_rs_len[1]);
    }
    { /* a +1 out-error lives exactly as long as the caller holds it: wmtr neither keeps nor drops it */
      struct unixcall_mtldevice_newlibrary nl = {0};
      remote(25, &nl);
      struct unixcall_generic_obj_uint64_ret pf4 = {0}; remote(39, &pf4);
      CHECK(nl.ret_error && err_alive, "out-error freed before its owner released it");
      obj_handle_t eh = nl.ret_error;
      remote(1, &eh);
      remote(39, &pf4);
      CHECK(!err_alive, "out-error still alive after its owner released it (kept by wmtr)");
    }
    { /* WMTR_FRAMES: count a presenting command buffer, not a skipped nil-drawable frame; the columns after the time
         are what the executor did since the previous present (sync requests, compiles started, compiles running,
         executor sleeps, longest synchronous request in us) */
      id<MTLCommandQueue> q = [MTLCreateSystemDefaultDevice() newCommandQueue];
      NSObject *drawable = [[NSObject alloc] init]; /* the loopback present implementation is a no-op */
      id<MTLCommandBuffer> skipped = [q commandBuffer];
      struct unixcall_generic_obj_obj_noret pd = {.handle = (obj_handle_t)skipped, .arg = 0};
      remote(47, &pd);
      [skipped commit]; [skipped waitUntilCompleted];
      void (^present)(void) = ^{
        id<MTLCommandBuffer> cb = [q commandBuffer];
        struct unixcall_generic_obj_obj_noret p = {.handle = (obj_handle_t)cb, .arg = (obj_handle_t)drawable};
        remote(47, &p);
        struct unixcall_generic_obj_uint64_ret pf2 = {0}; remote(39, &pf2); /* the async present is done */
        [cb commit]; [cb waitUntilCompleted];
        usleep(100000); /* completion handlers run after waitUntilCompleted returns */
      };
      present(); /* frame 1: its counters hold everything before it */
      /* frame 2: 3 + 1 + 1 synchronous requests (the compile is one) and the one that ended frame 1's present; 1 compile
         started and done, one slow */
      struct unixcall_generic_obj_uint64_ret v = {0};
      remote(39, &v); remote(39, &v); remote(39, &v); remote(42, &v);
      struct unixcall_mtldevice_newcomputepso pso = {.info = {&pso_info}}; remote(29, &pso);
      present(); /* frame 2; the sync request that ends its present belongs to frame 3 */
      /* frame 3: a compile still running at its present */
      atomic_store(&compile_hold, 1);
      pthread_t ct; pthread_create(&ct, NULL, compile_thread, NULL);
      for (int i = 0; i < 2000 && !atomic_load(&compile_running); i++) usleep(1000);
      present();
      atomic_store(&compile_hold, 0);
      pthread_join(ct, NULL);
      FILE *f = fopen(frames_path, "r"); char line[3][160] = {"", "", ""}; int n = 0; unsigned long long t[3] = {0}, c[3][5] = {{0}};
      while (f && fgets(line[n < 3 ? n : 2], sizeof line[0], f)) {
        if (n < 3) sscanf(line[n], "%llu,%llu,%llu,%llu,%llu,%llu", &t[n], &c[n][0], &c[n][1], &c[n][2], &c[n][3], &c[n][4]);
        n++;
      }
      if (f) fclose(f);
      CHECK(n == 3 && t[0] > 0 && t[1] > t[0] && t[2] > t[1], "WMTR_FRAMES: %d lines, times %llu %llu %llu", n, t[0], t[1], t[2]);
      CHECK(c[1][0] == 6 && c[1][1] == 1 && c[1][2] == 0 && c[1][4] >= 20000 && c[1][4] < 2000000,
            "WMTR_FRAMES frame 2: sync %llu compiles %llu compiling %llu sleeps %llu longest %llu us (want 6 1 0 - >=20000)",
            c[1][0], c[1][1], c[1][2], c[1][3], c[1][4]);
      CHECK(c[2][0] == 2 && c[2][1] == 1 && c[2][2] == 1 && c[2][4] < 20000,
            "WMTR_FRAMES frame 3: sync %llu compiles %llu compiling %llu sleeps %llu longest %llu us (want 2 1 1 - <20000)",
            c[2][0], c[2][1], c[2][2], c[2][3], c[2][4]);
      [drawable release];
      unlink(frames_path);
    }
    { /* views: ReleaseMetalView releases once; views the client never released go on destroy */
      struct unixcall_create_metal_view_from_hwnd v1 = {.hwnd = 1, .device = 2}, v2 = {.hwnd = 3, .device = 2};
      CHECK(remote(72, &v1) == 0 && remote(72, &v2) == 0 && v1.ret_view && v2.ret_view && v1.ret_layer == 0x77,
            "CreateMetalViewFromHWND %llx %llx", v1.ret_view, v2.ret_view);
      struct unixcall_generic_obj_noret r1 = {.handle = v1.ret_view};
      remote(73, &r1);
      remote(73, &r1); /* a second release of the same view is ignored */
      struct unixcall_generic_obj_uint64_ret pf = {0}; remote(39, &pf); /* sync call: the releases above are done */
      CHECK(n_released == 1 && released[0] == v1.ret_view, "ReleaseMetalView: %d releases", n_released);
      /* render-pass profile (rows 220-239, with the statistics): a 4x MSAA pass that stores its samples and
       * resolves, and the GPU time of its committed command buffer */
      id<MTLDevice> pdev = MTLCreateSystemDefaultDevice();
      MTLTextureDescriptor *md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
      md.textureType = MTLTextureType2DMultisample; md.sampleCount = 4; md.usage = MTLTextureUsageRenderTarget; md.storageMode = MTLStorageModePrivate;
      id<MTLTexture> msaa = [pdev newTextureWithDescriptor:md];
      MTLTextureDescriptor *rd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
      rd.usage = MTLTextureUsageRenderTarget; rd.storageMode = MTLStorageModePrivate;
      id<MTLTexture> res = [pdev newTextureWithDescriptor:rd];
      id<MTLCommandQueue> pq = [pdev newCommandQueue];
      id<MTLCommandBuffer> pcb = [pq commandBuffer];
      struct WMTRenderPassInfo pinfo; memset(&pinfo, 0, sizeof pinfo);
      pinfo.colors[0].texture = (obj_handle_t)msaa; pinfo.colors[0].load_action = WMTLoadActionClear;
      pinfo.colors[0].store_action = WMTStoreActionStoreAndMultisampleResolve; pinfo.colors[0].resolve_texture = (obj_handle_t)res;
      struct unixcall_generic_obj_uint64_obj_ret rce = {.handle = (obj_handle_t)pcb, .arg = (uint64_t)(uintptr_t)&pinfo};
      remote(32, &rce);
      struct unixcall_generic_obj_noret cm = {.handle = (obj_handle_t)pcb};
      remote(12, &cm);
      { struct unixcall_generic_obj_uint64_ret q = {0}; remote(39, &q); }
      [pcb waitUntilCompleted];
      usleep(20000); /* the completion handler runs after waitUntilCompleted returns */
      /* A shared-event notification (call 104) queues an event for the client and wakes the embedder while the
       * context lives; one delivered after destroy must do neither, although Metal still owns the copied block. */
      DelayedSharedEvent *late_event = [[DelayedSharedEvent alloc] init];
      struct { MTLSharedEventListener *listener; } late_listener = {nil};
      struct unixcall_mtlsharedevent_setevent late = {
        .shared_event = (obj_handle_t)late_event, .shared_event_listener = (obj_handle_t)&late_listener,
        .value = 1, .event_handle = 0x1234
      };
      CHECK(raw_request(104, sizeof late, sizeof late, NULL, 0, NULL, 0, &late, sizeof late, NULL) == 0,
            "register delayed event notification");
      uint64_t before_wake = __atomic_load_n(&wake_count, __ATOMIC_RELAXED);
      uint64_t before_event = wmtr_host_progress(H, WMTR_EVENT_SLOT);
      [late_event fire];
      CHECK(__atomic_load_n(&wake_count, __ATOMIC_RELAXED) == before_wake + 1 &&
            wmtr_host_progress(H, WMTR_EVENT_SLOT) == before_event + 1, "live event did not wake");
      test_hostile_requests(dev);
      /* shared resources (DXMT's D3D11 MISC_SHARED textures and shared fences): the Mach ports stay in this process,
       * so register/look-up (121/122) work through it, and a port a client passes in must be one the host gave out */
      {
        struct WMTTextureInfo ti = {.pixel_format = 81, .width = 272, .height = 272, .depth = 1, .array_length = 1};
        struct unixcall_mtldevice_newtexture nt = {.device = 0x77}; nt.info.ptr = &ti;
        CHECK(remote(120, &nt) == 0 && ti.mach_port && nt.ret == 0x5000, "newSharedTexture export: port %u", ti.mach_port);
        struct unixcall_bootstrap reg = {0};
        snprintf(reg.name, sizeof reg.name, "DXMT_shared_resource_wmtrtest%d", (int)getpid());
        reg.mach_port = ti.mach_port;
        CHECK(remote(121, &reg) == 0, "WMTBootstrapRegister of an exported port failed");
        struct unixcall_bootstrap dup = reg;
        CHECK(remote(121, &dup) != 0, "WMTBootstrapRegister: a name registered twice");
        struct unixcall_bootstrap look = {0}; memcpy(look.name, reg.name, sizeof look.name);
        CHECK(remote(122, &look) == 0 && look.mach_port == ti.mach_port, "WMTBootstrapLookUp: %u, want %u", look.mach_port, ti.mach_port);
        struct WMTTextureInfo ti2 = ti; ti2.mach_port = look.mach_port;
        struct unixcall_mtldevice_newtexture open = {.device = 0x77}; open.info.ptr = &ti2;
        CHECK(remote(120, &open) == 0 && open.ret == 0x5100 && shared_imported == ti.mach_port, "newSharedTexture import");
        struct unixcall_bootstrap missing = {0}; strcpy(missing.name, "DXMT_shared_resource_never_registered");
        CHECK(remote(122, &missing) != 0 && !missing.mach_port, "WMTBootstrapLookUp of an unknown name succeeded");
        /* ports the host never gave out are refused, so a client cannot publish or open the host's own ports */
        mach_port_t foreign = new_send_port();
        struct unixcall_bootstrap forged = {0}; strcpy(forged.name, "DXMT_shared_resource_forged"); forged.mach_port = foreign;
        CHECK(remote(121, &forged) != 0, "WMTBootstrapRegister of a port the host never gave out");
        struct WMTTextureInfo ti3 = ti; ti3.mach_port = foreign; shared_imported = 0;
        struct unixcall_mtldevice_newtexture fopen_ = {.device = 0x77}; fopen_.info.ptr = &ti3;
        CHECK(remote(120, &fopen_) != 0 && !shared_imported, "newSharedTexture import of a foreign port");
        /* shared fence: the event's port registers and opens the same way */
        struct unixcall_mtlsharedevent_createmachport ep = {.event = 0x88};
        CHECK(remote(123, &ep) == 0 && ep.ret_mach_port, "MTLSharedEvent_createMachPort");
        struct unixcall_bootstrap ereg = {0}; strcpy(ereg.name, "DXMT_shared_resource_fence"); ereg.mach_port = ep.ret_mach_port;
        CHECK(remote(121, &ereg) == 0, "WMTBootstrapRegister of an event port");
        struct unixcall_mtldevice_newsharedeventwithmachport ew = {.device = 0x77, .mach_port = ep.ret_mach_port};
        CHECK(remote(124, &ew) == 0 && ew.ret_event == 0x5200, "newSharedEventWithMachPort");
        struct unixcall_mtldevice_newsharedeventwithmachport ef = {.device = 0x77, .mach_port = foreign};
        CHECK(remote(124, &ef) != 0, "newSharedEventWithMachPort of a foreign port");
        CHECK(wmtr_host_shared_names() == 2, "%u shared names registered, want 2", wmtr_host_shared_names());
        mach_port_mod_refs(mach_task_self(), foreign, MACH_PORT_RIGHT_RECEIVE, -1);
      }
      /* CacheReader_get (116) runs on compile_q so SQLite/CRC reads do not stall the executor. */
      {
        atomic_store(&cache_get_hold, 1);
        pthread_t ct;
        pthread_create(&ct, NULL, cache_get_thread, NULL);
        for (int i = 0; i < 2000 && !atomic_load(&cache_get_running); i++) usleep(1000);
        CHECK(atomic_load(&cache_get_running) == 1, "CacheReader_get did not enter handler");
        struct unixcall_generic_obj_uint64_ret q = {0};
        NTSTATUS qst = remote(39, &q);
        CHECK(qst == 0 && q.ret == 70, "executor stalled while CacheReader_get was in flight");
        atomic_store(&cache_get_hold, 0);
        void *cret = NULL;
        pthread_join(ct, &cret);
        CHECK((NTSTATUS)(intptr_t)cret == 0, "CacheReader_get returned %d", (int)(intptr_t)cret);
      }
      { /* async drawable chain (67 -> 66 -> 32 -> 38 -> 33 -> 47 -> 12 -> 13 -> 14):
           0 sync RPCs per steady-state presenting frame, WMTR_ASYNC_DRAWABLE=0 fallback,
           non-blocking executor during slow nextDrawable, cross-slot pool pop ordering (dec_slot=1),
           mid-flight nil-drawable fallback + recovery, CB slot collision/error safety, and scratch mark. */
        int ch_on = !getenv("WMTR_CLIENT_HANDLES") || atoi(getenv("WMTR_CLIENT_HANDLES"));
        int ps_on = !getenv("WMTR_PUBLISHED_STATE") || atoi(getenv("WMTR_PUBLISHED_STATE"));
        int ad_on = !getenv("WMTR_ASYNC_DRAWABLE") || atoi(getenv("WMTR_ASYNC_DRAWABLE"));
        CAMetalLayer *layer = [[CAMetalLayer layer] retain];
        layer.device = dev;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.drawableSize = CGSizeMake(16, 16);
        layer.maximumDrawableCount = 3;
        id<MTLCommandQueue> real_cb_queue = [dev newCommandQueue];
        /* fresh zero-size layer is not ready -> sync call 67 returns 0 and call 66(0) returns 0 */
        CAMetalLayer *zlayer = [[CAMetalLayer layer] retain];
        zlayer.device = dev;
        zlayer.drawableSize = CGSizeMake(0, 0);
        struct unixcall_generic_obj_obj_ret dz = {(obj_handle_t)zlayer, 0xdead};
        CHECK(remote(67, &dz) == 0 && dz.ret == 0, "zero-size layer nextDrawable returned %llx (want 0)", dz.ret);
        struct unixcall_generic_obj_obj_ret tz = {0, 0xdead};
        CHECK(remote(66, &tz) == 0 && tz.ret == 0, "drawable.texture(0) returned %llx (want 0)", tz.ret);
        [zlayer release];
        /* prime display cache + ready_layers with frame 1 (1 sync call 101 + 1 sync call 67) */
        struct WMTHDRMetadata meta = {0};
        struct unixcall_query_display_setting_for_layer dq = {.layer = (obj_handle_t)layer, .hdr_metadata = {&meta}};
        CHECK(remote(101, &dq) == 0, "prime display cache");
        struct unixcall_generic_obj_ret p1_pool = {0};
        CHECK(remote(10, &p1_pool) == 0 && p1_pool.ret, "frame 1 pool");
        struct unixcall_generic_obj_obj_ret d0 = {(obj_handle_t)layer, 0};
        CHECK(remote(67, &d0) == 0 && d0.ret, "frame 1 nextDrawable");
        struct unixcall_generic_obj_obj_ret t0 = {d0.ret, 0};
        CHECK(remote(66, &t0) == 0 && t0.ret, "frame 1 drawable.texture");
        struct unixcall_generic_obj_obj_ret cb0 = {(obj_handle_t)real_cb_queue, 0};
        CHECK(remote(11, &cb0) == 0 && cb0.ret, "frame 1 cb");
        struct unixcall_generic_obj_obj_noret p0 = {cb0.ret, d0.ret};
        CHECK(remote(47, &p0) == 0, "frame 1 present");
        struct unixcall_generic_obj_noret cm0 = {cb0.ret}, wt0 = {cb0.ret};
        CHECK(remote(12, &cm0) == 0 && remote(13, &wt0) == 0, "frame 1 commit+wait");
        obj_handle_t p1h = p1_pool.ret;
        CHECK(remote(1, &p1h) == 0, "frame 1 pool release");
        { struct unixcall_generic_obj_uint64_ret sync_q = {0}; remote(39, &sync_q); }
        /* steady-state frames 2..4: full present pipeline */
        struct wmtr_host_stats s0, s1;
        wmtr_host_get_stats(H, &s0);
        for (int f = 0; f < 3; f++) {
          atomic_store(&last_next_drawable, 0);
          atomic_store(&last_drawable_tex, 0);
          atomic_store(&last_render_color0_tex, 0);
          atomic_store(&last_present_drawable, 0);
          struct unixcall_generic_obj_ret pool = {0};
          CHECK(remote(10, &pool) == 0 && pool.ret, "steady frame %d pool", f);
          struct unixcall_query_display_setting_for_layer q = {.layer = (obj_handle_t)layer, .hdr_metadata = {&meta}};
          CHECK(remote(101, &q) == 0, "steady frame %d query display", f);
          struct unixcall_generic_obj_obj_ret cb = {(obj_handle_t)real_cb_queue, 0};
          CHECK(remote(11, &cb) == 0 && cb.ret, "steady frame %d cb", f);
          struct unixcall_generic_obj_obj_ret dr = {(obj_handle_t)layer, 0};
          CHECK(remote(67, &dr) == 0 && dr.ret, "steady frame %d nextDrawable", f);
          struct unixcall_generic_obj_obj_ret tx = {dr.ret, 0};
          CHECK(remote(66, &tx) == 0 && tx.ret, "steady frame %d drawable.texture", f);
          struct WMTRenderPassInfo rpi; memset(&rpi, 0, sizeof rpi);
          rpi.render_target_width = 16; rpi.render_target_height = 16;
          rpi.colors[0].texture = tx.ret;
          struct unixcall_generic_obj_uint64_obj_ret enc = {cb.ret, (uint64_t)(uintptr_t)&rpi, 0};
          CHECK(remote(32, &enc) == 0 && enc.ret, "steady frame %d renderEncoder", f);
          struct wmtcmd_base nop = {.type = WMTRenderCommandNop};
          struct unixcall_generic_obj_cmd_noret ecmd = {enc.ret, {&nop}};
          CHECK(remote(38, &ecmd) == 0, "steady frame %d encodeCommands", f);
          struct unixcall_generic_obj_noret end = {enc.ret};
          CHECK(remote(33, &end) == 0, "steady frame %d endEncoding", f);
          struct unixcall_generic_obj_obj_noret pres = {cb.ret, dr.ret};
          CHECK(remote(47, &pres) == 0, "steady frame %d presentDrawable", f);
          struct unixcall_generic_obj_noret cm = {cb.ret};
          CHECK(remote(12, &cm) == 0, "steady frame %d commit", f);
          if (ch_on && ps_on) {
            /* Poll published cb_state in SHM (0 sync round trips) */
            struct unixcall_generic_obj_uint64_ret st = {cb.ret, 0};
            for (int w = 0; w < 5000 && remote(14, &st) == 0 && st.ret < WMTCommandBufferStatusCompleted; w++) usleep(1000);
            CHECK(st.ret == WMTCommandBufferStatusCompleted, "steady frame %d status %llu", f, st.ret);
          } else {
            struct unixcall_generic_obj_noret wt = {cb.ret};
            struct unixcall_generic_obj_uint64_ret st = {cb.ret, 0};
            CHECK(remote(13, &wt) == 0, "steady frame %d wait", f);
            CHECK(remote(14, &st) == 0 && st.ret == WMTCommandBufferStatusCompleted, "steady frame %d status %llu", f, st.ret);
          }
          obj_handle_t ph = pool.ret;
          CHECK(remote(1, &ph) == 0, "steady frame %d pool release", f);
          uint64_t hd = atomic_load(&last_next_drawable), ht = atomic_load(&last_drawable_tex);
          CHECK(hd && (hd & WMTR_REF_MASK) != WMTR_HANDLE_TAG, "resolved drawable %llx", hd);
          if (ps_on && !(ch_on && ad_on)) {
            /* sync nextDrawable sideband answers MetalDrawable_texture without calling f_drawable_tex on host */
            CHECK(ht == 0 && (tx.ret & WMTR_REF_MASK) != WMTR_HANDLE_TAG, "sideband tex %llx (host asked=%llx)", tx.ret, ht);
            CHECK(atomic_load(&last_render_color0_tex) == tx.ret, "render pass color0 %llx != sideband tex %llx",
                  atomic_load(&last_render_color0_tex), tx.ret);
          } else {
            CHECK(ht && (ht & WMTR_REF_MASK) != WMTR_HANDLE_TAG, "resolved texture %llx", ht);
            CHECK(atomic_load(&last_render_color0_tex) == ht, "render pass color0 %llx != drawable tex %llx",
                  atomic_load(&last_render_color0_tex), ht);
          }
          CHECK(atomic_load(&last_present_drawable) == hd, "present drawable %llx != host drawable %llx",
                atomic_load(&last_present_drawable), hd);
        }
        wmtr_host_get_stats(H, &s1);
        { struct unixcall_generic_obj_uint64_ret sync_q = {0}; remote(39, &sync_q); }
        printf("steady-state 3 frames (%s): %llu sync requests\n",
               (ch_on && ps_on && ad_on) ? "async-drawable" : (!ad_on ? "WMTR_ASYNC_DRAWABLE=0" : "fallback"),
               s1.sync_requests - s0.sync_requests);
        if (ch_on && ps_on && ad_on) {
          CHECK(s1.sync_requests - s0.sync_requests == 0,
                "3 full steady-state presenting frames: %llu sync requests (want 0)", s1.sync_requests - s0.sync_requests);
        } else if (ch_on && ps_on && !ad_on) {
          /* WMTR_ASYNC_DRAWABLE=0 preserves sync nextDrawable (1 sync/frame across 3 frames) */
          CHECK(s1.sync_requests - s0.sync_requests == 3,
                "WMTR_ASYNC_DRAWABLE=0 across 3 frames: %llu sync requests (want 3)", s1.sync_requests - s0.sync_requests);
        }
        /* non-blocking present_q + cross-slot autorelease pool pop ordering (dec_slot = 1) */
        if (ch_on && ps_on && ad_on) {
          atomic_store(&drawable_in_flight, 0);
          atomic_store(&drawable_hold, 1);
          struct unixcall_generic_obj_obj_ret cb = {(obj_handle_t)real_cb_queue, 0};
          struct unixcall_generic_obj_obj_ret dr = {(obj_handle_t)layer, 0};
          struct unixcall_generic_obj_obj_ret tx = {0, 0};
          remote(11, &cb);
          remote(67, &dr);
          tx.handle = dr.ret;
          remote(66, &tx);
          struct unixcall_generic_obj_obj_noret pres = {cb.ret, dr.ret};
          struct unixcall_generic_obj_noret cm = {cb.ret};
          remote(47, &pres);
          remote(12, &cm);
          for (int i = 0; i < 2000 && !atomic_load(&drawable_in_flight); i++) usleep(1000);
          CHECK(atomic_load(&drawable_in_flight) == 1, "async nextDrawable did not enter present_q");
          /* another untouched thread's sync call 39 completes immediately while present_q is held */
          __block NTSTATUS other_st = -1;
          __block uint64_t other_ret = 0;
          __block _Atomic int other_done = 0;
          dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            struct unixcall_generic_obj_uint64_ret q = {0};
            other_st = remote(39, &q);
            other_ret = q.ret;
            atomic_store(&other_done, 1);
          });
          for (int i = 0; i < 500 && !atomic_load(&other_done); i++) usleep(1000);
          CHECK(atomic_load(&other_done) == 1 && other_st == 0 && other_ret == 70,
                "executor stalled behind blocked async nextDrawable (done=%d st=%x ret=%llu)",
                atomic_load(&other_done), other_st, other_ret);
          /* Scoped present_q tracking: an unrelated slot's pool alloc/drain/sync runs immediately without
             stalling behind slot 0's blocked nextDrawable; only calls referencing slot 0's pending handles defer. */
          atomic_store(&probe_alive, 0);
          __block _Atomic int slotx_alive_after_p1 = -1;
          __block _Atomic int slotx_alive_after_p2 = -1;
          __block _Atomic int slotx_done = 0;
          dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            struct unixcall_generic_obj_ret p1 = {0}, p2 = {0}, ar1 = {0}, ar2 = {0};
            remote(10, &p1);
            remote(53, &ar1);
            struct unixcall_generic_obj_uint64_ret q = {0};
            remote(39, &q);
            obj_handle_t h1 = p1.ret;
            remote(1, &h1);
            remote(10, &p2);
            remote(53, &ar2);
            struct unixcall_generic_obj_uint64_ret q2_sync = {0};
            remote(39, &q2_sync);
            atomic_store(&slotx_alive_after_p1, atomic_load(&probe_alive));
            obj_handle_t h2 = p2.ret;
            remote(1, &h2);
            remote(39, &q);
            atomic_store(&slotx_alive_after_p2, atomic_load(&probe_alive));
            atomic_store(&slotx_done, 1);
          });
          for (int i = 0; i < 500 && !atomic_load(&slotx_done); i++) usleep(1000);
          CHECK(atomic_load(&slotx_done) == 1 && atomic_load(&slotx_alive_after_p1) == 1 &&
                atomic_load(&slotx_alive_after_p2) == 0,
                "unrelated slot stalled or pool broken while nextDrawable held: done=%d p1=%d p2=%d",
                atomic_load(&slotx_done), atomic_load(&slotx_alive_after_p1), atomic_load(&slotx_alive_after_p2));
          /* Cross-slot call referencing pending handle cb.ret defers until present_q finishes */
          __block _Atomic int dep_done = 0;
          dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            struct unixcall_generic_obj_noret dep_wt = {cb.ret};
            remote(13, &dep_wt);
            atomic_store(&dep_done, 1);
          });
          usleep(20000);
          CHECK(atomic_load(&dep_done) == 0, "dependent cross-slot call ran ahead of pending present_q cb");
          atomic_store(&drawable_hold, 0);
          for (int i = 0; i < 2000 && !atomic_load(&dep_done); i++) usleep(1000);
          CHECK(atomic_load(&dep_done) == 1, "dependent cross-slot call did not complete");
          struct unixcall_generic_obj_noret wt = {cb.ret};
          CHECK(remote(13, &wt) == 0, "wait after unblocked present_q");
        }
        /* Blocker 1 regression: Slot 1 waitUntilCompleted (call 13) while Slot 0 holds present_q; Slot 0 then
         * queues 11->17(signal ev)->12 behind Slot 1's 13. present_q must hand 13 off to block_q without deadlocking. */
        if (ch_on && ps_on && ad_on) {
          id<MTLCommandQueue> q_wait = [dev newCommandQueue];
          id<MTLSharedEvent> ev_blk = [dev newSharedEvent];
          struct unixcall_generic_obj_obj_ret cbw = {(obj_handle_t)q_wait, 0};
          CHECK(remote(11, &cbw) == 0 && cbw.ret, "blk1 cb_wait");
          struct unixcall_generic_obj_obj_uint64_noret wv = {cbw.ret, (obj_handle_t)ev_blk, 1};
          remote(102, &wv);
          struct unixcall_generic_obj_noret cmw = {cbw.ret};
          remote(12, &cmw);
          { struct unixcall_generic_obj_uint64_ret sync_q = {0}; remote(39, &sync_q); }
          atomic_store(&drawable_in_flight, 0);
          atomic_store(&drawable_hold, 1);
          struct unixcall_generic_obj_ret pool_b = {0};
          remote(10, &pool_b);
          struct unixcall_generic_obj_obj_ret dr_b = {(obj_handle_t)layer, 0};
          remote(67, &dr_b);
          for (int i = 0; i < 2000 && !atomic_load(&drawable_in_flight); i++) usleep(1000);
          CHECK(atomic_load(&drawable_in_flight) == 1, "blk1 nextDrawable did not enter present_q");
          /* Slot 1 calls waitUntilCompleted on cbw (waiting on ev_blk); enters present_q behind dr_b */
          __block _Atomic int wait_done = 0;
          __block NTSTATUS wait_st = -1;
          dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            struct unixcall_generic_obj_noret wt = {cbw.ret};
            wait_st = remote(13, &wt);
            atomic_store(&wait_done, 1);
          });
          /* Wait for executor to consume Slot 1's call 13 onto present_q, plus exercise cross-slot call 0 */
          usleep(20000);
          __block _Atomic int ret_done = 0;
          __block NTSTATUS ret_st = -1;
          dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            obj_handle_t rh = dr_b.ret;
            ret_st = remote(0, &rh);
            struct unixcall_generic_obj_uint64_ret q = {0};
            remote(39, &q);
            remote(1, &rh);
            remote(39, &q);
            atomic_store(&ret_done, 1);
          });
          usleep(10000);
          /* Slot 0 queues 11->17(ev_blk)->12 behind Slot 1's 13 on present_q */
          struct unixcall_generic_obj_obj_ret cbs = {(obj_handle_t)real_cb_queue, 0};
          remote(11, &cbs);
          struct unixcall_generic_obj_obj_uint64_noret sig = {cbs.ret, (obj_handle_t)ev_blk, 1};
          remote(17, &sig);
          struct unixcall_generic_obj_noret cms = {cbs.ret};
          remote(12, &cms);
          atomic_store(&drawable_hold, 0);
          for (int i = 0; i < 2000 && (!atomic_load(&wait_done) || !atomic_load(&ret_done)); i++) usleep(1000);
          CHECK(atomic_load(&wait_done) == 1 && wait_st == 0 && atomic_load(&ret_done) == 1 && ret_st == 0,
                "present_q vs call 13/call 0 handoff: wait_done=%d st=%x ret_done=%d rst=%x",
                atomic_load(&wait_done), wait_st, atomic_load(&ret_done), ret_st);
          struct unixcall_generic_obj_noret wts = {cbs.ret};
          CHECK(remote(13, &wts) == 0, "wait blk1 signal cb");
          obj_handle_t pbh = pool_b.ret;
          remote(1, &pbh);
          { struct unixcall_generic_obj_uint64_ret sync_q = {0}; remote(39, &sync_q); }
          [ev_blk release];
          [q_wait release];
        }
        /* mid-flight nil drawable transition: forced nil skips present cleanly, clears ready_layers, then recovers */
        atomic_store(&force_nil_drawable, 1);
        uint64_t pres_before = atomic_load(&present_calls);
        {
          struct unixcall_generic_obj_obj_ret cb = {(obj_handle_t)real_cb_queue, 0};
          struct unixcall_generic_obj_obj_ret dr = {(obj_handle_t)layer, 0};
          CHECK(remote(11, &cb) == 0 && remote(67, &dr) == 0, "nil-transition cb+nextDrawable");
          struct unixcall_generic_obj_obj_ret tx = {dr.ret, 0};
          CHECK(remote(66, &tx) == 0, "nil-transition drawable.texture");
          struct WMTRenderPassInfo rpi; memset(&rpi, 0, sizeof rpi);
          rpi.render_target_width = 16; rpi.render_target_height = 16;
          rpi.colors[0].texture = tx.ret;
          struct unixcall_generic_obj_uint64_obj_ret enc = {cb.ret, (uint64_t)(uintptr_t)&rpi, 0};
          CHECK(remote(32, &enc) == 0, "nil-transition renderEncoder");
          struct wmtcmd_base nop = {.type = WMTRenderCommandNop};
          struct unixcall_generic_obj_cmd_noret re_cmd = {enc.ret, {&nop}};
          struct unixcall_generic_obj_obj_noret lbl = {enc.ret, 0};
          struct unixcall_generic_obj_noret end = {enc.ret};
          CHECK(remote(38, &re_cmd) == 0 && remote(86, &lbl) == 0 && remote(33, &end) == 0,
                "nil-transition render skipped encoder calls (38/86/33)");
          if (ch_on && ps_on && ad_on) {
            /* Blocker 3 nil propagation: blit (36), queries (40/41), view (23), temporal scale (58), residency (133) */
            int b_before = atomic_load(&blit_dst_calls), s_before = atomic_load(&scale_calls);
            struct unixcall_generic_obj_obj_ret be = {cb.ret, 0};
            remote(30, &be);
            struct wmtcmd_base bnop = {.type = WMTBlitCommandNop};
            struct wmtcmd_blit_copy_from_buffer_to_texture bc = {
              .type = WMTBlitCommandCopyFromBufferToTexture, .src = 0x77, .dst = tx.ret,
            };
            bnop.next.ptr = &bc;
            struct unixcall_generic_obj_cmd_noret bcmd = {be.ret, {&bnop}};
            CHECK(remote(36, &bcmd) == 0, "nil-transition blit 36");
            struct unixcall_generic_obj_noret bend = {be.ret};
            CHECK(remote(33, &bend) == 0, "nil-transition blit endEncoding");
            struct unixcall_generic_obj_uint64_ret qw = {tx.ret, 99}, qh = {tx.ret, 99};
            CHECK(remote(40, &qw) == 0 && qw.ret == 0 && remote(41, &qh) == 0 && qh.ret == 0,
                  "nil texture width/height (%llu x %llu)", qw.ret, qh.ret);
            struct unixcall_mtltexture_newtextureview tv = {.texture = tx.ret, .ret = 99};
            CHECK(remote(23, &tv) == 0 && tv.ret == 0, "nil texture newTextureView (%llx)", tv.ret);
            struct WMTFXTemporalScalerProps tsp = {0};
            struct unixcall_mtlcommandbuffer_temporal_scale ts = {
              .cmdbuf = cb.ret, .scaler = 0x77, .color = 0x77, .output = tx.ret, .props = {&tsp},
            };
            CHECK(remote(58, &ts) == 0, "nil texture temporalScale");
            obj_handle_t allocs_nil[1] = {tx.ret};
            struct unixcall_mtlresidencyset_addallocations ra_nil = {0x77, {allocs_nil}, 1};
            CHECK(remote(133, &ra_nil) == 0, "nil texture residency add (all nil)");
            obj_handle_t allocs_mix[2] = {tx.ret, 0x77};
            struct unixcall_mtlresidencyset_addallocations ra_mix = {0x77, {allocs_mix}, 2};
            atomic_store(&residency_added, 0);
            CHECK(remote(133, &ra_mix) == 0, "nil texture residency add (mixed)");
            { struct unixcall_generic_obj_uint64_ret sync_q = {0}; remote(39, &sync_q); }
            CHECK(atomic_load(&blit_dst_calls) == b_before && atomic_load(&scale_calls) == s_before &&
                  atomic_load(&residency_added) == 1,
                  "nil propagation counts: blit=%d/%d scale=%d/%d residency=%llu",
                  atomic_load(&blit_dst_calls), b_before, atomic_load(&scale_calls), s_before,
                  atomic_load(&residency_added));
          }
          struct unixcall_generic_obj_obj_noret pres = {cb.ret, dr.ret};
          CHECK(remote(47, &pres) == 0, "nil-transition present");
          struct unixcall_generic_obj_noret cm = {cb.ret}, wt = {cb.ret};
          CHECK(remote(12, &cm) == 0 && remote(13, &wt) == 0, "nil-transition commit+wait");
          struct unixcall_generic_obj_uint64_ret st = {cb.ret, 0};
          CHECK(remote(14, &st) == 0 && st.ret == WMTCommandBufferStatusCompleted, "nil-transition CB status %llu", st.ret);
        }
        CHECK(atomic_load(&present_calls) == pres_before, "nil drawable must skip presentDrawable");
        /* next call 67 while unavailable must now be sync and return 0 (ready_layers cleared) */
        struct unixcall_generic_obj_obj_ret dnil = {(obj_handle_t)layer, 0xdead};
        CHECK(remote(67, &dnil) == 0 && dnil.ret == 0, "post-nil nextDrawable returned %llx (want 0)", dnil.ret);
        /* restore availability and verify recovery + live async 67->66->36 blit translation */
        atomic_store(&force_nil_drawable, 0);
        struct unixcall_generic_obj_ret rpool = {0};
        if (ch_on && ps_on && ad_on) remote(10, &rpool);
        struct unixcall_generic_obj_obj_ret drec = {(obj_handle_t)layer, 0};
        CHECK(remote(67, &drec) == 0 && drec.ret != 0, "recovered nextDrawable failed");
        if (ch_on && ps_on && ad_on) {
          struct unixcall_generic_obj_obj_ret dr_live = {(obj_handle_t)layer, 0};
          CHECK(remote(67, &dr_live) == 0 && (dr_live.ret & WMTR_REF_MASK) == WMTR_HANDLE_TAG, "recovered async 67");
          struct unixcall_generic_obj_obj_ret tx_live = {dr_live.ret, 0};
          CHECK(remote(66, &tx_live) == 0 && (tx_live.ret & WMTR_REF_MASK) == WMTR_HANDLE_TAG, "recovered async 66");
          struct unixcall_generic_obj_obj_ret cb_bl = {(obj_handle_t)real_cb_queue, 0};
          remote(11, &cb_bl);
          struct unixcall_generic_obj_obj_ret be_bl = {cb_bl.ret, 0};
          remote(30, &be_bl);
          atomic_store(&last_blit_dst, 0);
          struct wmtcmd_blit_copy_from_buffer_to_texture bc_live = {
            .type = WMTBlitCommandCopyFromBufferToTexture, .src = 0x77, .dst = tx_live.ret,
          };
          struct unixcall_generic_obj_cmd_noret bcmd_live = {be_bl.ret, {&bc_live}};
          CHECK(remote(36, &bcmd_live) == 0, "live 67->66->36 blit");
          struct unixcall_generic_obj_noret bend_live = {be_bl.ret}, cm_bl = {cb_bl.ret}, wt_bl = {cb_bl.ret};
          remote(33, &bend_live);
          remote(12, &cm_bl);
          CHECK(remote(13, &wt_bl) == 0, "wait live 67->66->36 cb");
          uint64_t bdst = atomic_load(&last_blit_dst);
          CHECK(bdst && (bdst & WMTR_REF_MASK) != WMTR_HANDLE_TAG, "67->66->36 blit dst not translated: %llx", bdst);
          obj_handle_t rph = rpool.ret;
          remote(1, &rph);
          { struct unixcall_generic_obj_uint64_ret sync_q = {0}; remote(39, &sync_q); }
        }
        /* Raw zero-attachment call 32 (render_target_width/height == 0, all textures 0) skips cleanly */
        {
          struct unixcall_generic_obj_ret zpool = {0};
          if (ch_on) CHECK(remote(10, &zpool) == 0 && zpool.ret, "zero-attach pool");
          struct unixcall_generic_obj_obj_ret cb_z = {(obj_handle_t)real_cb_queue, 0};
          CHECK(remote(11, &cb_z) == 0 && cb_z.ret, "zero-attach cb");
          struct WMTRenderPassInfo zinfo; memset(&zinfo, 0, sizeof zinfo);
          struct unixcall_generic_obj_uint64_obj_ret zenc = {cb_z.ret, (uint64_t)(uintptr_t)&zinfo, 0xdead};
          CHECK(remote(32, &zenc) == 0, "raw zero-attach call 32");
          if (ch_on) {
            CHECK((zenc.ret & WMTR_REF_MASK) == WMTR_HANDLE_TAG,
                  "raw zero-attach async call 32 returned %llx (want client handle)", zenc.ret);
            struct wmtcmd_base znop = {.type = WMTRenderCommandNop};
            struct unixcall_generic_obj_cmd_noret zecmd = {zenc.ret, {&znop}};
            struct unixcall_generic_obj_noret zend = {zenc.ret};
            CHECK(remote(38, &zecmd) == 0 && remote(33, &zend) == 0, "raw zero-attach 38/33 skipped cleanly");
          } else {
            CHECK(zenc.ret == 0, "raw zero-attach call 32 returned %llx (want 0)", zenc.ret);
          }
          struct unixcall_generic_obj_noret zcm = {cb_z.ret}, zwt = {cb_z.ret};
          CHECK(remote(12, &zcm) == 0 && remote(13, &zwt) == 0, "zero-attach commit+wait");
          struct unixcall_generic_obj_uint64_ret zst = {cb_z.ret, 0};
          CHECK(remote(14, &zst) == 0 && zst.ret == WMTCommandBufferStatusCompleted,
                "zero-attach CB status %llu", zst.ret);
          if (ch_on) {
            obj_handle_t zph = zpool.ret;
            remote(1, &zph);
            struct unixcall_generic_obj_uint64_ret sync_q = {0};
            remote(39, &sync_q);
          }
        }
        /* VR mirror suppression on BOTH async (WMTR_F_CLIENT_HANDLE) and sync call 67 */
        {
          char mname[64];
          snprintf(mname, sizeof mname, "com.steamac.vrhost.mirrortest.%d", (int)getpid());
          mach_port_t mport = MACH_PORT_NULL;
          mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &mport);
          mach_port_insert_right(mach_task_self(), mport, mport, MACH_MSG_TYPE_MAKE_SEND);
          CHECK(bootstrap_register2(bootstrap_port, mname, mport, 0) == KERN_SUCCESS, "mirror bootstrap_register2");
          int msv[2];
          CHECK(socketpair(AF_UNIX, SOCK_DGRAM, 0, msv) == 0, "mirror socketpair");
          struct wmtr_vr *mvr = wmtr_vr_create(msv[0], mname);
          CHECK(mvr != NULL, "mirror wmtr_vr_create");
          struct vrl_state mst = {{VRL_STATE, sizeof mst}, 1, 1832, 1920, 90.0f, 0.065f,
                                  {{-0.9f, 0.8f, 0.85f, -0.85f}, {-0.8f, 0.9f, 0.85f, -0.85f}},
                                  VRL_PROFILE_INDEX, 0, "MirrorTest"};
          send(msv[1], &mst, sizeof mst, 0);
          MTLTextureDescriptor *mtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:32 height:32 mipmapped:NO];
          mtd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
          id<MTLTexture> mtex = [dev newTextureWithDescriptor:mtd];
          struct WMTVRSubmitInfo msub; memset(&msub, 0, sizeof msub);
          msub.frame_id = 1;
          msub.eye[0] = (struct WMTVREye){(obj_handle_t)mtex, 0, 0, 0, 0, 0, 0};
          msub.eye[1] = (struct WMTVREye){(obj_handle_t)mtex, 0, 0, 0, 0, 0, 0};
          wmtr_host_set_vr(H, mvr);
          CHECK(wmtr_vr_submit(mvr, &msub) == 0, "mirror vr submit");
          for (int w = 0; w < 200 && !wmtr_vr_is_streaming(mvr); w++) usleep(5000);
          CHECK(wmtr_vr_is_streaming(mvr) == 1, "mirror vr must report streaming");

          /* Ensure ready_layers has `layer` set before throttled calls */
          struct unixcall_generic_obj_obj_ret d_first = {(obj_handle_t)layer, 0};
          CHECK(remote(67, &d_first) == 0 && d_first.ret != 0, "mirror initial 67 acquires drawable");
          { struct unixcall_generic_obj_uint64_ret sync_q = {0}; remote(39, &sync_q); }
          /* Confirm ready_layers still contains `layer` */
          int ready_before = 0;
          for (uint32_t i = 0; i < WMTR_READY_LAYERS; i++)
            if (__atomic_load_n(&((struct wmtr_ring *)blob_base[0])->ready_layers[i], __ATOMIC_ACQUIRE) == (uint64_t)(uintptr_t)layer)
              ready_before = 1;
          CHECK(ready_before == 1, "mirror initial 67 keeps layer in ready_layers");

          /* Immediately follow with second call 67 (throttled within 100 ms interval):
           * async (ch_on && ps_on && ad_on) gets known-nil client handle with 0 sync round trips;
           * sync gets ret == 0; NEITHER may clear ready_layers. */
          struct wmtr_host_stats ms0, ms1;
          wmtr_host_get_stats(H, &ms0);
          int pres_m0 = atomic_load(&present_calls);
          struct unixcall_generic_obj_ret mpool = {0};
          CHECK(remote(10, &mpool) == 0 && mpool.ret, "mirror pool");
          struct unixcall_generic_obj_obj_ret mcb = {(obj_handle_t)real_cb_queue, 0};
          CHECK(remote(11, &mcb) == 0 && mcb.ret, "mirror cb");
          struct unixcall_generic_obj_obj_ret mdr = {(obj_handle_t)layer, 0};
          CHECK(remote(67, &mdr) == 0, "mirror throttled 67");
          if (ch_on && ps_on && ad_on) {
            CHECK((mdr.ret & WMTR_REF_MASK) == WMTR_HANDLE_TAG, "mirror throttled async 67 returned handle %llx", mdr.ret);
          } else {
            CHECK(mdr.ret == 0, "mirror throttled sync 67 returned %llx (want 0)", mdr.ret);
          }
          struct unixcall_generic_obj_obj_ret mtx = {mdr.ret, 0};
          CHECK(remote(66, &mtx) == 0, "mirror throttled 66");
          struct WMTRenderPassInfo mrpi; memset(&mrpi, 0, sizeof mrpi);
          mrpi.colors[0].texture = mtx.ret;
          struct unixcall_generic_obj_uint64_obj_ret menc = {mcb.ret, (uint64_t)(uintptr_t)&mrpi, 0};
          CHECK(remote(32, &menc) == 0, "mirror throttled 32");
          struct wmtcmd_base mnop = {.type = WMTRenderCommandNop};
          struct unixcall_generic_obj_cmd_noret mecmd = {menc.ret, {&mnop}};
          struct unixcall_generic_obj_noret mend = {menc.ret};
          CHECK(remote(38, &mecmd) == 0 && remote(33, &mend) == 0, "mirror throttled 38/33");
          struct unixcall_generic_obj_obj_noret mpres = {mcb.ret, mdr.ret};
          CHECK(remote(47, &mpres) == 0, "mirror throttled 47");
          wmtr_host_get_stats(H, &ms1);
          struct unixcall_generic_obj_noret mcm = {mcb.ret}, mwt = {mcb.ret};
          CHECK(remote(12, &mcm) == 0 && remote(13, &mwt) == 0, "mirror throttled commit+wait");
          obj_handle_t mph = mpool.ret;
          remote(1, &mph);
          { struct unixcall_generic_obj_uint64_ret sync_q = {0}; remote(39, &sync_q); }
          CHECK(atomic_load(&present_calls) == pres_m0, "mirror throttled drawable skipped present");
          if (ch_on && ps_on && ad_on) {
            CHECK(ms1.sync_requests - ms0.sync_requests == 0,
                  "mirror throttled async 67->66->32->38->47 sync_requests=%llu (want 0)",
                  ms1.sync_requests - ms0.sync_requests);
          }
          int ready_after = 0;
          for (uint32_t i = 0; i < WMTR_READY_LAYERS; i++)
            if (__atomic_load_n(&((struct wmtr_ring *)blob_base[0])->ready_layers[i], __ATOMIC_ACQUIRE) == (uint64_t)(uintptr_t)layer)
              ready_after = 1;
          CHECK(ready_after == 1, "mirror throttled 67 must NOT clear ready_layers");

          wmtr_host_set_vr(H, NULL);
          wmtr_vr_destroy(mvr);
          close(msv[1]);
          [mtex release];
          mach_port_deallocate(mach_task_self(), mport);
          mach_port_mod_refs(mach_task_self(), mport, MACH_PORT_RIGHT_RECEIVE, -1);
          { struct unixcall_generic_obj_uint64_ret sync_q = {0}; remote(39, &sync_q); }
        }
        /* CB slot collision + out-of-order publish + failed CB error publish safety */
        if (ch_on && ps_on) {
          id<MTLCommandQueue> q2 = [dev newCommandQueue];
          id<MTLSharedEvent> cev = [dev newSharedEvent];
          struct unixcall_generic_obj_obj_ret cb1 = {(obj_handle_t)real_cb_queue, 0};
          CHECK(remote(11, &cb1) == 0 && cb1.ret, "collision cb1");
          struct unixcall_generic_obj_obj_uint64_noret wev = {cb1.ret, (obj_handle_t)cev, 1};
          remote(102, &wev);
          struct unixcall_generic_obj_noret cm1 = {cb1.ret};
          remote(12, &cm1);
          /* advance next_cb_handle by WMTR_CB_STATES so cb2 collides with cb1's cb_state index;
             use dummy probe queue 0x97 so we do not exhaust Metal's 64-uncommitted-CB queue semaphore */
          struct unixcall_generic_obj_ret cpool = {0};
          for (uint32_t i = 0; i < WMTR_CB_STATES - 1; i++) {
            if ((i & 63) == 0) {
              if (cpool.ret) { obj_handle_t ch = cpool.ret; remote(1, &ch); }
              remote(10, &cpool);
            }
            struct unixcall_generic_obj_obj_ret dummy = {0x97, 0};
            remote(11, &dummy);
          }
          if (cpool.ret) { obj_handle_t ch = cpool.ret; remote(1, &ch); }
          struct unixcall_generic_obj_obj_ret cb2 = {(obj_handle_t)q2, 0};
          CHECK(remote(11, &cb2) == 0 && cb2.ret && WMTR_CB_INDEX(cb2.ret) == WMTR_CB_INDEX(cb1.ret),
                "collision index mismatch %llu vs %llu",
                (unsigned long long)WMTR_CB_INDEX(cb2.ret), (unsigned long long)WMTR_CB_INDEX(cb1.ret));
          struct unixcall_generic_obj_noret cm2 = {cb2.ret};
          remote(12, &cm2);
          struct unixcall_generic_obj_uint64_ret sync_q = {0};
          remote(39, &sync_q);
          struct unixcall_generic_obj_uint64_ret st2 = {cb2.ret, 0};
          for (int w = 0; w < 5000 && remote(14, &st2) == 0 && st2.ret < WMTCommandBufferStatusCompleted; w++) usleep(1000);
          CHECK(st2.ret == WMTCommandBufferStatusCompleted, "colliding cb2 did not complete (%llu)", st2.ret);
          /* cb1 is still running: status(cb1) must fall back to host and say Committed without hanging */
          atomic_store(&cb_status_asked, 0);
          struct unixcall_generic_obj_uint64_ret st1 = {cb1.ret, 0};
          CHECK(remote(14, &st1) == 0 && st1.ret == MTLCommandBufferStatusCommitted && atomic_load(&cb_status_asked) == 1,
                "running older colliding cb1: st=%llu asked=%d", st1.ret, atomic_load(&cb_status_asked));
          /* unblock cb1 so it finishes AFTER cb2: older cb1 must NOT clobber newer cb2 in cb_state,
             and status(cb1) must fall back to host and return Completed without hanging on Committed */
          cev.signaledValue = 1;
          CHECK(remote(13, &cm1) == 0, "wait cb1");
          atomic_store(&cb_status_asked, 0);
          CHECK(remote(14, &st2) == 0 && st2.ret == WMTCommandBufferStatusCompleted && atomic_load(&cb_status_asked) == 0,
                "newer cb2 clobbered by older cb1 (st=%llu asked=%d)", st2.ret, atomic_load(&cb_status_asked));
          CHECK(remote(14, &st1) == 0 && st1.ret == WMTCommandBufferStatusCompleted && atomic_load(&cb_status_asked) == 1,
                "late older cb1 status %llu asked %d", st1.ret, atomic_load(&cb_status_asked));
          /* failed call 11 + commit publishes Error (5) rather than looping on Committed */
          struct unixcall_generic_obj_obj_ret bad_cb = {0x98, 0};
          remote(11, &bad_cb);
          struct unixcall_generic_obj_noret bad_cm = {bad_cb.ret};
          remote(12, &bad_cm);
          remote(39, &sync_q);
          struct unixcall_generic_obj_uint64_ret bad_st = {bad_cb.ret, 0};
          CHECK(remote(14, &bad_st) == 0 && bad_st.ret == WMTCommandBufferStatusError,
                "failed cb status %llu (want Error=5)", bad_st.ret);
          CHECK(remote(13, &bad_cm) == 0, "wait failed cb");
          [cev release];
          [q2 release];
        }
        /* scratch high-water mark: async call dirtying slack + long non-zero inline request followed by short call */
        {
          struct unixcall_generic_obj_obj_noret da = {0, 0};
          remote(65, &da); /* async call 65 writes 0xbb into its slack region */
          struct unixcall_generic_obj_ret sp = {0};
          uint32_t out_sz = 0;
          CHECK(raw_request(4, sizeof sp, sizeof sp, NULL, 0, NULL, 0, &sp, sizeof sp, &out_sz) == 0,
                "scratch slack dirty after short async call");
          uint8_t dirty[8192];
          memset(dirty, 0xaa, sizeof dirty);
          struct wmtcmd_render_setbytes db = {0};
          db.type = WMTRenderCommandSetFragmentBytes; db.bytes.ptr = dirty; db.length = sizeof dirty;
          struct unixcall_generic_obj_cmd_noret dc = {0x1234, {&db}};
          remote(38, &dc); /* long inline request dirtying 8 KiB+ */
          CHECK(raw_request(4, sizeof sp, sizeof sp, NULL, 0, NULL, 0, &sp, sizeof sp, &out_sz) == 0,
                "scratch slack dirty after long inline request");
        }
        [real_cb_queue release];
        [layer release];
      }
      /* a call that faults (bad handle) fails, the process lives, and the client is refused from then on */
      struct unixcall_generic_obj_uint64_ret fz = {0};
      NTSTATUS fs = remote(5, &fz);
      struct unixcall_generic_obj_uint64_ret pf4 = {0};
      NTSTATUS fs2 = remote(39, &pf4);
      CHECK(fs == (NTSTATUS)0xC0000005 && fs2 == (NTSTATUS)0xC0000005, "fault containment: %x then %x", fs, fs2);
      { /* executor spin budget: with a budget longer than the gaps between requests it never sleeps */
        struct wmtr_host_stats st0, st1, st2;
        wmtr_host_set_spin(H, 0);
        wmtr_host_get_stats(H, &st0);
        for (int i = 0; i < 20; i++) { struct unixcall_generic_obj_uint64_ret q = {0}; remote(39, &q); usleep(300); }
        wmtr_host_get_stats(H, &st1);
        wmtr_host_set_spin(H, 20000000);
        { struct unixcall_generic_obj_uint64_ret q = {0}; remote(39, &q); }
        wmtr_host_get_stats(H, &st1);
        /* a gap that really lasted longer than the budget (this thread descheduled on a loaded or
           virtualized machine, e.g. a CI runner) is allowed to end in a sleep */
        unsigned long long long_gaps = 0;
        for (int i = 0; i < 20; i++) {
          struct unixcall_generic_obj_uint64_ret q = {0}; remote(39, &q);
          uint64_t g0 = clock_gettime_nsec_np(CLOCK_MONOTONIC);
          usleep(300);
          if (clock_gettime_nsec_np(CLOCK_MONOTONIC) - g0 >= 20000000) long_gaps++;
        }
        wmtr_host_get_stats(H, &st2);
        CHECK(st1.idle_sleeps - st0.idle_sleeps >= 15, "no spin: %llu sleeps in 20 gaps", st1.idle_sleeps - st0.idle_sleeps);
        CHECK(long_gaps <= 5 && st2.idle_sleeps - st1.idle_sleeps <= 1 + long_gaps,
              "20 ms spin: %llu sleeps in 20 gaps of 0.3 ms (%llu gaps lasted >= 20 ms)",
              st2.idle_sleeps - st1.idle_sleeps, long_gaps);
        wmtr_host_set_spin(H, WMTR_HOST_SPIN_US_DEFAULT * 1000);
      }
      /* 9. two devices, two listener threads on the one event ring: each returns once its device is destroyed,
       * whichever thread reads the stop marker (dropping another device's marker left its thread waiting and hung
       * the game's exit) */
      {
        /* listener ids only route events: any distinct nonzero values do */
        struct listener_run l1 = {0x1111}, l2 = {0x2222};
        pthread_t t1, t2;
        pthread_create(&t1, NULL, listener_thread, &l1);
        pthread_create(&t2, NULL, listener_thread, &l2);
        usleep(50000); /* both threads waiting on the ring */
        ring_push_stop(l2.id); /* back to back, as two device destroys (call 110) push them: one thread reads both */
        ring_push_stop(l1.id);
        for (int i = 0; i < 300 && !(__atomic_load_n(&l1.done, __ATOMIC_ACQUIRE) && __atomic_load_n(&l2.done, __ATOMIC_ACQUIRE)); i++)
          usleep(10000);
        CHECK(l1.done && l2.done, "listener threads after both devices were destroyed: first returned %d, second %d",
              l1.done, l2.done);
        if (l1.done) pthread_join(t1, NULL); /* a hung thread is left behind: the test reports it and moves on */
        if (l2.done) pthread_join(t2, NULL);
      }
      wmtr_host_destroy(H);
      uint64_t destroyed_wakes = __atomic_load_n(&wake_count, __ATOMIC_RELAXED);
      struct wmtr_ring *destroyed_ring = blob_base[0];
      uint64_t destroyed_events = __atomic_load_n(&destroyed_ring->event_head, __ATOMIC_ACQUIRE);
      [late_event fire];
      CHECK(__atomic_load_n(&wake_count, __ATOMIC_RELAXED) == destroyed_wakes &&
            __atomic_load_n(&destroyed_ring->event_head, __ATOMIC_ACQUIRE) == destroyed_events,
            "event callback touched ring or woke embedder after destroy");
      [late_event release];
      printf("wake after destroy: blocked\n");
      /* the client is gone: so are the names it registered */
      CHECK(wmtr_host_shared_names() == 0, "%u shared names left after the client was destroyed", wmtr_host_shared_names());
      CHECK(n_released == 2 && released[1] == v2.ret_view, "destroy did not release the leftover view (%d releases)", n_released);
      /* WMTR_CALLSTATS: destroy wrote a snapshot; call 39 (sync, above) is in it with its sync count */
      FILE *sf = fopen(stats_path, "r");
      char sl[256]; int found = 0;
      while (sf && fgets(sl, sizeof sl, sf)) {
        unsigned long long t, n, sy, ns; int call; char name[96]; unsigned cls;
        if (sscanf(sl, "%llu,%d,%95[^,],%u,%llu,%llu,%llu", &t, &call, name, &cls, &n, &sy, &ns) == 7 && call == 39 && n >= 1 && sy >= 1)
          found = 1;
      }
      if (sf) fclose(sf);
      CHECK(found, "WMTR_CALLSTATS: no snapshot line for call 39");
      sf = fopen(stats_path, "r"); found = 0;
      while (sf && fgets(sl, sizeof sl, sf)) if (strstr(sl, ",200,_executor_sleeps,9,")) found = 1;
      if (sf) fclose(sf);
      CHECK(found, "WMTR_CALLSTATS: no executor sleep row");
      int msaa_row = 0, gpu_row = 0, sig_row = 0;
      sf = fopen(stats_path, "r");
      while (sf && fgets(sl, sizeof sl, sf)) {
        unsigned long long t, n, sy, ns; int call; char name[96]; unsigned cls;
        if (sscanf(sl, "%llu,%d,%95[^,],%u,%llu,%llu,%llu", &t, &call, name, &cls, &n, &sy, &ns) != 7) continue;
        if (call == 224 && n >= 1 && ns >= 64ull * 64 * 4 * 4) msaa_row = 1;
        if (call == 220 && n >= 1 && ns > 0) gpu_row = 1;
        if (call >= 230 && strstr(name, "c64x64/f70/s4/L2/S3")) sig_row = 1;
      }
      if (sf) fclose(sf);
      CHECK(msaa_row && gpu_row && sig_row, "pass profile rows: msaa store %d, command buffer GPU time %d, signature %d",
            msaa_row, gpu_row, sig_row);
      unlink(stats_path);
      unlink(trigger_path);
    }
  }
  printf(failures ? "wmtr_loopback: %d FAILED\n" : "wmtr_loopback: all passed\n", failures);
  return failures != 0;
}
