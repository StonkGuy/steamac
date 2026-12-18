/* Standalone unit & integration test for wmtr_vr GPU copy-done event signaling, ordering,
 * CPU fallback guarantees, host handle retention across early client release, and 4-slot RT safety.
 * Manual retain/release (matching wmtr_host.m / wmtr_vr.m). */
#define WMTR_TESTING 1
#include "../src/wmtr_host.m"
#include "vrlink.h"
#import <Metal/Metal.h>
#include <servers/bootstrap.h>
#include <dispatch/dispatch.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <unistd.h>

extern kern_return_t bootstrap_register2(mach_port_t, name_t, mach_port_t, uint64_t);

static int g_checks, g_failures;
#define CHECK(c, ...) do { \
  g_checks++; \
  if (!(c)) { \
    g_failures++; \
    fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    fprintf(stderr, __VA_ARGS__); \
    fprintf(stderr, "\n"); \
  } \
} while (0)

/* Minimal wmtr_impl_funcs stubs needed by wmtr_host.m when linking wmtr_vr.m + wmtr_store.m */
static id g_next_owned;
static NTSTATUS stub_retain(void *p) { [(id)*(uint64_t *)p retain]; return 0; }
static NTSTATUS stub_release(void *p) { [(id)*(uint64_t *)p release]; return 0; }
static NTSTATUS stub_make_owned(void *p) {
  ((struct unixcall_generic_obj_ret *)p)->ret = (uint64_t)g_next_owned;
  g_next_owned = nil;
  return 0;
}
const void *wmtr_impl_funcs[WMTR_NCALLS] = {
  [0] = stub_retain,
  [1] = stub_release,
  [4] = stub_make_owned,
};
uint64_t wmtr_test_present_create_view(void *c, uint64_t hwnd, void *dev, uint64_t *layer) { return 0; }
void wmtr_test_present_release_view(void *c, uint64_t v) {}

static void *test_blob(void *ctx, uint32_t n, uint64_t *size) {
  *size = WMTR_RING_BLOB_BYTES;
  return n ? NULL : ctx;
}
static void test_wake(void *ctx, uint32_t n) { (void)ctx; (void)n; }
static const struct wmtr_host_ops test_host_ops = { test_blob, test_wake };

static struct wmtr_host *make_test_host(void) {
  struct wmtr_ring *r = calloc(1, WMTR_RING_BLOB_BYTES);
  r->magic = WMTR_RING_MAGIC;
  r->version = WMTR_VERSION;
  return wmtr_host_create(r, &test_host_ops, r);
}
static void free_test_host(struct wmtr_host *h) {
  void *r = h->ring;
  wmtr_host_destroy(h);
  free(r);
}
static NTSTATUS send_host_call(struct wmtr_host *h, uint16_t call_id, void *params, uint32_t size) {
  uint8_t record[8192] = {0};
  struct wmtr_req_ext *r = (void *)record;
  r->h.call = call_id;
  r->h.flags = WMTR_F_SYNC;
  r->h.slot = 0;
  r->h.params_size = size;
  r->payload_size = size;
  uint32_t off = wmtr_req_payload_offset(r);
  r->h.size = off + size;
  memcpy(record + off, params, size);
  execute(h, record, off + size);
  memcpy(params, h->slots[0].data, size);
  return h->slots[0].status;
}

/* Observable MTLSharedEvent proxy / tracker for verifying host object retention until GPU completion */
@interface TrackedEvent : NSObject {
@public
  id<MTLSharedEvent> _inner;
  _Atomic int *_dealloc_counter;
}
@end
@implementation TrackedEvent
- (instancetype)initWithInner:(id<MTLSharedEvent>)ev counter:(_Atomic int *)cnt {
  if ((self = [super init])) {
    _inner = [ev retain];
    _dealloc_counter = cnt;
  }
  return self;
}
- (void)dealloc {
  if (_dealloc_counter) atomic_fetch_add(_dealloc_counter, 1);
  [_inner release];
  [super dealloc];
}
- (id)forwardingTargetForSelector:(SEL)sel { return _inner; }
- (BOOL)respondsToSelector:(SEL)sel { return [super respondsToSelector:sel] || [_inner respondsToSelector:sel]; }
- (uint64_t)signaledValue { return _inner.signaledValue; }
- (void)setSignaledValue:(uint64_t)v { _inner.signaledValue = v; }
@end

/* Fake Metal objects to simulate cb == nil, GPU command buffer error, and wedged GPU CB */
enum fake_cb_mode { FAKE_CB_FAIL = 1, FAKE_CB_NIL = 2, FAKE_CB_WEDGED = 3 };

@interface FakeBlitEncoder : NSObject
@end
@implementation FakeBlitEncoder
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl
           sourceOrigin:(MTLOrigin)so sourceSize:(MTLSize)sz toTexture:(id<MTLTexture>)dst
       destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)do_ {}
- (void)endEncoding {}
@end

@interface FakeCommandBuffer : NSObject {
@public
  enum fake_cb_mode _mode;
  NSMutableArray *_handlers;
  MTLCommandBufferStatus _status;
  dispatch_semaphore_t _late_release_sem;
  _Atomic int *_late_ran;
}
@end
@implementation FakeCommandBuffer
- (instancetype)initWithMode:(enum fake_cb_mode)m lateSem:(dispatch_semaphore_t)sem lateRan:(_Atomic int *)ran {
  if ((self = [super init])) {
    _mode = m;
    _handlers = [[NSMutableArray alloc] init];
    _status = MTLCommandBufferStatusCommitted;
    _late_release_sem = sem;
    _late_ran = ran;
  }
  return self;
}
- (void)dealloc {
  [_handlers release];
  [super dealloc];
}
- (MTLCommandBufferStatus)status { return _status; }
- (double)GPUStartTime { return 0.0; }
- (double)GPUEndTime { return 0.0; }
- (void)encodeWaitForEvent:(id<MTLSharedEvent>)ev value:(uint64_t)val { (void)ev; (void)val; }
- (void)encodeSignalEvent:(id<MTLSharedEvent>)ev value:(uint64_t)val {
  /* Intentionally do NOT signal ev on failure/wedged CB so only wmtr_vr's CPU signal can advance it. */
  (void)ev; (void)val;
}
- (id)blitCommandEncoder { return [[[FakeBlitEncoder alloc] init] autorelease]; }
- (void)addCompletedHandler:(MTLCommandBufferHandler)block { [_handlers addObject:[[block copy] autorelease]]; }
- (void)commit {
  FakeCommandBuffer *cb = [self retain];
  if (_mode == FAKE_CB_FAIL) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_MSEC),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      cb->_status = MTLCommandBufferStatusError;
      for (MTLCommandBufferHandler h in cb->_handlers) h((id<MTLCommandBuffer>)cb);
      [cb release];
    });
  } else if (_mode == FAKE_CB_WEDGED) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      if (cb->_late_release_sem) dispatch_semaphore_wait(cb->_late_release_sem, DISPATCH_TIME_FOREVER);
      cb->_status = MTLCommandBufferStatusError;
      for (MTLCommandBufferHandler h in cb->_handlers) h((id<MTLCommandBuffer>)cb);
      if (cb->_late_ran) atomic_store(cb->_late_ran, 1);
      [cb release];
    });
  } else {
    [cb release];
  }
}
@end

