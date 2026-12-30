/* wmtr_fx_test: verifies Step 2 D2D overlay views, MetalFX SpatialScaler, the hand-over of frames to the
 * launcher's frame generator (CFrameGeneration), 4-format TBDR cursor
 * fusion, call 146 vr_signal_fallback, partial-nil MSAA resolve downgrade, >4096 dynamic maps
 * with tombstone reinsertion, and WMTR_F_LOW_PRIORITY QoS routing under MTL_DEBUG_LAYER=1. */
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/message.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define WINEMETAL_API
#include "winemetal_thunks.h"
#include "airconv_thunks.h"
#include "wmtr_wire.h"
#include "wmtr_transport.h"
#include "wmtr_host.h"
#include "wmtr_vr.h"
#include "vrlink.h"
#include "steamac_vr_guest.h"
#import "CFrameGeneration.h"

typedef int NTSTATUS;
typedef NTSTATUS (*fn_t)(void *);
extern const void *__wine_unix_call_funcs[];
extern void wmtr_set_low_priority(int enabled);

static int failures;
#define CHECK(c, ...) do { if (!(c)) { failures++; fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

/* Minimal real-Metal + tracked-qos implementation table for wmtr_host.m */
static _Atomic int impl_present_count;
static _Atomic int qos_call76, qos_call29;
static id<MTLTexture> last_render_color0;
static _Atomic uint64_t last_drawable_tex_host;
static id<MTLDevice> g_dev;
static MTLTextureDescriptor *g_msd;

static NTSTATUS fx_retain(void *a) {
  id obj = (id)(uintptr_t)((struct unixcall_generic_obj_noret *)a)->handle;
  [obj retain];
  return 0;
}
static NTSTATUS fx_release(void *a) {
  id obj = (id)(uintptr_t)((struct unixcall_generic_obj_noret *)a)->handle;
  [obj release];
  return 0;
}
static NTSTATUS fx_cmd_buf(void *a) {
  struct unixcall_generic_obj_obj_ret *p = a;
  p->ret = (obj_handle_t)[(id<MTLCommandQueue>)p->handle commandBuffer];
  return 0;
}
static NTSTATUS fx_commit(void *a) {
  [(id<MTLCommandBuffer>)((struct unixcall_generic_obj_noret *)a)->handle commit];
  return 0;
}
static NTSTATUS fx_wait_done(void *a) {
  [(id<MTLCommandBuffer>)((struct unixcall_generic_obj_noret *)a)->handle waitUntilCompleted];
  return 0;
}
static NTSTATUS fx_new_compute_pso(void *a) {
  atomic_store(&qos_call29, (int)qos_class_self());
  ((struct unixcall_mtldevice_newcomputepso *)a)->ret_pso = 0;
  return 0;
}
static NTSTATUS fx_render_enc(void *a) {
  struct unixcall_generic_obj_uint64_obj_ret *p = a;
  const struct WMTRenderPassInfo *info = (const struct WMTRenderPassInfo *)(uintptr_t)p->arg;
  MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
  if (info && info->colors[0].texture) {
    last_render_color0 = (id<MTLTexture>)(uintptr_t)info->colors[0].texture;
    rpd.colorAttachments[0].texture = last_render_color0;
    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
    rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.25, 0.5, 0.75, 1.0);
    if (info->colors[0].resolve_texture) {
      rpd.colorAttachments[0].resolveTexture = (id<MTLTexture>)(uintptr_t)info->colors[0].resolve_texture;
      rpd.colorAttachments[0].storeAction = (MTLStoreAction)info->colors[0].store_action;
    } else {
      rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
    }
  }
  p->ret = (obj_handle_t)[(id<MTLCommandBuffer>)p->handle renderCommandEncoderWithDescriptor:rpd];
  return 0;
}
static NTSTATUS fx_end_enc(void *a) {
  [(id<MTLCommandEncoder>)((struct unixcall_generic_obj_noret *)a)->handle endEncoding];
  return 0;
}
static NTSTATUS fx_render_encode_cmds(void *a) {
  struct unixcall_generic_obj_cmd_noret *p = a;
  id<MTLRenderCommandEncoder> enc = (id<MTLRenderCommandEncoder>)(uintptr_t)p->encoder;
  for (const struct wmtcmd_base *c = p->cmd_head.ptr; c; c = c->next.ptr) {
    if (c->type == WMTRenderCommandEndEncoding) [enc endEncoding];
  }
  return 0;
}
static NTSTATUS fx_present(void *a) {
  struct unixcall_generic_obj_obj_noret *p = a;
  atomic_fetch_add(&impl_present_count, 1);
  [(id<MTLCommandBuffer>)p->handle presentDrawable:(id<MTLDrawable>)p->arg];
  return 0;
}
static NTSTATUS fx_present_dur(void *a) {
  struct unixcall_generic_obj_obj_double_noret *p = a;
  atomic_fetch_add(&impl_present_count, 1);
  [(id<MTLCommandBuffer>)p->handle presentDrawable:(id<MTLDrawable>)p->arg0 afterMinimumDuration:p->arg1];
  return 0;
}
static NTSTATUS fx_drawable_tex(void *a) {
  struct unixcall_generic_obj_obj_ret *p = a;
  p->ret = p->handle ? (obj_handle_t)[(id<CAMetalDrawable>)p->handle texture] : 0;
  atomic_store(&last_drawable_tex_host, p->ret);
  return 0;
}
static NTSTATUS fx_new_queue(void *a) {
  struct unixcall_generic_obj_uint64_obj_ret *p = a;
  p->ret = (obj_handle_t)[(id<MTLDevice>)p->handle newCommandQueue];
  return 0;
}
static NTSTATUS fx_new_event(void *a) {
  struct unixcall_generic_obj_obj_ret *p = a;
  p->ret = (obj_handle_t)[(id<MTLDevice>)p->handle newSharedEvent];
  return 0;
}
static NTSTATUS fx_new_tex(void *a) {
  struct unixcall_mtldevice_newtexture *p = a;
  p->ret = (obj_handle_t)[g_dev newTextureWithDescriptor:g_msd];
  return 0;
}
static NTSTATUS fx_next_drawable(void *a) {
  struct unixcall_generic_obj_obj_ret *p = a;
  id<CAMetalDrawable> d = p->handle ? [(CAMetalLayer *)p->handle nextDrawable] : nil;
  p->ret = (obj_handle_t)d;
  if (d) atomic_store(&last_drawable_tex_host, (uint64_t)(uintptr_t)[d texture]);
  return 0;
}
static NTSTATUS fx_set_props(void *a) {
  struct unixcall_generic_obj_constptr_noret *lp = a;
  CAMetalLayer *layer = (CAMetalLayer *)(uintptr_t)lp->handle;
  const struct WMTLayerProps *props = lp->arg.ptr;
  if (layer && props) {
    dispatch_block_t apply = ^{
      layer.drawableSize = CGSizeMake(props->drawable_width, props->drawable_height);
      layer.contentsScale = props->contents_scale;
      layer.opaque = props->opaque ? YES : NO;
      layer.displaySyncEnabled = props->display_sync_enabled ? YES : NO;
      layer.framebufferOnly = props->framebuffer_only ? YES : NO;
      layer.pixelFormat = (MTLPixelFormat)props->pixel_format;
    };
    if ([NSThread isMainThread]) apply();
    else dispatch_sync(dispatch_get_main_queue(), apply);
  }
  return 0;
}
static NTSTATUS fx_sm50_compile(void *a) {
  atomic_store(&qos_call76, (int)qos_class_self());
  struct sm50_compile_params *p = a;
  *p->bitcode = (sm50_bitcode_t)(uintptr_t)0x5150;
  p->ret = 0;
  return 0;
}
static _Atomic uint64_t next_bitcode_ptr = 0x100000000ull;
static NTSTATUS fx_sm50_bitcode(void *a) {
  struct sm50_get_compiled_bitcode_params *p = a;
  uint64_t ptr = atomic_fetch_add(&next_bitcode_ptr, 0x100);
  p->data_out->Data = (sm50_ptr64_t)(uintptr_t)ptr;
  p->data_out->Size = 32;
  return 0;
}
static NTSTATUS fx_sm50_destroy_bitcode(void *a) { (void)a; return 0; }
static NTSTATUS fx_dispatch_data(void *a) {
  struct unixcall_generic_obj_uint64_obj_ret *p = a;
  p->ret = p->handle ? (obj_handle_t)[[NSData alloc] initWithBytes:&p->handle length:8] : 0;
  return 0;
}
static NTSTATUS fx_sm50_error(void *a) { (void)a; return 0; }
static NTSTATUS fx_query_display(void *a) {
  struct unixcall_query_display_setting_for_layer *p = a;
  p->version = 1; p->colorspace = 0;
  p->edr_value.maximum_edr_color_component_value = 1.0f;
  p->edr_value.maximum_potential_edr_color_component_value = 1.0f;
  if (p->hdr_metadata.ptr) memset(p->hdr_metadata.ptr, 0, sizeof(struct WMTHDRMetadata));
  return 0;
}
static NTSTATUS fx_noop(void *a) { (void)a; return 0; }

