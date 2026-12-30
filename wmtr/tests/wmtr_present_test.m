/* wmtr_present_test: the overlay presenter (WMTR_PRESENT=overlay) attaches the game's CAMetalLayer as a
 * sublayer of the launcher's VMView layer and detaches it on release; called from a non-main thread like
 * the executor does. Oracle: the AppKit layer tree. */
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <stdlib.h>
#include "wmtr_host.h"

@interface TestVMView : NSView
@property(nonatomic) BOOL gameLayersVisible;
@property int policyApplied; /* the launcher's didSet re-applies visibility and Metal HUD placement */
@end
@implementation TestVMView
- (CALayer *)makeBackingLayer { return [CAMetalLayer layer]; }
- (void)setGameLayersVisible:(BOOL)v { _gameLayersVisible = v; _policyApplied++; }
@end

int wmtr_debug_layer_policy_frames(void *layer, int frames);
double wmtr_debug_present_paced(void *cb, void *drawable, double duration, int vr);
uint64_t wmtr_debug_frame_wait_ns(uint64_t *next, uint64_t now, uint64_t interval);
void wmtr_debug_frame_cap_wait(uint64_t layer, int vr);

/* frames a game that needs `work` ns per frame starts within `total` ns under a cap of `interval` ns */
static int
capped_frames(uint64_t work, uint64_t interval, uint64_t total) {
  uint64_t next = 0, now = 1000000000, end = now + total;
  int n = 0;
  for (; now < end; n++) now += wmtr_debug_frame_wait_ns(&next, now, interval) + work;
  return n;
}

/* the launcher's frame cap, as steamac-vm exports it (FrameCap.swift) */
static double cap_interval;
__attribute__((visibility("default"))) double steamac_game_present_interval(void) { return cap_interval; }

/* records what Metal asks of the drawable when the command buffer is scheduled */
@interface FakeDrawable : NSObject <MTLDrawable>
@property double minimum; /* presentAfterMinimumDuration: argument, -1 = plain present, 0 = none */
@property int presents;
@end
@implementation FakeDrawable
- (void)present { _presents++; _minimum = -1; }
- (void)presentAtTime:(CFTimeInterval)t { (void)t; _presents++; _minimum = -1; }
- (void)presentAfterMinimumDuration:(CFTimeInterval)d { _presents++; _minimum = d; }
- (void)addPresentedHandler:(MTLDrawablePresentedHandler)b { (void)b; }
/* Metal's command buffer registers this (not in the public protocol) and presents from it once scheduled */
- (void)addPresentScheduledHandler:(void (^)(id<MTLDrawable>))b { b(self); }
- (CFTimeInterval)presentedTime { return 0; }
- (NSUInteger)drawableID { return 1; }
@end
static int failures;
#define CHECK(c, m) do { if (!(c)) { failures++; fprintf(stderr, "FAIL: %s\n", m); } } while (0)