@interface FakeQueue : NSObject {
@public
  enum fake_cb_mode _mode;
  dispatch_semaphore_t _late_sem;
  _Atomic int *_late_ran;
}
@end
@implementation FakeQueue
- (id)commandBuffer {
  if (_mode == FAKE_CB_NIL) return nil;
  return [[[FakeCommandBuffer alloc] initWithMode:_mode lateSem:_late_sem lateRan:_late_ran] autorelease];
}
@end

@interface FakeDevice : NSObject {
@public
  id<MTLDevice> _real;
  FakeQueue *_queue;
}
@end
@implementation FakeDevice
- (instancetype)initWithReal:(id<MTLDevice>)real queue:(FakeQueue *)q {
  if ((self = [super init])) { _real = [real retain]; _queue = [q retain]; }
  return self;
}
- (void)dealloc { [_real release]; [_queue release]; [super dealloc]; }
- (id)newCommandQueue { return [_queue retain]; }
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d iosurface:(IOSurfaceRef)ios plane:(NSUInteger)p {
  return [_real newTextureWithDescriptor:d iosurface:ios plane:p];
}
@end

@interface FakeTexture : NSObject {
@public
  id<MTLTexture> _inner;
  FakeDevice *_dev;
}
@end
@implementation FakeTexture
- (instancetype)initWithInner:(id<MTLTexture>)t device:(FakeDevice *)d {
  if ((self = [super init])) { _inner = [t retain]; _dev = [d retain]; }
  return self;
}
- (void)dealloc { [_inner release]; [_dev release]; [super dealloc]; }
- (id)device { return _dev; }
- (NSUInteger)sampleCount { return _inner.sampleCount; }
- (NSUInteger)arrayLength { return _inner.arrayLength; }
- (NSUInteger)width { return _inner.width; }
- (NSUInteger)height { return _inner.height; }
- (MTLPixelFormat)pixelFormat { return _inner.pixelFormat; }
@end

/* --- Helpers for fake vrhost Mach + AF_UNIX peer --- */
static int g_mach_seq;
struct fake_host_link {
  int vr_fd;
  int host_fd;
  mach_port_t port;
  char mach_name[64];
  IOSurfaceRef surf[2][3];
  uint32_t sc_id[2];
  struct wmtr_vr *vr;
};

static BOOL wait_until_cond(int timeout_ms, BOOL (^pred)(void)) {
  for (int i = 0; i < timeout_ms; i++) {
    if (pred()) return YES;
    usleep(1000);
  }
  return pred();
}

static void drain_mach_swapchains(struct fake_host_link *L) {
  struct {
    struct vrl_mach_swapchain m;
    mach_msg_trailer_t trailer;
  } msg;
  for (;;) {
    memset(&msg, 0, sizeof msg);
    kern_return_t kr = mach_msg(&msg.m.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof msg, L->port, 0, MACH_PORT_NULL);
    if (kr != KERN_SUCCESS) break;
    if (msg.m.header.msgh_id == VRL_MACH_SWAPCHAIN_ID) {
      int eye = (int)((msg.m.swapchain_id - 1) & 1u);
      L->sc_id[eye] = msg.m.swapchain_id;
      for (uint32_t i = 0; i < msg.m.image_count && i < 3; i++) {
        if (L->surf[eye][i]) CFRelease(L->surf[eye][i]);
        L->surf[eye][i] = IOSurfaceLookupFromMachPort(msg.m.ports[i].name);
        mach_port_deallocate(mach_task_self(), msg.m.ports[i].name);
      }
    }
  }
}

static BOOL recv_vr_pkt(int fd, int expected_type, void *buf, size_t cap, int timeout_ms) {
  for (int i = 0; i < timeout_ms; i++) {
    struct pollfd pf = { fd, POLLIN, 0 };
    if (poll(&pf, 1, 1) > 0) {
      ssize_t n = recv(fd, buf, cap, 0);
      if (n >= (ssize_t)sizeof(struct vrl_header)) {
        struct vrl_header *h = buf;
        if (expected_type < 0 || (int)h->type == expected_type) return YES;
      }
    }
  }
  return NO;
}

static struct fake_host_link open_fake_link(void) {
  struct fake_host_link L;
  memset(&L, 0, sizeof L);
  snprintf(L.mach_name, sizeof L.mach_name, "com.steamac.test.copydone.%d.%d", (int)getpid(), ++g_mach_seq);
  mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &L.port);
  mach_port_insert_right(mach_task_self(), L.port, L.port, MACH_MSG_TYPE_MAKE_SEND);
  CHECK(bootstrap_register2(bootstrap_port, L.mach_name, L.port, 0) == KERN_SUCCESS, "bootstrap_register2");
  int sv[2];
  CHECK(socketpair(AF_UNIX, SOCK_DGRAM, 0, sv) == 0, "socketpair");
  L.vr_fd = sv[0];
  L.host_fd = sv[1];
  L.vr = wmtr_vr_create(L.vr_fd, L.mach_name);
  CHECK(L.vr != NULL, "wmtr_vr_create");
  union { struct vrl_header h; struct vrl_hello hello; uint8_t raw[256]; } u;
  CHECK(recv_vr_pkt(L.host_fd, VRL_HELLO, &u, sizeof u, 1000), "VRL_HELLO");
  return L;
}