const void *wmtr_impl_funcs[WMTR_NCALLS] = {
  [0] = fx_retain,
  [1] = fx_release,
  [9] = fx_new_queue,
  [11] = fx_cmd_buf,
  [12] = fx_commit,
  [13] = fx_wait_done,
  [21] = fx_new_tex,
  [29] = fx_new_compute_pso,
  [32] = fx_render_enc,
  [33] = fx_end_enc,
  [38] = fx_render_encode_cmds,
  [47] = fx_present,
  [48] = fx_present_dur,
  [66] = fx_drawable_tex,
  [67] = fx_next_drawable,
  [70] = fx_set_props,
  [75] = fx_noop,
  [76] = fx_sm50_compile,
  [77] = fx_sm50_bitcode,
  [78] = fx_sm50_destroy_bitcode,
  [79] = fx_noop,
  [80] = fx_sm50_error,
  [101] = fx_query_display,
  [106] = fx_new_event,
  [114] = fx_dispatch_data,
};

/* ---------------- In-memory loopback transport ---------------- */
static void *blob_base[WMTR_MAX_BLOBS];
static uint64_t blob_size[WMTR_MAX_BLOBS];
static struct wmtr_host *H;

static void *h_blob(void *ctx, uint32_t b, uint64_t *sz) {
  (void)ctx;
  if (b >= WMTR_MAX_BLOBS || !blob_base[b]) return NULL;
  if (sz) *sz = blob_size[b];
  return blob_base[b];
}
static void h_wake(void *ctx, uint32_t slot) { (void)ctx; (void)slot; }
static struct wmtr_host_ops h_ops = { h_blob, h_wake, wmtr_present_create_view, wmtr_present_release_view, NULL };