int main(void) {
  { /* frame cap: Metal's presentAfterMinimumDuration with the launcher's interval, only when it is longer than
       the game's own, never with a VR link or an out-of-range value */
    id<MTLCommandQueue> q = [MTLCreateSystemDefaultDevice() newCommandQueue];
    struct { double interval, duration; int vr; double want; } cases[] = {
      {0, 0, 0, 0}, {1.0 / 30, 0, 0, 1.0 / 30}, {1.0 / 30, 1.0 / 20, 0, 0}, {1.0 / 30, 1.0 / 60, 0, 1.0 / 30},
      {1.0 / 30, 0, 1, 0}, {2, 0, 0, 0}, {-1, 0, 0, 0},
    };
    for (unsigned i = 0; i < sizeof cases / sizeof cases[0]; i++) {
      cap_interval = cases[i].interval;
      FakeDrawable *d = [FakeDrawable new];
      id<MTLCommandBuffer> cb = [q commandBuffer];
      double got = wmtr_debug_present_paced((__bridge void *)cb, (__bridge void *)d, cases[i].duration, cases[i].vr);
      [cb commit]; [cb waitUntilScheduled]; [cb waitUntilCompleted];
      usleep(20000);
      int ok = got == cases[i].want && (cases[i].want > 0 ? d.presents == 1 && d.minimum == cases[i].want : d.presents == 0);
      if (!ok) { failures++; fprintf(stderr, "FAIL: pacing case %u: returned %g (want %g), drawable presents %d minimum %g\n",
                                      i, got, cases[i].want, d.presents, d.minimum); }
    }
    cap_interval = 0;
    if (wmtr_debug_present_paced((__bridge void *)[q commandBuffer], NULL, 0, 0) != 0) { failures++; fprintf(stderr, "FAIL: nil drawable paced\n"); }
  }
  { /* frame cap of a layer that is not on screen, where Metal does not pace: the wait before nextDrawable */
    int n;
    n = capped_frames(8000000, 33333333, 3000000000ull);
    CHECK(n >= 90 && n <= 91, "a faster game is held to 30 fps");
    n = capped_frames(5000000, 100000000, 3000000000ull);
    CHECK(n >= 30 && n <= 31, "a faster game is held to 10 fps");
    n = capped_frames(50000000, 33333333, 3000000000ull);
    CHECK(n == 60, "a game slower than the cap is not delayed");
    uint64_t next = 0, now = 5000000000ull;
    CHECK(wmtr_debug_frame_wait_ns(&next, now, 100000000) == 0, "the first frame does not wait");
    CHECK(wmtr_debug_frame_wait_ns(&next, now + 1000000, 100000000) == 99000000, "the second waits for its turn");
    CHECK(wmtr_debug_frame_wait_ns(&next, now + 100000000, 16666667) == 0, "a cap raised from 10 to 60 fps applies at once");
    now += 10000000000ull;
    CHECK(wmtr_debug_frame_wait_ns(&next, now, 33333333) == 0 && next == now + 33333333, "no burst after a pause");

    struct { double interval; int vr; double min, max; } waits[] = {{1.0 / 30, 0, 0.29, 0.6}, {0, 0, 0, 0.1}, {1.0 / 30, 1, 0, 0.1}};
    for (unsigned i = 0; i < sizeof waits / sizeof waits[0]; i++) {
      cap_interval = waits[i].interval;
      double t = CACurrentMediaTime();
      for (int k = 0; k < 10; k++) wmtr_debug_frame_cap_wait(0x1000 + i, waits[i].vr);
      t = CACurrentMediaTime() - t;
      if (t < waits[i].min || t > waits[i].max) { failures++; fprintf(stderr, "FAIL: wait case %u: 10 frames in %.3f s\n", i, t); }
    }
    cap_interval = 0;
  }
  { /* the view re-applies its layer policy (Metal HUD) on a game layer's 1st, 10th and 60th frames only */
    CAMetalLayer *l = [CAMetalLayer layer];
    int n = wmtr_debug_layer_policy_frames((__bridge void *)l, 100);
    if (n != 3) { failures++; fprintf(stderr, "FAIL: policy re-applied %d times in 100 frames, want 3\n", n); }
  }
  @autoreleasepool {
    setenv("WMTR_PRESENT", "overlay", 1);
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 320, 200) styleMask:NSWindowStyleMaskBorderless
                                                backing:NSBackingStoreBuffered defer:NO];
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 320, 200)];
    TestVMView *vm = [[TestVMView alloc] initWithFrame:NSMakeRect(0, 0, 320, 200)];
    vm.wantsLayer = YES;
    [root addSubview:vm];
    [w setContentView:root];
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      uint64_t layer = 0;
      uint64_t view = wmtr_present_create_view(NULL, 0x1234, (void *)dev, &layer);
      dispatch_sync(dispatch_get_main_queue(), ^{
        CHECK(view != 0, "returned view handle is zero");
        CHECK(layer && [vm.layer.sublayers containsObject:(CALayer *)layer], "game layer not attached to the VMView layer");
        CHECK(layer && ((CALayer *)layer).backgroundColor && CGColorGetAlpha(((CALayer *)layer).backgroundColor) >= 1.0, "game layer lacks opaque backgroundColor");
        CHECK(layer && ((CAMetalLayer *)layer).device == dev, "layer device");
        CHECK(layer && NSEqualRects(NSRectFromCGRect(((CALayer *)layer).frame), NSRectFromCGRect(vm.layer.bounds)), "layer frame");
        CHECK(layer && ((CALayer *)layer).hidden, "game layer shown although no game has the guest's focus");
        CHECK(layer && ((CAMetalLayer *)layer).maximumDrawableCount == 2, "game layer does not default to 2 drawables");
        CHECK(((TestVMView *)vm).policyApplied >= 1, "view's layer policy not re-applied after adding the game layer");
      });
      wmtr_present_release_view(NULL, view);
      dispatch_async(dispatch_get_main_queue(), ^{
        dispatch_async(dispatch_get_main_queue(), ^{
          CHECK(![vm.layer.sublayers count], "game layer not detached");
          printf(failures ? "wmtr_present_test: %d FAILED\n" : "wmtr_present_test: all passed\n", failures);
          exit(failures != 0);
        });
      });
    });
    [NSApp run];
  }
  return 1;
}