static void close_fake_link(struct fake_host_link *L, BOOL destroy_vr) {
  if (destroy_vr && L->vr) wmtr_vr_destroy(L->vr);
  L->vr = NULL;
  close(L->host_fd);
  for (int e = 0; e < 2; e++)
    for (int i = 0; i < 3; i++)
      if (L->surf[e][i]) CFRelease(L->surf[e][i]);
  mach_port_deallocate(mach_task_self(), L->port);
}

static id<MTLTexture> make_test_tex(id<MTLDevice> dev, uint32_t w, uint32_t h, uint32_t val) {
  MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB
                                                                               width:w height:h mipmapped:NO];
  d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
  d.storageMode = MTLStorageModeShared;
  id<MTLTexture> t = [dev newTextureWithDescriptor:d];
  uint32_t *px = malloc((size_t)w * h * 4);
  for (size_t i = 0; i < (size_t)w * h; i++) px[i] = val;
  [t replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:px bytesPerRow:w * 4];
  free(px);
  return t;
}

static void fill_submit_info(struct WMTVRSubmitInfo *info, id<MTLTexture> l, id<MTLTexture> r, uint64_t fid) {
  memset(info, 0, sizeof *info);
  info->frame_id = fid;
  info->display_time = fid * 11111111ull;
  info->eye[0] = (struct WMTVREye){ (obj_handle_t)l, 0, 0, 0, 0, 0, 0 };
  info->eye[1] = (struct WMTVREye){ (obj_handle_t)r, 0, 0, 0, 0, 0, 0 };
}

static void send_vrl_release(int host_fd, uint32_t sc, uint32_t img, uint64_t frame_id) {
  struct vrl_release rel = { { VRL_RELEASE, sizeof rel }, sc, img, frame_id, 0 };
  send(host_fd, &rel, sizeof rel, 0);
}

static void test_normal_and_shared_events(id<MTLDevice> dev) {
  struct fake_host_link L = open_fake_link();
  id<MTLTexture> tex_l = make_test_tex(dev, 64, 64, 0x11223344u);
  id<MTLTexture> tex_r = make_test_tex(dev, 64, 64, 0x55667788u);
  id<MTLSharedEvent> gate_ev = [dev newSharedEvent];
  id<MTLSharedEvent> sig0 = [dev newSharedEvent];
  id<MTLSharedEvent> sig1 = [dev newSharedEvent];

  /* Hold wait_event so blit cannot finish until we release gate_ev; verify sig0/sig1 stay 0,
   * then signal BEFORE VRL_RELEASE arrives from the host. */
  struct WMTVRSubmitInfo info;
  fill_submit_info(&info, tex_l, tex_r, 1);
  info.wait_event = (obj_handle_t)gate_ev;
  info.wait_value = 1;
  info.signal_event[0] = (obj_handle_t)sig0; info.signal_value[0] = 3;
  info.signal_event[1] = (obj_handle_t)sig1; info.signal_value[1] = 4;
  CHECK(wmtr_vr_submit(L.vr, &info) == 0, "normal submit distinct sig events");
  usleep(5000);
  CHECK(sig0.signaledValue == 0 && sig1.signaledValue == 0, "signal events stay 0 before wait_event fires");

  gate_ev.signaledValue = 1;
  struct vrl_submit sub;
  CHECK(recv_vr_pkt(L.host_fd, VRL_SUBMIT, &sub, sizeof sub, 2000), "VRL_SUBMIT received");
  CHECK(wait_until_cond(1000, ^BOOL { return sig0.signaledValue == 3 && sig1.signaledValue == 4; }),
        "sig events signaled on GPU BEFORE VRL_RELEASE (%llu, %llu)", sig0.signaledValue, sig1.signaledValue);

  /* Same shared event for both eyes with different values (5 vs 7) -> takes max (7). */
  fill_submit_info(&info, tex_l, tex_r, 2);
  info.signal_event[0] = (obj_handle_t)sig0; info.signal_value[0] = 5;
  info.signal_event[1] = (obj_handle_t)sig0; info.signal_value[1] = 7;
  CHECK(wmtr_vr_submit(L.vr, &info) == 0, "same signal event submit");
  CHECK(recv_vr_pkt(L.host_fd, VRL_SUBMIT, &sub, sizeof sub, 2000), "VRL_SUBMIT 2");
  CHECK(wait_until_cond(1000, ^BOOL { return sig0.signaledValue == 7; }),
        "same event signaled max(5,7)=7 (%llu)", sig0.signaledValue);

  [tex_l release]; [tex_r release]; [gate_ev release]; [sig0 release]; [sig1 release];
  close_fake_link(&L, YES);
}