static void *t_open_ring(struct wmtr_transport *t, uint64_t size) {
  (void)t;
  void *p = NULL;
  posix_memalign(&p, WMTR_PAGE, size);
  memset(p, 0, size);
  struct wmtr_ring *R = p;
  R->magic = WMTR_RING_MAGIC; R->version = WMTR_VERSION;
  blob_base[0] = R; blob_size[0] = size;
  H = wmtr_host_create(R, &h_ops, NULL);
  return R;
}
static void *t_add_blob(struct wmtr_transport *t, uint32_t b, uint64_t size) {
  (void)t;
  void *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
  if (p == MAP_FAILED) return NULL;
  blob_base[b] = p; blob_size[b] = size;
  return p;
}
static void t_release_blob(struct wmtr_transport *t, uint32_t b, void *base, uint64_t size) {
  (void)t;
  if (base == blob_base[b] && size == blob_size[b]) {
    munmap(blob_base[b], size); blob_base[b] = NULL; blob_size[b] = 0;
  }
}
static void t_kick(struct wmtr_transport *t) { (void)t; wmtr_host_kick(H); }
static void t_wait(struct wmtr_transport *t, volatile uint64_t *d, uint64_t seq, uint32_t slot, uint64_t spin_ns) {
  (void)t; (void)slot; (void)spin_ns;
  while (__atomic_load_n(d, __ATOMIC_ACQUIRE) < seq) sched_yield();
}
struct wmtr_transport *wmtr_transport_create(void) {
  struct wmtr_transport *t = calloc(1, sizeof *t);
  t->open_ring = t_open_ring; t->add_blob = t_add_blob;
  t->kick = t_kick; t->wait = t_wait; t->release_blob = t_release_blob;
  return t;
}

static NTSTATUS remote(int call, void *p) { return ((fn_t)__wine_unix_call_funcs[call])(p); }

@interface MockNilLayer : CAMetalLayer
@end
@implementation MockNilLayer
- (id<CAMetalDrawable>)nextDrawable { return nil; }
@end

@interface MockVMView : NSView
@property(nonatomic) BOOL gameLayersVisible;
@property(nonatomic, strong) NSMutableArray<CAMetalLayer *> *attached;
@property int attachCalls, removeCalls;
@end
@implementation MockVMView
- (instancetype)initWithFrame:(NSRect)r {
  if ((self = [super initWithFrame:r])) {
    _attached = [[NSMutableArray alloc] init];
    _gameLayersVisible = YES;
  }
  return self;
}
- (void)dealloc { [_attached release]; [super dealloc]; }
- (void)attachGameLayer:(CAMetalLayer *)l {
  _attachCalls++;
  [_attached addObject:l];
  l.hidden = !_gameLayersVisible;
  [self.layer addSublayer:l];
}
- (void)removeGameLayer:(CAMetalLayer *)l {
  _removeCalls++;
  [_attached removeObject:l];
  [l removeFromSuperlayer];
}
@end

/* the launcher's frame cap, as wmtr_host.m finds it */
static _Atomic double cap_interval;
__attribute__((visibility("default"), used)) double steamac_game_present_interval(void) { return atomic_load(&cap_interval); }