static void test_drop_on_full_and_shared_ordering(id<MTLDevice> dev) {
  struct fake_host_link L = open_fake_link();
  id<MTLTexture> tex_l = make_test_tex(dev, 64, 64, 0xaabbccddu);
  id<MTLTexture> tex_r = make_test_tex(dev, 64, 64, 0xeeff0011u);
  id<MTLSharedEvent> gate_ev = [dev newSharedEvent];
  id<MTLSharedEvent> fresh_ev = [dev newSharedEvent];
  id<MTLSharedEvent> ordered_ev = [dev newSharedEvent];

  /* 1. Drop-on-full while GPU queue is idle (images 0..2 held un-released by host) -> GPU signal CB fires cleanly. */
  struct WMTVRSubmitInfo info;
  struct vrl_submit sub;
  for (int f = 1; f <= 3; f++) {
    fill_submit_info(&info, tex_l, tex_r, (uint64_t)f);
    CHECK(wmtr_vr_submit(L.vr, &info) == 0, "idle-queue fill frame %d", f);
    CHECK(recv_vr_pkt(L.host_fd, VRL_SUBMIT, &sub, sizeof sub, 2000), "recv idle fill %d", f);
  }
  fill_submit_info(&info, tex_l, tex_r, 4);
  info.signal_event[0] = (obj_handle_t)fresh_ev; info.signal_value[0] = 9;
  CHECK(wmtr_vr_submit(L.vr, &info) == 0, "drop on full fresh_ev");
  CHECK(wait_until_cond(1000, ^BOOL { return fresh_ev.signaledValue == 9; }),
        "drop-on-full queued signal reaches 9 (%llu)", fresh_ev.signaledValue);
  for (int e = 0; e < 2; e++)
    for (uint32_t img = 0; img < 3; img++)
      send_vrl_release(L.host_fd, sub.eye[e].swapchain, img, (uint64_t)(img + 1));
  CHECK(wait_until_cond(1000, ^BOOL {
    /* wait until reader drains all 3 releases before claiming Frame 10 */
    struct wmtr_vr_stats cur; wmtr_vr_get_stats(L.vr, &cur);
    return cur.released >= 6;
  }), "drained swapchain releases");

  /* 2. Frame 10 claims swapchain image 0 and pauses vr->queue on gate_ev == 1 (ordered_ev = 1). */
  fill_submit_info(&info, tex_l, tex_r, 10);
  info.wait_event = (obj_handle_t)gate_ev; info.wait_value = 1;
  info.signal_event[0] = (obj_handle_t)ordered_ev; info.signal_value[0] = 1;
  CHECK(wmtr_vr_submit(L.vr, &info) == 0, "frame 1 paused on gate_ev");

  /* Frames 11 and 12 claim swapchain images 1 and 2 (leaving all VR_IMAGES=3 busy!). */
  fill_submit_info(&info, tex_l, tex_r, 11);
  CHECK(wmtr_vr_submit(L.vr, &info) == 0, "frame 2 claims image 1");
  fill_submit_info(&info, tex_l, tex_r, 12);
  CHECK(wmtr_vr_submit(L.vr, &info) == 0, "frame 3 claims image 2");

  /* Shared-event drop-on-full, SIGNAL_ONLY, and validation error while Frame 10 blit on ordered_ev is active ->
   * FIFO vr->queue orders them after Frame 10 instead of advancing ordered_ev before Frame 10 completes! */
  fill_submit_info(&info, tex_l, tex_r, 14);
  info.signal_event[0] = (obj_handle_t)ordered_ev; info.signal_value[0] = 2;
  CHECK(wmtr_vr_submit(L.vr, &info) == 0, "drop-on-full queued behind Frame 10");
  CHECK(ordered_ev.signaledValue == 0, "dropped frame did not advance ordered_ev early (%llu)", ordered_ev.signaledValue);

  fill_submit_info(&info, tex_l, tex_r, 15);
  info.flags = WMTVR_SUBMIT_SIGNAL_ONLY;
  info.signal_event[0] = (obj_handle_t)ordered_ev; info.signal_value[0] = 3;
  CHECK(wmtr_vr_submit(L.vr, &info) == 0, "SIGNAL_ONLY queued behind Frame 10");
  CHECK(ordered_ev.signaledValue == 0, "SIGNAL_ONLY did not advance ordered_ev early (%llu)", ordered_ev.signaledValue);

  fill_submit_info(&info, nil, tex_r, 16);
  info.signal_event[0] = (obj_handle_t)ordered_ev; info.signal_value[0] = 4;
  CHECK(wmtr_vr_submit(L.vr, &info) != 0, "bad texture validation error returns non-zero");
  CHECK(ordered_ev.signaledValue == 0, "validation error did not advance ordered_ev early (%llu)", ordered_ev.signaledValue);

  struct wmtr_vr_stats st;
  wmtr_vr_get_stats(L.vr, &st);
  CHECK(st.dropped == 2 && st.errors == 1, "stats dropped=%llu errors=%llu", st.dropped, st.errors);

  /* Release Frame 10's wait_event -> GPU executes Blit 10 -> Signal 2,3,4 -> ordered_ev == 4! */
  gate_ev.signaledValue = 1;
  CHECK(wait_until_cond(2000, ^BOOL { return ordered_ev.signaledValue == 4; }),
        "ordered_ev reaches 4 after active blit completes (%llu)", ordered_ev.signaledValue);

  for (int k = 0; k < 3; k++) CHECK(recv_vr_pkt(L.host_fd, VRL_SUBMIT, &sub, sizeof sub, 2000), "drain submit %d", k);

  /* Standalone SIGNAL_ONLY -> queued on vr->queue (or CPU if no queue) without incrementing sent. */
  wmtr_vr_get_stats(L.vr, &st);
  uint64_t sent_before = st.sent;
  memset(&info, 0, sizeof info);
  info.flags = WMTVR_SUBMIT_SIGNAL_ONLY;
  info.signal_event[0] = (obj_handle_t)ordered_ev; info.signal_value[0] = 11;
  CHECK(wmtr_vr_submit(L.vr, &info) == 0, "standalone SIGNAL_ONLY");
  CHECK(wait_until_cond(1000, ^BOOL { return ordered_ev.signaledValue == 11; }),
        "standalone SIGNAL_ONLY reached 11 (%llu)", ordered_ev.signaledValue);
  wmtr_vr_get_stats(L.vr, &st);
  CHECK(st.sent == sent_before, "SIGNAL_ONLY did not send VRL_SUBMIT");

  [tex_l release]; [tex_r release]; [gate_ev release]; [fresh_ev release]; [ordered_ev release];
  close_fake_link(&L, YES);
}

static void test_null_vr_and_error_paths(id<MTLDevice> dev) {
  id<MTLSharedEvent> ev = [dev newSharedEvent];

  /* 1. vr == NULL guarantees CPU signal */
  struct WMTVRSubmitInfo info;
  fill_submit_info(&info, nil, nil, 1);
  info.signal_event[0] = (obj_handle_t)ev; info.signal_value[0] = 5;
  CHECK(wmtr_vr_submit(NULL, &info) != 0, "vr == NULL returns error");
  CHECK(ev.signaledValue == 5, "vr == NULL signals CPU event (%llu)", ev.signaledValue);

  /* 2. Validation error with no active blit signals immediately */
  struct fake_host_link L = open_fake_link();
  fill_submit_info(&info, nil, nil, 2);
  info.signal_event[0] = (obj_handle_t)ev; info.signal_value[0] = 8;
  CHECK(wmtr_vr_submit(L.vr, &info) != 0, "validation error with NULL texture");
  CHECK(ev.signaledValue == 8, "validation error signals CPU event (%llu)", ev.signaledValue);
  close_fake_link(&L, YES);

  /* 3. cb == nil signals CPU event */
  struct fake_host_link Lnil = open_fake_link();
  FakeQueue *q_nil = [[FakeQueue alloc] init]; q_nil->_mode = FAKE_CB_NIL;
  FakeDevice *fdev_nil = [[FakeDevice alloc] initWithReal:dev queue:q_nil];
  id<MTLTexture> rtex = make_test_tex(dev, 64, 64, 0x12345678u);
  FakeTexture *ftex_nil = [[FakeTexture alloc] initWithInner:rtex device:fdev_nil];
  fill_submit_info(&info, (id<MTLTexture>)ftex_nil, (id<MTLTexture>)ftex_nil, 3);
  info.signal_event[0] = (obj_handle_t)ev; info.signal_value[0] = 12;
  CHECK(wmtr_vr_submit(Lnil.vr, &info) != 0, "cb == nil returns error");
  CHECK(ev.signaledValue == 12, "cb == nil signals CPU event (%llu)", ev.signaledValue);
  [ftex_nil release]; [fdev_nil release]; [q_nil release];
  close_fake_link(&Lnil, YES);

  /* 4. GPU CB error (MTLCommandBufferStatusError) signals max(val, defer_val) on CPU */
  struct fake_host_link Lfail = open_fake_link();
  FakeQueue *q_fail = [[FakeQueue alloc] init]; q_fail->_mode = FAKE_CB_FAIL;
  FakeDevice *fdev_fail = [[FakeDevice alloc] initWithReal:dev queue:q_fail];
  FakeTexture *ftex_fail = [[FakeTexture alloc] initWithInner:rtex device:fdev_fail];
  fill_submit_info(&info, (id<MTLTexture>)ftex_fail, (id<MTLTexture>)ftex_fail, 4);
  info.signal_event[0] = (obj_handle_t)ev; info.signal_value[0] = 15;
  CHECK(wmtr_vr_submit(Lfail.vr, &info) == 0, "failing CB submit succeeds synchronously");
  /* Attach a SIGNAL_ONLY while CB hasn't failed yet -> tests defer_val > val on error */
  info.flags = WMTVR_SUBMIT_SIGNAL_ONLY;
  info.signal_value[0] = 19;
  CHECK(wmtr_vr_submit(Lfail.vr, &info) == 0, "deferred signal_only during failing CB");
  CHECK(wait_until_cond(1000, ^BOOL { return ev.signaledValue == 19; }),
        "GPU CB error signaled max(15,19)=19 on CPU (%llu)", ev.signaledValue);
  struct wmtr_vr_stats st;
  wmtr_vr_get_stats(Lfail.vr, &st);
  CHECK(st.errors == 1, "GPU CB error incremented stats.errors (%llu)", st.errors);
  [ftex_fail release]; [fdev_fail release]; [q_fail release];
  close_fake_link(&Lfail, YES);

  /* 5. wmtr_vr_destroy timeout on wedged CB drains orphans & survives late handler invocation */
  struct fake_host_link Lwed = open_fake_link();
  dispatch_semaphore_t late_sem = dispatch_semaphore_create(0);
  _Atomic int late_ran = 0;
  FakeQueue *q_wed = [[FakeQueue alloc] init];
  q_wed->_mode = FAKE_CB_WEDGED; q_wed->_late_sem = late_sem; q_wed->_late_ran = &late_ran;
  FakeDevice *fdev_wed = [[FakeDevice alloc] initWithReal:dev queue:q_wed];
  FakeTexture *ftex_wed = [[FakeTexture alloc] initWithInner:rtex device:fdev_wed];
  fill_submit_info(&info, (id<MTLTexture>)ftex_wed, (id<MTLTexture>)ftex_wed, 5);
  info.signal_event[0] = (obj_handle_t)ev; info.signal_value[0] = 25;
  CHECK(wmtr_vr_submit(Lwed.vr, &info) == 0, "wedged CB submit");
  CHECK(ev.signaledValue == 19, "wedged CB not signaled before destroy (%llu)", ev.signaledValue);
  wmtr_vr_destroy(Lwed.vr);
  Lwed.vr = NULL;
  CHECK(ev.signaledValue == 25, "wmtr_vr_destroy signaled wedged orphan on CPU (%llu)", ev.signaledValue);
  /* Let the wedged handler fire AFTER gate->vr == NULL to prove no UAF / double-free! */
  dispatch_semaphore_signal(late_sem);
  _Atomic int *p_late_ran = &late_ran;
  CHECK(wait_until_cond(1000, ^BOOL { return atomic_load(p_late_ran) == 1; }), "late completion handler ran safely");
  dispatch_release(late_sem);
  [ftex_wed release]; [fdev_wed release]; [q_wed release];
  close_fake_link(&Lwed, NO);

  [rtex release]; [ev release];
}