/* Stands in for the launcher's generator: what does wmtr_host give it? */
@interface MockGenerator : NSObject <FXFramePresenting> {
@public
  int waits, submits, standIns, bypassed;
  double lastDuration;
  BOOL taking;
  id<CAMetalDrawable> lastStandIn;
}
@end
@interface MockFrame : NSObject <FXFrameStandIn> {
@public
  MockGenerator *generator;
  id<MTLTexture> texture;
  CAMetalLayer *layer;
  void (^overlay)(id<MTLCommandBuffer>, id<MTLTexture>);
}
@end
@implementation MockFrame
- (id<MTLTexture>)texture { return texture; }
- (CAMetalLayer *)layer { return layer; }
- (id<FXFramePresenting>)frameGenerator { return generator; }
- (NSUInteger)drawableID { return 0; }
- (CFTimeInterval)presentedTime { return 0; }
- (void)present {}
- (void)presentAtTime:(CFTimeInterval)time {}
- (void)presentAfterMinimumDuration:(CFTimeInterval)duration {}
- (void)addPresentedHandler:(MTLDrawablePresentedHandler)handler {}
- (void)setOverlay:(void (^)(id<MTLCommandBuffer>, id<MTLTexture>))draw { [overlay release]; overlay = [draw copy]; }
- (void)dealloc { [overlay release]; [generator release]; [texture release]; [layer release]; [super dealloc]; }
@end
@implementation MockGenerator
- (void)waitForSlot { waits++; }
- (id<CAMetalDrawable>)nextFrame:(CAMetalLayer *)layer {
  if (!taking) return nil;
  MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:layer.pixelFormat
      width:(NSUInteger)layer.drawableSize.width height:(NSUInteger)layer.drawableSize.height mipmapped:NO];
  d.storageMode = MTLStorageModePrivate;
  d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
  MockFrame *f = [[[MockFrame alloc] init] autorelease];
  f->texture = [g_dev newTextureWithDescriptor:d];
  f->generator = [self retain];
  f->layer = [layer retain];
  return f;
}
- (BOOL)submitDrawable:(id<CAMetalDrawable>)drawable buffer:(id<MTLCommandBuffer>)buffer
              duration:(double)duration bypass:(BOOL)bypass {
  submits++;
  lastDuration = duration;
  BOOL standIn = [drawable isKindOfClass:[MockFrame class]];
  standIns += standIn;
  [lastStandIn release];
  lastStandIn = standIn ? [drawable retain] : nil;
  bypassed += bypass;
  taking = !bypass;
  return taking || standIn;
}
@end
static void
rgb_of(const void *p, MTLPixelFormat pf, float c[3]) {
  if (pf == MTLPixelFormatRGBA16Float) {
    for (int i = 0; i < 3; i++) c[i] = ((const __fp16 *)p)[i];
  } else if (pf == MTLPixelFormatRGB10A2Unorm) {
    for (int i = 0; i < 3; i++) c[i] = (*(const uint32_t *)p >> (10 * i) & 1023) / 1023.0f;
  } else {
    for (int i = 0; i < 3; i++) c[i] = ((const uint8_t *)p)[i] / 255.0f;
  }
}
/* pixels that are neither the game's one colour, in the centre, nor a black bar; the scaler rounds a little */
static unsigned
cursor_pixels(id<MTLCommandQueue> q, id<MTLTexture> t, void (^over)(id<MTLCommandBuffer>, id<MTLTexture>)) {
  size_t w = t.width, h = t.height, bpp = t.pixelFormat == MTLPixelFormatRGBA16Float ? 8 : 4;
  id<MTLBuffer> out = [t.device newBufferWithLength:w * h * bpp options:MTLResourceStorageModeShared];
  id<MTLCommandBuffer> cb = [q commandBuffer];
  if (over) over(cb, t);
  id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
  [blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
               toBuffer:out destinationOffset:0 destinationBytesPerRow:w * bpp destinationBytesPerImage:w * h * bpp];
  [blit endEncoding];
  [cb commit];
  [cb waitUntilCompleted];
  float game[3], px[3];
  rgb_of((const uint8_t *)out.contents + (h / 2 * w + w / 2) * bpp, t.pixelFormat, game);
  unsigned n = 0;
  for (size_t i = 0; i < w * h; i++) {
    rgb_of((const uint8_t *)out.contents + i * bpp, t.pixelFormat, px);
    float off = 0, light = 0;
    for (int c = 0; c < 3; c++) {
      off = fmaxf(off, fabsf(px[c] - game[c]));
      light = fmaxf(light, px[c]);
    }
    n += light > 0.05f && off > 0.05f;
  }
  [out release];
  return n;
}
static void capture_nothing(void *user, void *cb, void *drawable) { (void)user; (void)cb; (void)drawable; }