static void test_host_early_release_while_pending(id<MTLDevice> dev) {
  /* Tests wmtr_host + wmtr_objects.inc provenance/lease AND client releasing signal_event immediately
   * while the GPU blit is held on wait_event -> wmtr_vr must retain signal_event until done. */
  struct fake_host_link L = open_fake_link();
  struct wmtr_host *H = make_test_host();
  CHECK(H != NULL, "make_test_host");
  wmtr_host_set_vr(H, L.vr);

  id<MTLTexture> tex_l = make_test_tex(dev, 64, 64, 0x22446688u);
  id<MTLTexture> tex_r = make_test_tex(dev, 64, 64, 0x13579bdfu);
  id<MTLSharedEvent> gate_ev = [dev newSharedEvent];
  id<MTLSharedEvent> raw_sig = [dev newSharedEvent];
  _Atomic int sig_deallocs = 0;
  TrackedEvent *sig = [[TrackedEvent alloc] initWithInner:raw_sig counter:&sig_deallocs];
  TrackedEvent *gate_tracked = [[TrackedEvent alloc] initWithInner:gate_ev counter:NULL];

  /* Register objects in H->objects via call 4 (make_owned) with strict object provenance enabled. */
  setenv("WMTR_TEST_STRICT_OBJECTS", "1", 1);
  free_test_host(H);
  H = make_test_host();
  CHECK(H != NULL, "make_test_host strict");
  wmtr_host_set_vr(H, L.vr);
  struct unixcall_generic_obj_ret reg = {0};
  g_next_owned = tex_l; CHECK(send_host_call(H, 4, &reg, sizeof reg) == 0 && reg.ret == (uint64_t)tex_l, "reg tex_l");
  g_next_owned = tex_r; CHECK(send_host_call(H, 4, &reg, sizeof reg) == 0 && reg.ret == (uint64_t)tex_r, "reg tex_r");
  g_next_owned = gate_tracked; CHECK(send_host_call(H, 4, &reg, sizeof reg) == 0 && reg.ret == (uint64_t)gate_tracked, "reg gate");
  g_next_owned = sig; CHECK(send_host_call(H, 4, &reg, sizeof reg) == 0 && reg.ret == (uint64_t)sig, "reg sig");

  /* Forged/unregistered signal_event must be rejected by wmtr_objects.inc before reaching wmtr_vr_submit. */
  struct unixcall_wmtvr_submit bad_u;
  fill_submit_info(&bad_u.info, tex_l, tex_r, 98);
  bad_u.info.signal_event[0] = 0xdeadbeefull;
  bad_u.info.signal_value[0] = 1;
  CHECK(send_host_call(H, 146, &bad_u, sizeof bad_u) == STATUS_INVALID_HANDLE, "forged signal_event rejected");

  struct unixcall_wmtvr_submit u;
  fill_submit_info(&u.info, tex_l, tex_r, 99);
  u.info.wait_event = (obj_handle_t)gate_tracked; u.info.wait_value = 1;
  u.info.signal_event[0] = (obj_handle_t)sig; u.info.signal_value[0] = 6;
  CHECK(send_host_call(H, 146, &u, sizeof u) == 0, "wmtr_host call 146 WMTVRSubmit");

  /* Client immediately releases sig (call 1 = WMTR_CALL_RELEASE) while blit is still blocked on gate_ev! */
  uint64_t h_sig = (uint64_t)sig;
  CHECK(send_host_call(H, 1, &h_sig, sizeof h_sig) == 0, "client release of signal_event while pending");
  usleep(5000);
  CHECK(atomic_load(&sig_deallocs) == 0, "signal_event stayed alive after client release while blit pending");
  CHECK(raw_sig.signaledValue == 0, "signal_event not signaled before wait_event");

  /* Unblock gate_ev -> GPU finishes blit -> signals raw_sig=6 -> completion handler releases sig -> deallocs! */
  gate_ev.signaledValue = 1;
  struct vrl_submit sub;
  CHECK(recv_vr_pkt(L.host_fd, VRL_SUBMIT, &sub, sizeof sub, 2000), "VRL_SUBMIT after host call 146");
  CHECK(wait_until_cond(1000, ^BOOL { return raw_sig.signaledValue == 6; }),
        "GPU signaled retained signal_event (%llu)", raw_sig.signaledValue);
  _Atomic int *p_sig_deallocs = &sig_deallocs;
  CHECK(wait_until_cond(1000, ^BOOL { return atomic_load(p_sig_deallocs) == 1; }),
        "signal_event cleanly deallocated after completion handler (%d)", atomic_load(&sig_deallocs));

  /* Clean remaining registered objects */
  uint64_t h_tl = (uint64_t)tex_l, h_tr = (uint64_t)tex_r, h_g = (uint64_t)gate_tracked;
  CHECK(send_host_call(H, 1, &h_tl, 8) == 0, "release tex_l");
  CHECK(send_host_call(H, 1, &h_tr, 8) == 0, "release tex_r");
  CHECK(send_host_call(H, 1, &h_g, 8) == 0, "release gate_ev");
  wmtr_host_set_vr(H, NULL);
  free_test_host(H);
  [gate_ev release]; [raw_sig release];
  close_fake_link(&L, YES);
}

static void test_4slot_rt_race_under_stall(id<MTLDevice> dev) {
  /* Simulates the full copy-ring architecture under GPU contention + 10 ms host stall:
   * 1 shared render-target per eye written by producer queue, copied into K=4 staging copy slots
   * guarded by K=4 per-slot MTLSharedEvents, then exported via wmtr_vr_submit with signal_event.
   * Zero frame N+1 pixel leaks into frame N's IOSurface! */
  struct fake_host_link L = open_fake_link();
  const uint32_t W = 64, H = 64;
  id<MTLTexture> rt[2];
  id<MTLTexture> slot_tex[4][2];
  id<MTLSharedEvent> slot_ev[4][2];
  uint64_t slot_val[4][2];
  memset(slot_val, 0, sizeof slot_val);

  MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB
                                                                               width:W height:H mipmapped:NO];
  d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
  d.storageMode = MTLStorageModePrivate;
  for (int e = 0; e < 2; e++) rt[e] = [dev newTextureWithDescriptor:d];
  for (int s = 0; s < 4; s++) {
    for (int e = 0; e < 2; e++) {
      slot_tex[s][e] = [dev newTextureWithDescriptor:d];
      slot_ev[s][e] = [dev newSharedEvent];
    }
  }

  /* Simple clear-color render pipeline or blit-from-staging-buffer to tag each frame uniquely in RT */
  id<MTLCommandQueue> prod_q = [dev newCommandQueue];
  id<MTLSharedEvent> copy_ready_ev = [dev newSharedEvent];
  uint64_t copy_ready_val = 0;

  /* Host receiver thread: reads each VRL_SUBMIT, verifies every pixel in IOSurface carries exact frame tag,
   * injects a 10 ms stall on every 6th frame, and sends VRL_RELEASE back. */
  __block _Atomic int host_failures = 0;
  __block _Atomic int host_received = 0;
  __block _Atomic int prod_finished = 0;
  const int TOTAL_FRAMES = 48;
  struct fake_host_link *Lp = &L;
  dispatch_semaphore_t host_done = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    int got = 0;
    for (;;) {
      drain_mach_swapchains(Lp);
      struct pollfd pf = { Lp->host_fd, POLLIN, 0 };
      int pr = poll(&pf, 1, 20);
      if (pr <= 0) {
        if (atomic_load(&prod_finished)) {
          struct wmtr_vr_stats st;
          wmtr_vr_get_stats(Lp->vr, &st);
          if (st.sent + st.dropped + st.errors >= (uint64_t)TOTAL_FRAMES && (uint64_t)got >= st.sent) break;
        }
        continue;
      }
      struct vrl_submit sub;
      if (!recv_vr_pkt(Lp->host_fd, VRL_SUBMIT, &sub, sizeof sub, 100)) continue;
      drain_mach_swapchains(Lp);
      got++;
      uint32_t expected_tag = (uint32_t)sub.frame_id;
      for (int e = 0; e < 2; e++) {
        IOSurfaceRef sf = Lp->surf[e][sub.eye[e].image];
        if (!sf) { atomic_fetch_add(&host_failures, 1); continue; }
        IOSurfaceLock(sf, kIOSurfaceLockReadOnly, NULL);
        const uint32_t *base = IOSurfaceGetBaseAddress(sf);
        size_t bpr_u32 = IOSurfaceGetBytesPerRow(sf) / 4;
        uint32_t tag_first = base[0];
        uint32_t tag_last = base[(H - 1) * bpr_u32 + (W - 1)];
        IOSurfaceUnlock(sf, kIOSurfaceLockReadOnly, NULL);
        uint32_t expected_px = ((uint32_t)e << 16) | expected_tag;
        if (tag_first != expected_px || tag_last != expected_px) {
          fprintf(stderr, "RACE DETECTED frame %u eye %d: first=0x%x last=0x%x expected=0x%x\n",
                  expected_tag, e, tag_first, tag_last, expected_px);
          atomic_fetch_add(&host_failures, 1);
        }
      }
      if ((got % 6) == 0) usleep(10000); /* 10 ms vrhost stall */
      for (int e = 0; e < 2; e++) send_vrl_release(Lp->host_fd, sub.eye[e].swapchain, sub.eye[e].image, sub.frame_id);
    }
    atomic_store(&host_received, got);
    dispatch_semaphore_signal(host_done);
  });

  int gpu_waits = 0;
  for (int f = 1; f <= TOTAL_FRAMES; f++) {
    int s = (f - 1) % 4;
    id<MTLCommandBuffer> cb = [prod_q commandBuffer];
    /* Mimic dxmt-copy-ring: scan slot_ev[s][e].signaledValue, encode GPU wait ONLY if slot is still busy */
    for (int e = 0; e < 2; e++) {
      if (slot_ev[s][e].signaledValue < slot_val[s][e]) {
        [cb encodeWaitForEvent:slot_ev[s][e] value:slot_val[s][e]];
        gpu_waits++;
      }
    }
    /* Per-frame staging buffer so CPU never mutates a buffer still queued on prod_q! */
    id<MTLBuffer> frame_buf = [dev newBufferWithLength:(NSUInteger)W * H * 4 * 2 options:MTLResourceStorageModeShared];
    uint32_t *bp = (uint32_t *)[frame_buf contents];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    for (int e = 0; e < 2; e++) {
      uint32_t pixel = ((uint32_t)e << 16) | (uint32_t)f;
      size_t off_u32 = (size_t)e * W * H;
      for (size_t i = 0; i < (size_t)W * H; i++) bp[off_u32 + i] = pixel;
      [be copyFromBuffer:frame_buf sourceOffset:(NSUInteger)off_u32 * 4
       sourceBytesPerRow:W * 4 sourceBytesPerImage:(NSUInteger)W * H * 4 sourceSize:MTLSizeMake(W, H, 1)
               toTexture:rt[e] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
      [be copyFromTexture:rt[e] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(W, H, 1) toTexture:slot_tex[s][e] destinationSlice:0
         destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    }
    [be endEncoding];
    uint64_t wait_v = ++copy_ready_val;
    [cb encodeSignalEvent:copy_ready_ev value:wait_v];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { (void)done; [frame_buf release]; }];
    [cb commit];

    struct WMTVRSubmitInfo info;
    fill_submit_info(&info, slot_tex[s][0], slot_tex[s][1], (uint64_t)f);
    info.wait_event = (obj_handle_t)copy_ready_ev;
    info.wait_value = wait_v;
    for (int e = 0; e < 2; e++) {
      info.signal_event[e] = (obj_handle_t)slot_ev[s][e];
      info.signal_value[e] = ++slot_val[s][e];
    }
    CHECK(wmtr_vr_submit(L.vr, &info) == 0, "4-slot frame %d submit", f);
    usleep(2000); /* 2 ms frame interval -> guarantees both active blits and drops during 10 ms stalls */
  }
  atomic_store(&prod_finished, 1);

  dispatch_semaphore_wait(host_done, DISPATCH_TIME_FOREVER);
  dispatch_release(host_done);
  struct wmtr_vr_stats st;
  wmtr_vr_get_stats(L.vr, &st);
  CHECK(st.sent >= 8 && (uint64_t)atomic_load(&host_received) == st.sent,
        "received %d/%llu sent frames (dropped=%llu)", atomic_load(&host_received), st.sent, st.dropped);
  CHECK(atomic_load(&host_failures) == 0, "4-slot RT race check failures=%d (gpu_waits=%d)",
        atomic_load(&host_failures), gpu_waits);
  printf("4-slot RT race check: %llu/%d delivered (%llu dropped), 0 corruptions, %d slot GPU waits\n",
         st.sent, TOTAL_FRAMES, st.dropped, gpu_waits);

  for (int s = 0; s < 4; s++) for (int e = 0; e < 2; e++) { [slot_tex[s][e] release]; [slot_ev[s][e] release]; }
  for (int e = 0; e < 2; e++) [rt[e] release];
  [copy_ready_ev release]; [prod_q release];
  close_fake_link(&L, YES);
}