static void
exercise_fx_format(id<MTLDevice> dev, obj_handle_t q_h, id<MTLCommandQueue> q_obj, MockVMView *vm, NSWindow *win,
                   MTLPixelFormat pf, uint32_t gw, uint32_t gh, uint32_t bw, uint32_t bh,
                   int use_spatial, int use_fg) {
  wmtr_view_set_backing(bw, bh, 1.0f, (float)bw, (float)bh);
  wmtr_fx_configure(use_spatial, 0, 0.0f, 1.0f);

  uint8_t cur_px[16 * 16 * 4];
  for (int i = 0; i < 16 * 16; i++) {
    cur_px[i * 4 + 0] = 255; cur_px[i * 4 + 1] = 255; cur_px[i * 4 + 2] = 255; cur_px[i * 4 + 3] = 200;
  }
  wmtr_cursor_set_image(cur_px, 16, 16, 16 * 4, (uint64_t)pf + 1);
  wmtr_cursor_set_state(1, 0, 0.25f, 0.25f, 16.0f / bw, 16.0f / bh);

  struct unixcall_create_metal_view_from_hwnd cv = {.hwnd = (uint64_t)pf + 100, .device = (obj_handle_t)dev};
  CHECK(remote(72, &cv) == 0 && cv.ret_view != 0 && cv.ret_layer != 0,
        "call 72 create_view fmt=%lu failed", (unsigned long)pf);
  CAMetalLayer *layer = (CAMetalLayer *)(uintptr_t)cv.ret_layer;
  dispatch_sync(dispatch_get_main_queue(), ^{
    CHECK([vm.attached containsObject:layer], "attachGameLayer not used");
    CHECK(layer.backgroundColor && CGColorGetAlpha(layer.backgroundColor) >= 1.0, "missing opaque backgroundColor");
    CHECK(layer.maximumDrawableCount == 2, "maximumDrawableCount != 2 (%lu)", (unsigned long)layer.maximumDrawableCount);
    layer.frame = vm.layer.bounds;
    (void)win;
  });

  MockGenerator *gen = use_fg ? [[MockGenerator alloc] init] : nil;
  if (gen) objc_setAssociatedObject(layer, fx_framegen_key(), gen, OBJC_ASSOCIATION_RETAIN);

  struct WMTLayerProps props = {
    .pixel_format = (uint64_t)pf,
    .drawable_width = gw,
    .drawable_height = gh,
    .contents_scale = 1.0f,
    .opaque = true,
    .display_sync_enabled = true,
    .framebuffer_only = true,
  };
  struct unixcall_generic_obj_constptr_noret sp = {.handle = cv.ret_layer, .arg = {&props}};
  CHECK(remote(70, &sp) == 0, "call 70 fmt=%lu", (unsigned long)pf);

  /* With a generator: a real drawable first, its stand-ins after that, and the cap from frame 2 on. */
  int native_before = atomic_load(&impl_present_count);
  for (int f = 0; f < 4; f++) {
    if (gen && f == 2) atomic_store(&cap_interval, 1.0 / 30);
    struct unixcall_generic_obj_ret pool = {0};
    CHECK(remote(10, &pool) == 0 && pool.ret != 0, "vpool push frame %d", f);
    struct unixcall_generic_obj_obj_ret nd = {.handle = cv.ret_layer};
    CHECK(remote(67, &nd) == 0 && nd.ret != 0, "call 67 frame %d fmt=%lu", f, (unsigned long)pf);
    struct unixcall_generic_obj_obj_ret dt = {.handle = nd.ret};
    CHECK(remote(66, &dt) == 0 && dt.ret != 0, "call 66 frame %d fmt=%lu", f, (unsigned long)pf);
    struct unixcall_generic_obj_obj_ret cb = {.handle = q_h};
    CHECK(remote(11, &cb) == 0 && cb.ret != 0, "call 11 frame %d fmt=%lu", f, (unsigned long)pf);

    struct WMTRenderPassInfo rpi;
    memset(&rpi, 0, sizeof rpi);
    rpi.colors[0].texture = dt.ret;
    rpi.colors[0].load_action = WMTLoadActionClear;
    rpi.colors[0].store_action = WMTStoreActionStore;
    rpi.render_target_width = gw;
    rpi.render_target_height = gh;
    struct unixcall_generic_obj_uint64_obj_ret re = {.handle = cb.ret, .arg = (uint64_t)(uintptr_t)&rpi};
    last_render_color0 = nil;
    CHECK(remote(32, &re) == 0 && re.ret != 0, "call 32 frame %d fmt=%lu", f, (unsigned long)pf);

    struct wmtcmd_base endc = {.type = WMTRenderCommandEndEncoding};
    struct unixcall_generic_obj_cmd_noret ec = {.encoder = re.ret, .cmd_head = {&endc}};
    CHECK(remote(38, &ec) == 0, "call 38 frame %d", f);

    int before_p = atomic_load(&impl_present_count);
    struct unixcall_generic_obj_obj_double_noret pr = {.handle = cb.ret, .arg0 = nd.ret, .arg1 = 1.0 / 120.0};
    CHECK(remote(48, &pr) == 0, "call 48 frame %d", f);
    struct unixcall_generic_obj_noret cm = {.handle = cb.ret};
    CHECK(remote(12, &cm) == 0, "call 12 frame %d", f);
    struct unixcall_generic_obj_noret wd = {.handle = cb.ret};
    CHECK(remote(13, &wd) == 0, "call 13 frame %d", f);
    /* calls 67 and 48 are not waited for: look only now */
    if (use_spatial || gen) {
      CHECK(atomic_load(&impl_present_count) == before_p, "double presentDrawable in FX call 48!");
    }
    if (gen) {
      CHECK(!layer.framebufferOnly, "frame %d: a generated layer is framebufferOnly", f);
      CHECK(gen->waits == f + 1 && gen->submits == f + 1 && gen->standIns == f && !gen->bypassed,
            "generator frame %d: %d waits, %d submits, %d stand-ins, %d bypassed", f, gen->waits, gen->submits,
            gen->standIns, gen->bypassed);
      CHECK(gen->lastDuration == (f < 2 ? 1.0 / 120 : 1.0 / 30), "frame %d: duration %f", f, gen->lastDuration);
      if (f > 0) { /* the cursor goes over the generator's pictures, not into the frame it interpolates */
        MockFrame *frame = (MockFrame *)gen->lastStandIn;
        CHECK(frame && frame->overlay, "frame %d fmt=%lu: no overlay", f, (unsigned long)pf);
        unsigned without = cursor_pixels(q_obj, frame->texture, nil);
        unsigned with = cursor_pixels(q_obj, frame->texture, frame->overlay);
        CHECK(without == 0 && with > 0, "frame %d fmt=%lu sp=%d: %u cursor pixels in the frame, %u with the overlay",
              f, (unsigned long)pf, use_spatial, without, with);
      }
    }
    if (use_spatial) {
      CHECK(last_render_color0 != nil &&
            (uint64_t)(uintptr_t)last_render_color0 != atomic_load(&last_drawable_tex_host),
            "FX call 32 fmt=%lu f=%d sp=%d fg=%d color0=%llx drv=%llx",
            (unsigned long)pf, f, use_spatial, use_fg,
            (unsigned long long)(uintptr_t)last_render_color0,
            (unsigned long long)atomic_load(&last_drawable_tex_host));
    }

    struct unixcall_generic_obj_noret rel_pool = {.handle = pool.ret};
    CHECK(remote(1, &rel_pool) == 0, "vpool pop frame %d", f);
  }
  atomic_store(&cap_interval, 0);
  if (gen) {
    CHECK(atomic_load(&impl_present_count) == native_before, "the generator's frames were also presented natively");
    /* Stream capture bypasses the generator. Its layer stays open for the stream, and is the game's again after it. */
    for (int f = 0; f < 3; f++) {
      if (f == 0) wmtr_stream_capture_set(capture_nothing, NULL);
      if (f == 1) objc_setAssociatedObject(layer, fx_framegen_key(), nil, OBJC_ASSOCIATION_RETAIN);
      if (f == 2) wmtr_stream_capture_set(NULL, NULL);
      struct unixcall_generic_obj_ret pool = {0}; remote(10, &pool);
      struct unixcall_generic_obj_obj_ret nd = {.handle = cv.ret_layer};
      CHECK(remote(67, &nd) == 0 && nd.ret, "call 67 without the generator, step %d", f);
      struct unixcall_generic_obj_obj_ret cb = {.handle = q_h}; remote(11, &cb);
      int before_p = atomic_load(&impl_present_count);
      struct unixcall_generic_obj_obj_noret pr = {.handle = cb.ret, .arg = nd.ret};
      CHECK(remote(47, &pr) == 0, "call 47 step %d", f);
      struct unixcall_generic_obj_noret cm = {.handle = cb.ret}; remote(12, &cm); remote(13, &cm);
      CHECK(layer.framebufferOnly == (f == 2 && !use_spatial), "step %d: framebufferOnly %d", f, layer.framebufferOnly);
      if (f == 0) CHECK(gen->bypassed == 1 && gen->submits == 5, "capture must bypass the generator");
      else CHECK(gen->submits == 5 && atomic_load(&impl_present_count) == before_p + 1,
                 "step %d: %d submits, %d native presents", f, gen->submits, atomic_load(&impl_present_count) - before_p);
      struct unixcall_generic_obj_noret rel_pool = {.handle = pool.ret}; remote(1, &rel_pool);
    }
    [gen->lastStandIn release];
    gen->lastStandIn = nil;
    [gen release];
  }
  id<MTLCommandBuffer> drain = [q_obj commandBuffer];
  [drain commit];
  [drain waitUntilCompleted];
  struct unixcall_generic_obj_noret rel_v = {.handle = cv.ret_view};
  CHECK(remote(73, &rel_v) == 0, "call 73 release_view");
}