static void test_shared_event_monotonic_race(id<MTLDevice> dev) {
  /* Regression for CPU-vs-GPU signaledValue TOCTOU:
   * Blit 1 (ev, base+1, gated on delay) -> dropped/SIGNAL_ONLY (ev, base+2) -> Blit 2 (ev, base+3, no wait).
   * Ev must strictly stay monotonic (never regress from base+3 back to base+2) and end at base+3. */
  struct fake_host_link L = open_fake_link();
  id<MTLTexture> tex_l = make_test_tex(dev, 64, 64, 0x11111111u);
  id<MTLTexture> tex_r = make_test_tex(dev, 64, 64, 0x22222222u);
  id<MTLSharedEvent> gate_ev = [dev newSharedEvent];
  id<MTLSharedEvent> ev = [dev newSharedEvent];
  id<MTLCommandQueue> q_delay = [dev newCommandQueue];

  struct WMTVRSubmitInfo info;
  struct vrl_submit sub;
  uint64_t gate_val = 0;
  int regressions = 0;
  for (int round = 0; round < 25; round++) {
    uint64_t base = (uint64_t)round * 3u;
    uint64_t gval = ++gate_val;
    /* Schedule Blit 1 waiting on gate_ev, then SIGNAL_ONLY(base+2), then Blit 2(base+3) without waiting */
    fill_submit_info(&info, tex_l, tex_r, (uint64_t)(round * 3 + 1));
    info.wait_event = (obj_handle_t)gate_ev; info.wait_value = gval;
    info.signal_event[0] = (obj_handle_t)ev; info.signal_value[0] = base + 1;
    CHECK(wmtr_vr_submit(L.vr, &info) == 0, "monotonic round %d blit 1", round);

    memset(&info, 0, sizeof info);
    info.flags = WMTVR_SUBMIT_SIGNAL_ONLY;
    info.signal_event[0] = (obj_handle_t)ev; info.signal_value[0] = base + 2;
    CHECK(wmtr_vr_submit(L.vr, &info) == 0, "monotonic round %d signal_only", round);

    fill_submit_info(&info, tex_l, tex_r, (uint64_t)(round * 3 + 3));
    info.signal_event[0] = (obj_handle_t)ev; info.signal_value[0] = base + 3;
    CHECK(wmtr_vr_submit(L.vr, &info) == 0, "monotonic round %d blit 2", round);

    /* Trigger gate_ev from a separate GPU queue so Blit 1, signal(2), and Blit 2(3) execute tightly back-to-back */
    id<MTLCommandBuffer> gcb = [q_delay commandBuffer];
    [gcb encodeSignalEvent:gate_ev value:gval];
    [gcb commit];

    uint64_t prev = ev.signaledValue;
    for (int poll_i = 0; poll_i < 2000; poll_i++) {
      uint64_t cur = ev.signaledValue;
      if (cur < prev) regressions++;
      prev = cur;
      if (cur == base + 3) break;
      usleep(50);
    }
    CHECK(prev == base + 3, "monotonic round %d ended at %llu (got %llu)", round, base + 3, prev);
    for (int k = 0; k < 2; k++) {
      CHECK(recv_vr_pkt(L.host_fd, VRL_SUBMIT, &sub, sizeof sub, 2000), "monotonic round %d submit %d", round, k);
      for (int e = 0; e < 2; e++) send_vrl_release(L.host_fd, sub.eye[e].swapchain, sub.eye[e].image, sub.frame_id);
    }
  }
  CHECK(regressions == 0, "zero signaledValue regressions observed (%d)", regressions);

  /* Also verify Metal encodeSignalEvent never regresses when signaling a lower value than already signaled */
  memset(&info, 0, sizeof info);
  info.flags = WMTVR_SUBMIT_SIGNAL_ONLY;
  info.signal_event[0] = (obj_handle_t)ev; info.signal_value[0] = 2;
  CHECK(wmtr_vr_submit(L.vr, &info) == 0, "lower signal_only");
  usleep(5000);
  CHECK(ev.signaledValue >= 75, "lower encodeSignalEvent did not regress signaledValue (%llu)", ev.signaledValue);

  [tex_l release]; [tex_r release]; [gate_ev release]; [ev release]; [q_delay release];
  close_fake_link(&L, YES);
}

static void test_stale_release_frame_id_ignored(id<MTLDevice> dev) {
  struct fake_host_link L = open_fake_link();
  id<MTLTexture> tex_l = make_test_tex(dev, 64, 64, 0x11111111u);
  id<MTLTexture> tex_r = make_test_tex(dev, 64, 64, 0x22222222u);
  struct WMTVRSubmitInfo info;
  struct vrl_submit subs[3];
  for (int f = 0; f < 3; f++) {
    fill_submit_info(&info, tex_l, tex_r, (uint64_t)(100 + f));
    CHECK(wmtr_vr_submit(L.vr, &info) == 0, "stale-rel submit %d", f);
    CHECK(recv_vr_pkt(L.host_fd, VRL_SUBMIT, &subs[f], sizeof subs[f], 2000), "stale-rel recv %d", f);
  }
  struct wmtr_vr_stats s0;
  wmtr_vr_get_stats(L.vr, &s0);
  /* Send stale VRL_RELEASE with wrong frame_id (999 and 0) for all 3 busy images: none may be freed. */
  for (int f = 0; f < 3; f++) {
    for (int e = 0; e < 2; e++) {
      send_vrl_release(L.host_fd, subs[f].eye[e].swapchain, subs[f].eye[e].image, 999);
      send_vrl_release(L.host_fd, subs[f].eye[e].swapchain, subs[f].eye[e].image, 0);
    }
  }
  CHECK(wait_until_cond(1000, ^BOOL {
    struct wmtr_vr_stats cur; wmtr_vr_get_stats(L.vr, &cur);
    return cur.released >= s0.released + 12;
  }), "stale releases drained");
  fill_submit_info(&info, tex_l, tex_r, 200);
  CHECK(wmtr_vr_submit(L.vr, &info) == 0, "submit while all slots still busy");
  struct wmtr_vr_stats s1;
  wmtr_vr_get_stats(L.vr, &s1);
  CHECK(s1.dropped == s0.dropped + 1, "stale VRL_RELEASE must not free busy slot (dropped %llu -> %llu)",
        s0.dropped, s1.dropped);
  /* Send exact matching frame_id for image 0 -> next submit succeeds. */
  for (int e = 0; e < 2; e++)
    send_vrl_release(L.host_fd, subs[0].eye[e].swapchain, subs[0].eye[e].image, subs[0].frame_id);
  usleep(20000);
  fill_submit_info(&info, tex_l, tex_r, 201);
  CHECK(wmtr_vr_submit(L.vr, &info) == 0, "submit after matching release");
  struct vrl_submit got201;
  CHECK(recv_vr_pkt(L.host_fd, VRL_SUBMIT, &got201, sizeof got201, 2000) && got201.frame_id == 201,
        "matching VRL_RELEASE freed slot for frame 201");
  [tex_l release]; [tex_r release];
  close_fake_link(&L, YES);
}

int main(void) { @autoreleasepool {
  id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
  if (!dev) { fprintf(stderr, "No Metal device available\n"); return 77; }

  test_normal_and_shared_events(dev);
  test_drop_on_full_and_shared_ordering(dev);
  test_shared_event_monotonic_race(dev);
  test_null_vr_and_error_paths(dev);
  test_host_early_release_while_pending(dev);
  test_4slot_rt_race_under_stall(dev);
  test_stale_release_frame_id_ignored(dev);

  printf("%s: %d checks, %d failures\n", g_failures ? "FAIL" : "PASS", g_checks, g_failures);
  return g_failures ? 1 : 0;
} }