/* The launcher's own generator on a layer that DXMT made framebufferOnly: it must take the frames. */
static void
exercise_real_generator(id<MTLDevice> dev, obj_handle_t q_h, NSWindow *win) {
  wmtr_fx_configure(0, 0, 0.0f, 1.0f);
  struct unixcall_create_metal_view_from_hwnd cv = {.hwnd = 500, .device = (obj_handle_t)dev};
  CHECK(remote(72, &cv) == 0 && cv.ret_layer != 0, "create_view for the generator");
  CAMetalLayer *layer = (CAMetalLayer *)(uintptr_t)cv.ret_layer;
  struct WMTLayerProps props = {.pixel_format = (enum WMTPixelFormat)MTLPixelFormatRGB10A2Unorm, .drawable_width = 256,
                                .drawable_height = 256, .contents_scale = 1.0f, .opaque = true, .framebuffer_only = true};
  struct unixcall_generic_obj_constptr_noret sp = {.handle = cv.ret_layer, .arg = {&props}};
  CHECK(remote(70, &sp) == 0, "call 70 for the generator");
  __block int attached = 0;
  dispatch_sync(dispatch_get_main_queue(), ^{
    CHECK(layer.framebufferOnly, "the layer must start framebufferOnly");
    fx_framegen_configure(layer, win, 42);
    attached = fx_framegen_for_layer(layer) != nil;
  });
  int before = atomic_load(&impl_present_count);
  for (int f = 0; attached && f < 12; f++) {
    struct unixcall_generic_obj_ret pool = {0}; remote(10, &pool);
    struct unixcall_generic_obj_obj_ret nd = {.handle = cv.ret_layer};
    CHECK(remote(67, &nd) == 0 && nd.ret, "generator call 67 frame %d", f);
    struct unixcall_generic_obj_obj_ret dt = {.handle = nd.ret}, cb = {.handle = q_h};
    CHECK(remote(66, &dt) == 0 && dt.ret, "generator call 66 frame %d", f);
    CHECK(remote(11, &cb) == 0 && cb.ret, "generator call 11 frame %d", f);
    struct WMTRenderPassInfo rpi;
    memset(&rpi, 0, sizeof rpi);
    rpi.colors[0].texture = dt.ret;
    rpi.colors[0].load_action = WMTLoadActionClear;
    rpi.colors[0].store_action = WMTStoreActionStore;
    rpi.render_target_width = rpi.render_target_height = 256;
    struct unixcall_generic_obj_uint64_obj_ret re = {.handle = cb.ret, .arg = (uint64_t)(uintptr_t)&rpi};
    CHECK(remote(32, &re) == 0 && re.ret, "generator call 32 frame %d", f);
    struct unixcall_generic_obj_noret ee = {.handle = re.ret}; remote(33, &ee);
    struct unixcall_generic_obj_obj_noret pr = {.handle = cb.ret, .arg = nd.ret};
    CHECK(remote(47, &pr) == 0, "generator call 47 frame %d", f);
    struct unixcall_generic_obj_noret cm = {.handle = cb.ret}; remote(12, &cm); remote(13, &cm);
    struct unixcall_generic_obj_noret rel_pool = {.handle = pool.ret}; remote(1, &rel_pool);
    usleep(40000);
  }
  if (attached) dispatch_sync(dispatch_get_main_queue(), ^{
    FXFrameGenStatus s = fx_framegen_status(layer);
    printf("wmtr_fx_test: generator state %ld, %.1f fps drawn, %.1f shown, %d native presents\n", (long)s.state, s.fps,
           s.shown, atomic_load(&impl_present_count) - before);
    CHECK(s.fps > 0 && s.state != FXFrameGenStateFormat && s.state != FXFrameGenStateFailed &&
          s.state != FXFrameGenStateBypassed, "the generator refused the frames (state %ld)", (long)s.state);
    CHECK(atomic_load(&impl_present_count) == before, "taken frames were also presented natively");
    fx_framegen_configure(layer, nil, 0);
  });
  struct unixcall_generic_obj_noret rel_v = {.handle = cv.ret_view};
  CHECK(remote(73, &rel_v) == 0, "release the generator's view");
}

int main(void) {
  setenv("WMTR_PRESENT", "overlay", 1);
  @autoreleasepool {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    id<MTLCommandQueue> q_obj = [dev newCommandQueue];
    CHECK(dev && q_obj, "Metal device/queue");
    printf("wmtr_fx_test: device=%s\n", [[dev name] UTF8String]);
    fflush(stdout);
    g_dev = dev;

    NSWindow *win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 256, 256)
                                                styleMask:NSWindowStyleMaskBorderless
                                                  backing:NSBackingStoreBuffered defer:NO];
    MockVMView *vm = [[MockVMView alloc] initWithFrame:NSMakeRect(0, 0, 256, 256)];
    vm.wantsLayer = YES;
    [win setContentView:vm];
    [win orderFront:nil];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      /* 0. Create command queue through wmtr so object_checks tracks it cleanly */
      struct unixcall_generic_obj_uint64_obj_ret nq = {.handle = (obj_handle_t)dev};
      CHECK(remote(9, &nq) == 0 && nq.ret != 0, "call 9 newCommandQueue");
      id<MTLCommandQueue> q_live = (id<MTLCommandQueue>)(uintptr_t)nq.ret;

      /* 1. Multi-layer isolation with attachGameLayer / removeGameLayer */
      uint64_t l1 = 0, l2 = 0;
      uint64_t v1 = wmtr_present_create_view(NULL, 1, (void *)dev, &l1);
      uint64_t v2 = wmtr_present_create_view(NULL, 2, (void *)dev, &l2);
      CHECK(v1 != 0 && v2 != 0 && l1 != 0 && l2 != 0, "multi-layer create");
      wmtr_present_release_view(NULL, v1);
      dispatch_sync(dispatch_get_main_queue(), ^{
        CHECK(vm.removeCalls == 1, "removeGameLayer not invoked (%d)", vm.removeCalls);
        CHECK([vm.attached containsObject:(id)(uintptr_t)l2], "releasing layer 1 removed layer 2");
      });
      wmtr_present_release_view(NULL, v2);
      [(id)(uintptr_t)l1 release];
      [(id)(uintptr_t)l2 release];

      /* 2. SpatialScaler, frame generator and 4-format TBDR cursor (1:1 & letterbox & Path A) */
      exercise_fx_format(dev, nq.ret, q_live, vm, win, MTLPixelFormatBGRA8Unorm,      128, 128, 256, 256, 1, 1); /* upscaled, then generated */
      exercise_fx_format(dev, nq.ret, q_live, vm, win, MTLPixelFormatBGRA8Unorm_sRGB, 128, 128, 256, 256, 1, 0);
      exercise_fx_format(dev, nq.ret, q_live, vm, win, MTLPixelFormatRGB10A2Unorm,   128,  96, 256, 256, 1, 1); /* letterbox + HDR PQ */
      exercise_fx_format(dev, nq.ret, q_live, vm, win, MTLPixelFormatRGBA16Float,    128, 128, 256, 256, 0, 1); /* generator only + HDR scRGB */
      exercise_fx_format(dev, nq.ret, q_live, vm, win, MTLPixelFormatRGBA16Float,    128, 128, 256, 256, 1, 0); /* SpatialScaler + HDR scRGB */
      exercise_fx_format(dev, nq.ret, q_live, vm, win, MTLPixelFormatBGRA8Unorm,      256, 256, 256, 256, 0, 0); /* Path A TBDR cursor fusion */
      exercise_real_generator(dev, nq.ret, win);
      wmtr_fx_configure(0, 0, 0.0f, 1.0f);

      /* 3. Call 146 vr_signal_fallback on invalid eye[1].texture */
      struct unixcall_generic_obj_obj_ret ne = {.handle = (obj_handle_t)dev};
      CHECK(remote(106, &ne) == 0 && ne.ret != 0, "call 106 newSharedEvent");
      id<MTLSharedEvent> ev = (id<MTLSharedEvent>)(uintptr_t)ne.ret;
      ev.signaledValue = 1;
      struct unixcall_wmtvr_submit vrsub;
      memset(&vrsub, 0, sizeof vrsub);
      vrsub.info.eye[0].texture = 0xdeadbeef01ull;
      vrsub.info.eye[1].texture = 0xdeadbeef02ull;
      vrsub.info.signal_event[0] = ne.ret;
      vrsub.info.signal_value[0] = 42;
      remote(146, &vrsub);
      for (int w = 0; w < 100 && ev.signaledValue != 42; w++) usleep(1000);
      CHECK(ev.signaledValue == 42, "vr_signal_fallback did not signal valid event (got %llu)",
            (unsigned long long)ev.signaledValue);

      /* 4. Partial-nil WMTRenderPassInfo MSAA resolve downgrade */
      g_msd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:64 height:64 mipmapped:NO];
      g_msd.textureType = MTLTextureType2DMultisample;
      g_msd.sampleCount = 4;
      g_msd.storageMode = MTLStorageModePrivate;
      g_msd.usage = MTLTextureUsageRenderTarget;
      struct WMTTextureInfo nti = {0}; nti.width = 64; nti.height = 64; nti.pixel_format = (enum WMTPixelFormat)MTLPixelFormatBGRA8Unorm;
      struct unixcall_mtldevice_newtexture nt = {.device = (obj_handle_t)dev, .info = {&nti}};
      CHECK(remote(21, &nt) == 0 && nt.ret != 0, "call 21 msaaTex");

      struct unixcall_generic_obj_ret pool4 = {0};
      CHECK(remote(10, &pool4) == 0 && pool4.ret != 0, "vpool4 push");
      MockNilLayer *emptyLayer = [MockNilLayer layer];
      emptyLayer.device = dev;
      struct unixcall_generic_obj_obj_ret nd_nil = {.handle = (obj_handle_t)emptyLayer};
      CHECK(remote(67, &nd_nil) == 0, "nil nextDrawable ok");
      struct unixcall_generic_obj_obj_ret dt_nil = {.handle = nd_nil.ret};
      CHECK(remote(66, &dt_nil) == 0, "nil drawable texture ok");
      struct unixcall_generic_obj_obj_ret cb_msaa = {.handle = nq.ret};
      CHECK(remote(11, &cb_msaa) == 0, "cb ok");
      struct WMTRenderPassInfo rpi;
      memset(&rpi, 0, sizeof rpi);
      rpi.colors[0].texture = nt.ret;
      rpi.colors[0].resolve_texture = dt_nil.ret;
      rpi.colors[0].load_action = WMTLoadActionClear;
      rpi.colors[0].store_action = WMTStoreActionMultisampleResolve;
      rpi.render_target_width = 64; rpi.render_target_height = 64;
      struct unixcall_generic_obj_uint64_obj_ret re_msaa = {.handle = cb_msaa.ret, .arg = (uint64_t)(uintptr_t)&rpi};
      CHECK(remote(32, &re_msaa) == 0 && re_msaa.ret != 0, "partial-nil MSAA downgrade pass");
      struct unixcall_generic_obj_noret end_m = {.handle = re_msaa.ret}; remote(33, &end_m);
      struct unixcall_generic_obj_noret cm_m = {.handle = cb_msaa.ret}; remote(12, &cm_m);
      remote(13, &cm_m);
      struct unixcall_generic_obj_noret rel_pool4 = {.handle = pool4.ret}; remote(1, &rel_pool4);

      /* 5. Dynamic map > 4500 entries + tombstone cleanup */
      for (int i = 0; i < 4500; i++) {
        sm50_bitcode_t bc = NULL;
        struct sm50_get_compiled_bitcode_params gp = {0};
        __typeof__(*gp.data_out) outbc = {0};
        struct sm50_compile_params cp = {.ret = 1, .bitcode = &bc};
        CHECK(remote(76, &cp) == 0, "sm50 compile %d", i);
        gp.bitcode = bc; gp.data_out = &outbc;
        CHECK(remote(77, &gp) == 0 && outbc.Data != 0, "sm50 get bitcode %d", i);
        struct unixcall_generic_obj_uint64_obj_ret dp = {.handle = (obj_handle_t)outbc.Data, .arg = outbc.Size};
        CHECK(remote(114, &dp) == 0 && dp.ret != 0, "dispatch data %d after 4096!", i);
        struct sm50_destroy_bitcode_params dbp = {.bitcode = bc};
        remote(78, &dbp);
        struct unixcall_generic_obj_noret rbc = {.handle = (obj_handle_t)bc}; (void)rbc;
        struct unixcall_generic_obj_noret rdp = {.handle = dp.ret};
        remote(1, &rdp);
      }

      /* 6. WMTR_F_LOW_PRIORITY Class C QoS routing vs call 29 QOS_CLASS_USER_INTERACTIVE */
      wmtr_set_low_priority(1);
      sm50_bitcode_t bcq = NULL;
      struct sm50_compile_params cpq = {.bitcode = &bcq};
      CHECK(remote(76, &cpq) == 0, "low-prio call 76");
      struct WMTComputePipelineInfo cpi;
      memset(&cpi, 0, sizeof cpi);
      struct unixcall_mtldevice_newcomputepso ncp = {.info = {&cpi}};
      CHECK(remote(29, &ncp) == 0, "call 29");
      wmtr_set_low_priority(0);
      CHECK(atomic_load(&qos_call76) == QOS_CLASS_UTILITY,
            "call 76 low-priority QoS %#x != QOS_CLASS_UTILITY (%#x)", atomic_load(&qos_call76), QOS_CLASS_UTILITY);
      CHECK(atomic_load(&qos_call29) == QOS_CLASS_USER_INTERACTIVE,
            "call 29 QoS %#x != QOS_CLASS_USER_INTERACTIVE (%#x)", atomic_load(&qos_call29), QOS_CLASS_USER_INTERACTIVE);

      CHECK(wmtr_vr_is_streaming(NULL) == 0, "wmtr_vr_is_streaming(NULL) != 0");

      wmtr_host_destroy(H);
      printf(failures ? "wmtr_fx_test: %d FAILED\n" : "wmtr_fx_test: all passed\n", failures);
      fflush(stdout);
      _exit(failures != 0);
    });
    [NSApp run];
  }
  return 1;
}
