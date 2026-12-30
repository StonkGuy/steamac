/* Real-object regression for cross-context pools and pre-dispatch handle validation.
 * Unlike the marshalling loopback's fake integer handles, provenance checks are enabled here. */
#define WMTR_TESTING 1
#include "../src/wmtr_host.m"
static _Atomic int alive, dispatched;
static int failures;
#define CHECK(c) do { if (!(c)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #c); failures++; } } while (0)
@interface LifetimeProbe : NSObject
@end
@implementation LifetimeProbe
- (instancetype)init { if ((self = [super init])) atomic_fetch_add_explicit(&alive, 1, memory_order_relaxed); return self; }
- (void)dealloc { atomic_fetch_sub_explicit(&alive, 1, memory_order_relaxed); [super dealloc]; }
@end
/* Use observable lifetimes for ownership checks, not Metal's private queue retains. */
static id throwing_queue;
@interface QueueProbe : LifetimeProbe
@end
@implementation QueueProbe
- (id)device { return self; }
- (id)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)count { return [[QueueProbe alloc] init]; }
- (id)commandBuffer {
  if (self == throwing_queue) [NSException raise:@"QueueProbeFailure" format:@"commandBuffer failed"];
  return nil;
}
@end
static NTSTATUS make_probe(void *p) { ((struct unixcall_generic_obj_ret *)p)->ret = (uint64_t)[[[LifetimeProbe alloc] init] autorelease]; return 0; }
static NTSTATUS make_owned(void *p) { ((struct unixcall_generic_obj_ret *)p)->ret = (uint64_t)[[LifetimeProbe alloc] init]; return 0; }
static NTSTATUS query(void *p) { atomic_fetch_add_explicit(&dispatched, 1, memory_order_relaxed); ((struct unixcall_generic_obj_uint64_ret *)p)->ret = 42; return 0; }
static NTSTATUS retain_object(void *p) { [(id)*(uint64_t *)p retain]; return 0; }
static NTSTATUS release_object(void *p) { [(id)*(uint64_t *)p release]; return 0; }
static NTSTATUS noop(void *p) { atomic_fetch_add_explicit(&dispatched, 1, memory_order_relaxed); return 0; }
static NTSTATUS command_buffer(void *p) {
  ((struct unixcall_generic_obj_obj_ret *)p)->ret = (uint64_t)[(id<MTLCommandQueue>)((struct unixcall_generic_obj_obj_ret *)p)->handle commandBuffer]; return 0;
}
static id next_queue; /* the next call 9 returns this queue (+1), as if a new queue reused its address */
static NTSTATUS new_queue(void *p) {
  struct unixcall_generic_obj_uint64_obj_ret *a = p;
  a->ret = next_queue ? (uint64_t)next_queue : (uint64_t)[MTLCreateSystemDefaultDevice() newCommandQueueWithMaxCommandBufferCount:a->arg];
  next_queue = nil; return 0;
}
static _Atomic uint64_t last_set_queue, last_set;
static NTSTATUS add_residency_set(void *p) {
  atomic_store_explicit(&last_set_queue, ((struct unixcall_generic_obj_obj_noret *)p)->handle, memory_order_relaxed);
  atomic_store_explicit(&last_set, ((struct unixcall_generic_obj_obj_noret *)p)->arg, memory_order_relaxed);
  return 0;
}
static NTSTATUS queue(void *p) { ((struct unixcall_generic_obj_ret *)p)->ret = (uint64_t)[[MTLCreateSystemDefaultDevice() newCommandQueue] autorelease]; return 0; }
@interface EncoderProbe : LifetimeProbe { @public int ended; }
- (void)endEncoding;
@end
@implementation EncoderProbe
- (void)endEncoding { ended++; }
@end
static id next_encoder_probe;
static NTSTATUS blit_encoder(void *p) {
  atomic_fetch_add_explicit(&dispatched, 1, memory_order_relaxed);
  struct unixcall_generic_obj_obj_ret *args = p;
  if (next_encoder_probe) { args->ret = (uint64_t)next_encoder_probe; next_encoder_probe = nil; return 0; }
  args->ret = (uint64_t)[(id<MTLCommandBuffer>)args->handle blitCommandEncoder];
  return 0;
}
static NTSTATUS compute_encoder(void *p) {
  atomic_fetch_add_explicit(&dispatched, 1, memory_order_relaxed);
  struct unixcall_generic_obj_uint64_obj_ret *args = p;
  if (next_encoder_probe) { args->ret = (uint64_t)next_encoder_probe; next_encoder_probe = nil; return 0; }
  args->ret = (uint64_t)[(id<MTLCommandBuffer>)args->handle computeCommandEncoder];
  return 0;
}
static NTSTATUS render_encoder(void *p) {
  atomic_fetch_add_explicit(&dispatched, 1, memory_order_relaxed);
  struct unixcall_generic_obj_uint64_obj_ret *args = p;
  if (next_encoder_probe) { args->ret = (uint64_t)next_encoder_probe; next_encoder_probe = nil; return 0; }
  struct WMTRenderPassInfo *ri = (void *)(uintptr_t)args->arg;
  MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
  rpd.colorAttachments[0].texture = (id<MTLTexture>)(uintptr_t)ri->colors[0].texture;
  rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
  rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
  args->ret = (uint64_t)[(id<MTLCommandBuffer>)args->handle renderCommandEncoderWithDescriptor:rpd];
  return 0;
}
static NTSTATUS blit_encoder_sb(void *p) {
  atomic_fetch_add_explicit(&dispatched, 1, memory_order_relaxed);
  struct unixcall_mtlcommandbuffer_blitcommandencoderwithsamplebuffers *args = p;
  if (next_encoder_probe) { args->ret = (uint64_t)next_encoder_probe; next_encoder_probe = nil; return 0; }
  args->ret = (uint64_t)[(id<MTLCommandBuffer>)args->cmdbuf blitCommandEncoder];
  return 0;
}
static NTSTATUS encode_cmds(void *p) {
  struct unixcall_generic_obj_cmd_noret *args = p;
  for (const struct wmtcmd_base *c = args->cmd_head.ptr; c; c = c->next.ptr) {
    if (c->type == WMTBlitCommandEndEncoding || c->type == WMTComputeCommandEndEncoding ||
        c->type == WMTRenderCommandEndEncoding)
      [(id<MTLCommandEncoder>)(uintptr_t)args->encoder endEncoding];
  }
  return 0;
}
static NTSTATUS new_shared_event(void *p) {
  struct unixcall_generic_obj_obj_ret *args = p;
  args->ret = (uint64_t)[(id<MTLDevice>)args->handle newSharedEvent];
  return 0;
}
static NTSTATUS signal_event(void *p) {
  atomic_fetch_add_explicit(&dispatched, 1, memory_order_relaxed);
  struct unixcall_generic_obj_obj_uint64_noret *args = p;
  [(id<MTLCommandBuffer>)args->handle encodeSignalEvent:(id<MTLSharedEvent>)args->arg0 value:args->arg1];
  return 0;
}
static NTSTATUS bad_string(void *p) { char buffer[8]; [(id)((struct unixcall_nsstring_getcstring *)p)->str getCString:buffer maxLength:sizeof buffer encoding:NSUTF8StringEncoding]; return 0; }
static NTSTATUS fault_call(void *p) { (void)p; return *(volatile int *)(uintptr_t)0x10; }
static uintptr_t sm50_next; static int sm50_destroyed[4];
static NTSTATUS sm50_init(void *p) { *((struct sm50_initialize_params *)p)->shader = (sm50_shader_t)++sm50_next; return 0; }
static NTSTATUS sm50_destroy(void *p) { sm50_destroyed[(uintptr_t)((struct sm50_destroy_params *)p)->shader]++; return 0; }
static NTSTATUS commit_buffer(void *p) { [(id<MTLCommandBuffer>)((struct unixcall_generic_obj_noret *)p)->handle commit]; return 0; }
static NTSTATUS wait_buffer(void *p) { [(id<MTLCommandBuffer>)((struct unixcall_generic_obj_noret *)p)->handle waitUntilCompleted]; return 0; }
@interface DrawableProbe : LifetimeProbe { @public id fakeTexture; } @end
@implementation DrawableProbe
- (id)texture { return fakeTexture; }
@end
static id next_drawable_probe;
static dispatch_semaphore_t drawable_hold_enter, drawable_hold_release;
static _Atomic int drawable_hold_armed, drawable_force_nil;
static NTSTATUS next_drawable(void *p) {
  if (atomic_exchange_explicit(&drawable_hold_armed, 0, memory_order_acq_rel)) {
    dispatch_semaphore_signal(drawable_hold_enter);
    dispatch_semaphore_wait(drawable_hold_release, DISPATCH_TIME_FOREVER);
  }
  if (atomic_load_explicit(&drawable_force_nil, memory_order_acquire)) {
    ((struct unixcall_generic_obj_obj_ret *)p)->ret = 0;
    return 0;
  }
  id d = next_drawable_probe ? next_drawable_probe : [[[DrawableProbe alloc] init] autorelease];
  ((struct unixcall_generic_obj_obj_ret *)p)->ret = (obj_handle_t)d;
  return 0;
}
static NTSTATUS drawable_texture(void *p) {
  struct unixcall_generic_obj_obj_ret *a = p;
  a->ret = (obj_handle_t)[(id)a->handle texture];
  return 0;
}
static NTSTATUS end_encoder(void *p) { [(id<MTLCommandEncoder>)((struct unixcall_generic_obj_noret *)p)->handle endEncoding]; return 0; }
const void *wmtr_impl_funcs[WMTR_NCALLS] = {[12]=commit_buffer, [13]=wait_buffer, [15]=new_shared_event, [17]=signal_event, [58]=noop, [59]=noop, [74]=sm50_init, [75]=sm50_destroy, [0]=retain_object, [1]=release_object, [4]=make_owned, [5]=query, [6]=fault_call, [47]=noop, [53]=make_probe, [62]=queue, [66]=drawable_texture, [67]=next_drawable, [70]=noop, [73]=noop, [11]=command_buffer, [9]=new_queue, [102]=noop, [137]=add_residency_set, [30]=blit_encoder, [31]=compute_encoder, [32]=render_encoder, [129]=blit_encoder_sb, [33]=end_encoder, [36]=encode_cmds, [37]=encode_cmds, [38]=encode_cmds, [8]=bad_string, [92]=query};
uint64_t wmtr_test_present_create_view(void *c, uint64_t hwnd, void *dev, uint64_t *layer) { return 0; }
void wmtr_test_present_release_view(void *c, uint64_t v) {}
static void *blob(void *ctx, uint32_t n, uint64_t *size) { *size = WMTR_RING_BLOB_BYTES; return n ? NULL : ctx; }
static void wake(void *ctx, uint32_t n) {}
static const struct wmtr_host_ops ops = {blob, wake};
static struct wmtr_host *new_host(void) {
  struct wmtr_ring *ring = calloc(1, WMTR_RING_BLOB_BYTES);
  ring->magic = WMTR_RING_MAGIC; ring->version = WMTR_VERSION;
  return wmtr_host_create(ring, &ops, ring);
}
static void destroy_host(struct wmtr_host *h) { void *ring = h->ring; wmtr_host_destroy(h); free(ring); }
static NTSTATUS call_flags(struct wmtr_host *h, uint16_t n, uint16_t flags, void *params, uint32_t size) {
  uint8_t record[8192] = {0};
  struct wmtr_req_ext *r = (void *)record;
  r->h.call=n; r->h.flags=WMTR_F_SYNC|flags; r->h.slot=0; r->h.params_size=size;
  r->payload_size=size; uint32_t off=wmtr_req_payload_offset(r); r->h.size=off+size;
  memcpy(record+off, params, size); execute(h, record, off+size);
  memcpy(params, h->slots[0].data, size); return h->slots[0].status;
}
static NTSTATUS call_cmd_end(struct wmtr_host *h, uint16_t call_id, uint64_t encoder, uint16_t end_type) {
  struct { struct unixcall_generic_obj_cmd_noret p; struct wmtcmd_base end; } l = {0};
  l.p.encoder = encoder; l.end.type = end_type;
  uint8_t rec[8192] = {0};
  struct wmtr_req_ext *r = (void *)rec;
  r->h.call = call_id; r->h.flags = WMTR_F_SYNC; r->h.slot = 0; r->h.params_size = sizeof l.p;
  r->payload_size = sizeof l; uint32_t off = wmtr_req_payload_offset(r); r->h.size = off + sizeof l;
  l.p.cmd_head.ptr = (struct wmtcmd_base *)(rec + off + sizeof l.p);
  memcpy(rec + off, &l, sizeof l); execute(h, rec, off + sizeof l);
  return h->slots[0].status;
}
static NTSTATUS call_render_enc(struct wmtr_host *h, uint16_t flags, uint64_t cb_val, id<MTLTexture> tex, uint64_t cid) {
  struct { struct unixcall_generic_obj_uint64_obj_ret p; struct WMTRenderPassInfo info; } l = {0};
  l.p.handle = cb_val; l.p.ret = cid;
  l.info.render_target_width = 4; l.info.render_target_height = 4; l.info.default_raster_sample_count = 1;
  l.info.colors[0].texture = (obj_handle_t)(uintptr_t)tex;
  l.info.colors[0].load_action = WMTLoadActionClear; l.info.colors[0].store_action = WMTStoreActionStore;
  uint8_t rec[8192] = {0};
  struct wmtr_req_ext *r = (void *)rec;
  r->h.call = 32; r->h.flags = WMTR_F_SYNC | flags; r->h.slot = 0; r->h.params_size = sizeof l.p;
  r->payload_size = sizeof l; uint32_t off = wmtr_req_payload_offset(r); r->h.size = off + sizeof l;
  l.p.arg = (uint64_t)(rec + off + sizeof l.p);
  memcpy(rec + off, &l, sizeof l); execute(h, rec, off + sizeof l);
  return h->slots[0].status;
}
static NTSTATUS call(struct wmtr_host *h, uint16_t n, void *params, uint32_t size) { return call_flags(h, n, 0, params, size); }
static uint64_t ring_push(struct wmtr_host *h, uint32_t slot, uint16_t n, uint16_t flags, const void *params, uint32_t size) {
  static uint64_t seq = 0;
  uint64_t s = ++seq;
  struct wmtr_ring *R = h->ring;
  uint64_t head = __atomic_load_n(&R->head, __ATOMIC_RELAXED);
  uint32_t pos = (uint32_t)(head % WMTR_RING_BYTES);
  struct wmtr_req_ext *r = (void *)(h->data + pos);
  memset(r, 0, sizeof *r);
  r->h.call = n; r->h.flags = flags; r->h.slot = (uint16_t)slot;
  r->h.params_size = size; r->h.seq = s; r->payload_size = size;
  uint32_t off = wmtr_req_payload_offset(r);
  r->h.size = off + size;
  memcpy(h->data + pos + off, params, size);
  __atomic_store_n(&R->head, head + r->h.size, __ATOMIC_RELEASE);
  wmtr_host_kick(h);
  return s;
}
static NTSTATUS ring_wait(struct wmtr_host *h, uint32_t slot, uint64_t seq, void *params, uint32_t size) {
  struct wmtr_slot *sl = &h->slots[slot];
  while (__atomic_load_n(&sl->done_seq, __ATOMIC_ACQUIRE) < seq) usleep(100);
  if (params && size) memcpy(params, sl->data, size);
  return (NTSTATUS)sl->status;
}
int main(void) { @autoreleasepool {
  setenv("WMTR_TEST_STRICT_OBJECTS", "1", 1);
  setenv("WMTR_QUEUE_RECOVERY", "1", 1);
  struct wmtr_host *a=new_host(), *b=new_host(); CHECK(a && b);
  struct unixcall_generic_obj_uint64_ret color={WMTColorSpaceHDR10,0};
  CHECK(call(a,92,&color,sizeof color)==0 && color.ret==42); /* enum, not an object handle */
  struct unixcall_generic_obj_ret pa={0}, pb={0}, oa={0}, ob={0};
  CHECK(call(a,10,&pa,sizeof pa)==0); CHECK(call(a,53,&oa,sizeof oa)==0);
  CHECK(call(b,10,&pb,sizeof pb)==0); CHECK(call(b,53,&ob,sizeof ob)==0); CHECK(alive==2);
  uint64_t pool=pa.ret; CHECK(call(a,1,&pool,8)==0);
  CHECK(alive==1); /* old globals drain b's slot-0 pool as well */
  struct unixcall_generic_obj_uint64_ret q={ob.ret,0}; CHECK(call(b,5,&q,sizeof q)==0 && q.ret==42);
  q.handle=oa.ret; CHECK(call(a,5,&q,sizeof q)==STATUS_INVALID_HANDLE); /* freed with a's pool */
  q.handle=0x365a41f3321aa8ull; int before=dispatched;
  CHECK(call(a,5,&q,sizeof q)==STATUS_INVALID_HANDLE && dispatched==before); /* garbage (STEAMAC-5W) */
  /* A live object the registry does not know (another context's, or made by a call the metadata does
   * not cover, like DispatchData_alloc_init) goes through: refusing it gave DXMT nil libraries. */
  q.handle=ob.ret; before=dispatched; CHECK(call(a,5,&q,sizeof q)==0 && q.ret==42 && dispatched==before+1);
  LifetimeProbe *uncovered=[[LifetimeProbe alloc] init];
  q.handle=(uint64_t)uncovered; CHECK(call(a,5,&q,sizeof q)==0 && q.ret==42);
  [uncovered release];
  pool=pb.ret; CHECK(call(b,1,&pool,8)==0); CHECK(alive==0);
  /* Deterministic worker-versus-pool-drain interleaving: the call's lease survives its owner. */
  CHECK(call(b,10,&pb,sizeof pb)==0); CHECK(call(b,53,&ob,sizeof ob)==0);
  uint64_t borrowed=ob.ret; CHECK(call(b,1,&borrowed,8)==STATUS_INVALID_HANDLE && alive==1);
  struct unixcall_generic_obj_uint64_ret leased_query={ob.ret,0};
  struct object_walk lease={b,(uint8_t *)&leased_query,sizeof leased_query,OBJECT_LEASE,5};
  os_unfair_lock_lock(&b->object_lock);
  CHECK(objects_walk(&lease,(void *)&leased_query,0));
  os_unfair_lock_unlock(&b->object_lock);
  pool=pb.ret; CHECK(call(b,1,&pool,8)==0); CHECK(alive==1);
  lease.mode=OBJECT_UNLEASE; CHECK(objects_walk(&lease,(void *)&leased_query,0)); CHECK(alive==0);
  struct unixcall_generic_obj_ret owned={0}; CHECK(call(a,4,&owned,sizeof owned)==0);
  uint64_t handle=owned.ret; CHECK(call(a,0,&handle,8)==0); CHECK(call(a,1,&handle,8)==0); CHECK(alive==1);
  CHECK(call(a,1,&handle,8)==0); CHECK(alive==0); before=dispatched;
  CHECK(call(a,1,&handle,8)==STATUS_INVALID_HANDLE && dispatched==before);
  /* Embedded command resources are validated, not merely the receiver. */
  CHECK(call(a,4,&owned,sizeof owned)==0);
  struct { struct unixcall_generic_obj_cmd_noret p; struct wmtcmd_render_settexture c; } cmd={0};
  cmd.p.encoder=owned.ret; cmd.p.cmd_head.ptr=&cmd.c; cmd.c.type=WMTRenderCommandSetFragmentTexture; cmd.c.texture=0xdeadbeef;
  struct object_walk walk={a,(uint8_t *)&cmd,sizeof cmd,OBJECT_VALIDATE,38};
  CHECK(!objects_walk(&walk,(void *)&cmd,0));
  /* DXMT heads every blit, compute and render list with a Nop (dxmt_context.cpp). 1.9.5 refused
   * every blit and compute list: Death's Door drew a black frame with magenta menu arrows. */
  for (uint16_t kind = 36; kind <= 38; kind++) {
    struct { struct unixcall_generic_obj_cmd_noret p; struct wmtcmd_base head; } list={0};
    list.p.encoder=owned.ret; list.p.cmd_head.ptr=&list.head;
    struct object_walk nop={a,(uint8_t *)&list,sizeof list,OBJECT_VALIDATE,kind};
    CHECK(objects_walk(&nop,(void *)&list,0));
  }
  handle=owned.ret; CHECK(call(a,1,&handle,8)==0);
  /* A known but wrong object type is caught at the Objective-C boundary, not a VM abort. */
  CHECK(call(a,4,&owned,sizeof owned)==0);
  struct unixcall_nsstring_getcstring s={.str=owned.ret};
  CHECK(call(a,8,&s,sizeof s)==STATUS_INVALID_PARAMETER && a->faulted);
  destroy_host(a); destroy_host(b);
  CHECK(alive==0); /* context loss also releases caller-owned objects */
  /* A committed real Metal buffer must not reach encoder creation (Metal would abort). */
  a=new_host(); struct unixcall_generic_obj_ret qr={0}; CHECK(call(a,62,&qr,sizeof qr)==0);
  struct unixcall_generic_obj_obj_ret cb={qr.ret,0}; CHECK(call(a,11,&cb,sizeof cb)==0);
  struct unixcall_generic_obj_noret cb_cm={cb.ret};
  CHECK(call(a,12,&cb_cm,sizeof cb_cm)==0 && call(a,13,&cb_cm,sizeof cb_cm)==0);
  struct unixcall_generic_obj_obj_ret enc={cb.ret,0}; before=dispatched;
  CHECK(call(a,30,&enc,sizeof enc)==STATUS_INVALID_PARAMETER && enc.ret==0 && dispatched==before && a->faulted);
  destroy_host(a);
  /* STEAMAC-ZB: encoders one after another on a buffer, also with another buffer's open in between; one
   * more while the first is open must not reach Metal ("already encoding to this command buffer"). */
  a=new_host(); CHECK(call(a,10,&pa,sizeof pa)==0);
  qr=(struct unixcall_generic_obj_ret){0}; CHECK(call(a,62,&qr,sizeof qr)==0);
  struct unixcall_generic_obj_obj_ret cb2={qr.ret,0};
  cb=(struct unixcall_generic_obj_obj_ret){qr.ret,0};
  CHECK(call(a,11,&cb,sizeof cb)==0 && call(a,11,&cb2,sizeof cb2)==0);
  struct unixcall_generic_obj_obj_ret other={cb2.ret,0}; CHECK(call(a,30,&other,sizeof other)==0 && other.ret);
  for (int i=0; i<3; i++) {
    enc=(struct unixcall_generic_obj_obj_ret){cb.ret,0}; CHECK(call(a,30,&enc,sizeof enc)==0 && enc.ret);
    uint64_t ended=enc.ret; CHECK(call(a,33,&ended,8)==0);
  }
  enc=(struct unixcall_generic_obj_obj_ret){cb.ret,0}; CHECK(call(a,30,&enc,sizeof enc)==0 && enc.ret && !a->faulted);
  enc=(struct unixcall_generic_obj_obj_ret){cb.ret,0}; before=dispatched;
  CHECK(call(a,30,&enc,sizeof enc)==STATUS_INVALID_PARAMETER && enc.ret==0 && dispatched==before && a->faulted);
  destroy_host(a);
  /* STEAMAC-Z9/ZA: an archive serialized without a path is refused; the client goes on. */
  a=new_host(); CHECK(call(a,4,&owned,sizeof owned)==0);
  struct unixcall_mtlbinaryarchive_serialize ser={.archive=owned.ret}; before=dispatched;
  CHECK(call(a,113,&ser,sizeof ser)==STATUS_INVALID_PARAMETER && dispatched==before && !a->faulted);
  destroy_host(a); CHECK(alive==0);
  /* 1.9.8 silently stopped registering objects at 65536 live handles. An encoder created after
   * that limit still entered the virtual pool, but teardown could not find and end it. Use real
   * objects and a real Metal encoder: before the fix destroy aborts in vpool_pop with
   * "Command encoder released without endEncoding", exactly STEAMAC-6Z/70. */
  a=new_host();
  CHECK(call(a,10,&pa,sizeof pa)==0);
  for (uint32_t i=0; i<WMTR_HANDLE_SLOTS; i++) CHECK(call(a,4,&owned,sizeof owned)==0);
  CHECK(alive==WMTR_HANDLE_SLOTS);
  qr=(struct unixcall_generic_obj_ret){0}; CHECK(call(a,62,&qr,sizeof qr)==0);
  cb=(struct unixcall_generic_obj_obj_ret){qr.ret,0}; CHECK(call(a,11,&cb,sizeof cb)==0);
  enc=(struct unixcall_generic_obj_obj_ret){cb.ret,0}; CHECK(call(a,30,&enc,sizeof enc)==0 && enc.ret);
  destroy_host(a);
  CHECK(alive==0);
  /* parsed shaders the client never destroyed are destroyed with it, once; those it destroyed are not */
  a=new_host(); sm50_shader_t shaders[3];
  for (int i=0; i<3; i++) { struct sm50_initialize_params ip={.shader=&shaders[i]}; CHECK(call(a,74,&ip,sizeof ip)==0); }
  struct sm50_destroy_params dp={shaders[1]}; CHECK(call(a,75,&dp,sizeof dp)==0);
  destroy_host(a);
  CHECK(sm50_destroyed[1]==1 && sm50_destroyed[2]==1 && sm50_destroyed[3]==1);
  /* Queue recovery: its state lives exactly as long as the client's queue (a queue at a reused address
   * must not inherit a replacement or sets), holds the sets it re-adds, and has no queue limit.
   * The residency sets are probes: the fake call 137 only records which queue got which set. */
  a = new_host(); CHECK(call(a,10,&pa,sizeof pa)==0);
  struct unixcall_generic_obj_uint64_obj_ret nq = {0, 8, 0}; CHECK(call(a,9,&nq,sizeof nq)==0 && nq.ret);
  id set = [[LifetimeProbe alloc] init];
  struct unixcall_generic_obj_obj_noret add = {nq.ret, (uint64_t)set}; CHECK(call(a,137,&add,sizeof add)==0);
  [set release]; CHECK(alive==1); /* the recovery state holds its own reference */
  cb = (struct unixcall_generic_obj_obj_ret){nq.ret,0}; CHECK(call(a,11,&cb,sizeof cb)==0);
  CHECK([(id<MTLCommandBuffer>)cb.ret commandQueue] == (id)nq.ret); /* no failure: the client's queue */
  qr_failed(a->callbacks, (id)nq.ret, (id)nq.ret, MTLCommandBufferErrorPageFault); /* its completion handler */
  cb = (struct unixcall_generic_obj_obj_ret){nq.ret,0}; CHECK(call(a,11,&cb,sizeof cb)==0 && cb.ret && cb.handle==nq.ret);
  id<MTLCommandQueue> repl = [(id<MTLCommandBuffer>)cb.ret commandQueue];
  CHECK(repl && repl != (id)nq.ret && last_set_queue == (uint64_t)repl && last_set == (uint64_t)set);
  /* a late failure of a buffer from the replaced queue does not replace again */
  qr_failed(a->callbacks, (id)nq.ret, (id)nq.ret, MTLCommandBufferErrorAccessRevoked);
  cb = (struct unixcall_generic_obj_obj_ret){nq.ret,0}; CHECK(call(a,11,&cb,sizeof cb)==0);
  CHECK([(id<MTLCommandBuffer>)cb.ret commandQueue] == repl);
  /* a command buffer with a client-assigned handle (WMTR_F_CLIENT_HANDLE) is served by the replacement queue too,
   * and the handle is the receiver of later calls, with object validation on */
  uint64_t cbh = WMTR_HANDLE_TAG | 0x1234;
  cb = (struct unixcall_generic_obj_obj_ret){nq.ret,cbh};
  CHECK(call_flags(a,11,WMTR_F_CLIENT_HANDLE,&cb,sizeof cb)==0 && cb.ret && cb.ret != cbh);
  CHECK([(id<MTLCommandBuffer>)cb.ret commandQueue] == repl);
  enc = (struct unixcall_generic_obj_obj_ret){cbh,0};
  CHECK(call(a,30,&enc,sizeof enc)==0 && enc.ret && enc.handle==cbh);
  struct unixcall_generic_obj_noret end_r = {enc.ret};
  CHECK(enc.ret && call(a, 33, &end_r, sizeof end_r) == 0);
  enc = (struct unixcall_generic_obj_obj_ret){WMTR_HANDLE_TAG | 0x4321,0};
  CHECK(call(a,30,&enc,sizeof enc)==STATUS_INVALID_HANDLE); /* a handle no creation made */
  /* The client's last release removes the recovery state and drops its residency sets. */
  pool = pa.ret; CHECK(call(a,1,&pool,8)==0);
  id<MTLCommandQueue> old_queue = [(id)nq.ret retain]; /* kept, so that call 9 can return its address again */
  handle = nq.ret; CHECK(call(a,1,&handle,8)==0);
  CHECK(CFDictionaryGetCount(a->queues) == 0 && alive == 0);
  /* a new queue at that address starts clean */
  next_queue = old_queue;
  nq = (struct unixcall_generic_obj_uint64_obj_ret){0, 8, 0}; CHECK(call(a,9,&nq,sizeof nq)==0 && nq.ret == (uint64_t)old_queue);
  cb = (struct unixcall_generic_obj_obj_ret){nq.ret,0}; CHECK(call(a,11,&cb,sizeof cb)==0);
  CHECK([(id<MTLCommandBuffer>)cb.ret commandQueue] == old_queue);
  struct queue_recovery *qs = (void *)CFDictionaryGetValue(a->queues, old_queue);
  CHECK(qs && qs->current == old_queue && CFArrayGetCount(qs->sets) == 0 && !qs->failed);
  destroy_host(a); /* frees the state of a queue the client never released */
  /* With no Metal-owned references, both queues must die on the last guest release, or at
   * teardown after an exception on the replacement. Unleasing the replacement frees it early. */
  for (int throws = 0; throws <= 1; throws++) {
    a = new_host();
    next_queue = [[QueueProbe alloc] init];
    nq = (struct unixcall_generic_obj_uint64_obj_ret){0, 8, 0}; CHECK(call(a,9,&nq,sizeof nq)==0 && nq.ret);
    qr_failed(a->callbacks, (id)nq.ret, (id)nq.ret, MTLCommandBufferErrorPageFault);
    id replacement = qr_serving(a, (id)nq.ret);
    CHECK(replacement && replacement != (id)nq.ret && alive == 2);
    throwing_queue = throws ? replacement : nil;
    cb = (struct unixcall_generic_obj_obj_ret){nq.ret,0};
    CHECK(call(a,11,&cb,sizeof cb) == (throws ? STATUS_INVALID_PARAMETER : STATUS_SUCCESS) && cb.handle == nq.ret);
    throwing_queue = nil;
    CHECK(alive == 2);
    if (!throws) {
      handle = nq.ret; CHECK(call(a,1,&handle,8)==0);
      CHECK(alive == 0);
    }
    destroy_host(a);
    CHECK(alive == 0);
  }
  /* more than 16 queues recover; at most 3 recoveries per 30 s per client */
  a = new_host(); CHECK(call(a,10,&pa,sizeof pa)==0);
  uint64_t made[20];
  for (int i = 0; i < 20; i++) {
    nq = (struct unixcall_generic_obj_uint64_obj_ret){0, 8, 0}; CHECK(call(a,9,&nq,sizeof nq)==0); made[i] = nq.ret;
  }
  for (int i = 16; i < 20; i++) {
    qr_failed(a->callbacks, (id)made[i], (id)made[i], MTLCommandBufferErrorTimeout);
    cb = (struct unixcall_generic_obj_obj_ret){made[i],0}; CHECK(call(a,11,&cb,sizeof cb)==0);
    id served = [(id<MTLCommandBuffer>)cb.ret commandQueue];
    CHECK(i < 19 ? served != (id)made[i] : served == (id)made[i]);
  }
  a->recoveries[0] = 0; /* make room in the rate window without waiting */
  cb = (struct unixcall_generic_obj_obj_ret){made[19],0};
  CHECK(call(a,11,&cb,sizeof cb)==0 && cb.ret && [(id<MTLCommandBuffer>)cb.ret commandQueue] != (id)made[19]);
  qr_failed(a->callbacks, (id)made[0], (id)made[0], MTLCommandBufferErrorTimeout);
  cb = (struct unixcall_generic_obj_obj_ret){made[0],0};
  CHECK(call(a,11,&cb,sizeof cb)==0 && [(id<MTLCommandBuffer>)cb.ret commandQueue] == (id)made[0]);
  destroy_host(a);
  CHECK(alive==0);
  { /* published command buffer state (wmtr_proto.h): the host reports a client-handle buffer's final status in the
       ring from Metal's completed handler; a handler that runs after the host is gone writes nothing */
    struct wmtr_host *b = new_host();
    struct wmtr_ring *ring = b->ring;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLSharedEvent> ev = [dev newSharedEvent];
    uint64_t h1 = WMTR_HANDLE_TAG | 0x2001, h2 = WMTR_HANDLE_TAG | 0x2002, h3 = WMTR_HANDLE_TAG | (0x2001 + WMTR_CB_STATES);
    id<MTLCommandQueue> q2 = [dev newCommandQueue]; /* its own queue: the buffer that waits for the event holds it up */
    struct unixcall_generic_obj_obj_ret c1 = {(uint64_t)q, h1}, c2 = {(uint64_t)q2, h2}, c3 = {(uint64_t)q, h3};
    CHECK(call_flags(b,11,WMTR_F_CLIENT_HANDLE,&c1,sizeof c1)==0 && c1.ret);
    CHECK(call_flags(b,11,WMTR_F_CLIENT_HANDLE,&c2,sizeof c2)==0 && c2.ret);
    id<MTLCommandBuffer> b1 = [(id)c1.ret retain], b2 = [(id)c2.ret retain];
    [b2 encodeWaitForEvent:ev value:1];
    struct unixcall_generic_obj_noret r1 = {h1}, r2 = {h2}, r3 = {h3};
    CHECK(__atomic_load_n(&ring->cb_state[WMTR_CB_INDEX(h1)], __ATOMIC_ACQUIRE) == 0);
    CHECK(call(b,12,&r1,sizeof r1)==0 && r1.handle == h1);
    for (int i = 0; i < 5000 && !__atomic_load_n(&ring->cb_state[WMTR_CB_INDEX(h1)], __ATOMIC_ACQUIRE); i++) usleep(1000);
    CHECK(__atomic_load_n(&ring->cb_state[WMTR_CB_INDEX(h1)], __ATOMIC_ACQUIRE) == WMTR_CB_WORD(h1, MTLCommandBufferStatusCompleted));
    /* a buffer that is still running is not reported; waiting for one reports it before the reply */
    CHECK(call(b,12,&r2,sizeof r2)==0);
    usleep(20000);
    CHECK(__atomic_load_n(&ring->cb_state[WMTR_CB_INDEX(h2)], __ATOMIC_ACQUIRE) == 0);
    /* another buffer takes the first one's entry: the entry names its handle, the first is no longer told */
    CHECK(call_flags(b,11,WMTR_F_CLIENT_HANDLE,&c3,sizeof c3)==0 && c3.ret);
    CHECK(call(b,12,&r3,sizeof r3)==0 && call(b,13,&r3,sizeof r3)==0);
    CHECK(__atomic_load_n(&ring->cb_state[WMTR_CB_INDEX(h1)], __ATOMIC_ACQUIRE) == WMTR_CB_WORD(h3, MTLCommandBufferStatusCompleted));
    CHECK(WMTR_CB_WORD(h3, 4) != WMTR_CB_WORD(h1, 4) && WMTR_CB_INDEX(h3) == WMTR_CB_INDEX(h1));
    /* out-of-order collision: an older CB completing after a newer colliding CB must not overwrite cb_state */
    id<MTLCommandQueue> q3 = [dev newCommandQueue];
    id<MTLSharedEvent> ev_ooo = [dev newSharedEvent];
    uint64_t h_old = WMTR_HANDLE_TAG | 0x2010, h_new = WMTR_HANDLE_TAG | (0x2010 + WMTR_CB_STATES);
    struct unixcall_generic_obj_obj_ret co = {(uint64_t)q3, h_old}, cn = {(uint64_t)q, h_new};
    CHECK(call_flags(b,11,WMTR_F_CLIENT_HANDLE,&co,sizeof co)==0 && co.ret);
    CHECK(call_flags(b,11,WMTR_F_CLIENT_HANDLE,&cn,sizeof cn)==0 && cn.ret);
    id<MTLCommandBuffer> bo = [(id)co.ret retain];
    [bo encodeWaitForEvent:ev_ooo value:1];
    struct unixcall_generic_obj_noret ro = {h_old}, rn = {h_new};
    CHECK(call(b,12,&ro,sizeof ro)==0 && call(b,12,&rn,sizeof rn)==0 && call(b,13,&rn,sizeof rn)==0);
    CHECK(__atomic_load_n(&ring->cb_state[WMTR_CB_INDEX(h_old)], __ATOMIC_ACQUIRE) == WMTR_CB_WORD(h_new, MTLCommandBufferStatusCompleted));
    ev_ooo.signaledValue = 1;
    [bo waitUntilCompleted];
    usleep(20000);
    CHECK(__atomic_load_n(&ring->cb_state[WMTR_CB_INDEX(h_old)], __ATOMIC_ACQUIRE) == WMTR_CB_WORD(h_new, MTLCommandBufferStatusCompleted));
    [bo release]; [ev_ooo release]; [q3 release];
    /* failed call 12 on a client-handle CB whose creation returned nil publishes MTLCommandBufferStatusError (5) */
    QueueProbe *qnil = [[QueueProbe alloc] init];
    uint64_t h_nil = WMTR_HANDLE_TAG | WMTR_HANDLE_CB | 0x2015;
    struct unixcall_generic_obj_obj_ret cnil = {(uint64_t)qnil, h_nil};
    CHECK(call_flags(b,11,WMTR_F_CLIENT_HANDLE,&cnil,sizeof cnil)==0 && cnil.ret == 0);
    struct unixcall_generic_obj_noret rnil = {h_nil};
    CHECK(call(b,12,&rnil,sizeof rnil)==STATUS_INVALID_HANDLE);
    CHECK(__atomic_load_n(&ring->cb_state[WMTR_CB_INDEX(h_nil)], __ATOMIC_ACQUIRE) == WMTR_CB_WORD(h_nil, 5));
    [qnil release];
    /* a receiver that is not a client handle is not watched */
    struct unixcall_generic_obj_obj_ret c4 = {(uint64_t)q, 0};
    CHECK(call(b,11,&c4,sizeof c4)==0 && c4.ret);
    struct unixcall_generic_obj_noret r4 = {c4.ret};
    uint64_t before[3] = {
      __atomic_load_n(&ring->cb_state[WMTR_CB_INDEX(h1)], __ATOMIC_ACQUIRE),
      __atomic_load_n(&ring->cb_state[WMTR_CB_INDEX(h2)], __ATOMIC_ACQUIRE), 0};
    CHECK(call(b,12,&r4,sizeof r4)==0 && call(b,13,&r4,sizeof r4)==0);
    CHECK(__atomic_load_n(&ring->cb_state[WMTR_CB_INDEX(h1)], __ATOMIC_ACQUIRE) == before[0] &&
          __atomic_load_n(&ring->cb_state[WMTR_CB_INDEX(h2)], __ATOMIC_ACQUIRE) == before[1]);
    wmtr_host_destroy(b); /* the ring stays mapped here to see that nothing is written */
    ev.signaledValue = 1;
    [b2 waitUntilCompleted];
    usleep(50000);
    CHECK(b2.status == MTLCommandBufferStatusCompleted &&
          __atomic_load_n(&ring->cb_state[WMTR_CB_INDEX(h2)], __ATOMIC_ACQUIRE) == 0);
    free(ring);
    [b1 release]; [b2 release]; [ev release]; [q release]; [q2 release];
  }
  { /* nextDrawable sideband exports drawable.texture into the slot's virtual pool and object registry */
    a = new_host();
    CHECK(call(a,10,&pa,sizeof pa)==0);
    struct unixcall_generic_obj_ret lyr = {0};
    CHECK(call(a,53,&lyr,sizeof lyr)==0 && alive == 1);
    DrawableProbe *dp = [[DrawableProbe alloc] init];
    LifetimeProbe *tp = [[LifetimeProbe alloc] init];
    dp->fakeTexture = tp;
    next_drawable_probe = dp;
    struct unixcall_generic_obj_obj_ret nd = {lyr.ret, 0};
    CHECK(call(a,67,&nd,sizeof nd)==0 && nd.ret == (uint64_t)dp);
    next_drawable_probe = nil;
    [dp release]; [tp release]; /* only the host's virtual pool retains them now */
    CHECK(a->slots[0].aux[0] == (uint64_t)dp && a->slots[0].aux[1] == (uint64_t)tp);
    CHECK(alive == 3);
    struct unixcall_generic_obj_uint64_ret qt = {(uint64_t)tp, 0};
    CHECK(call(a,5,&qt,sizeof qt)==0 && qt.ret == 42);
    uint64_t borrowed_tex = (uint64_t)tp;
    CHECK(call(a,1,&borrowed_tex,8)==STATUS_INVALID_HANDLE && alive == 3);
    pool = pa.ret; CHECK(call(a,1,&pool,8)==0);
    CHECK(alive == 0);
    destroy_host(a);
  }
  /* Consecutive hardware faults on the same thread (even with an active sigaltstack) must all be caught,
   * leave SIGSEGV unblocked, and leave SS_ONSTACK cleared (via sigreturn -> fault_trampoline). */
  {
    void *altmem = malloc(SIGSTKSZ);
    stack_t alt = { .ss_sp = altmem, .ss_size = SIGSTKSZ, .ss_flags = 0 }, prev_alt = {0};
    int installed_alt = (sigaltstack(NULL, &prev_alt) == 0 && (prev_alt.ss_flags & SS_DISABLE) &&
                         sigaltstack(&alt, NULL) == 0);
    for (int i = 0; i < 2; i++) {
      a = new_host();
      struct unixcall_generic_obj_uint64_ret f = {0, 0};
      CHECK(call(a, 6, &f, sizeof f) == STATUS_ACCESS_VIOLATION && a->faulted);
      CHECK(call(a, 6, &f, sizeof f) == STATUS_ACCESS_VIOLATION);
      stack_t cur_alt = {0};
      CHECK(sigaltstack(NULL, &cur_alt) == 0 && (cur_alt.ss_flags & SS_ONSTACK) == 0);
      sigset_t mask;
      CHECK(sigprocmask(SIG_SETMASK, NULL, &mask) == 0 && !sigismember(&mask, SIGSEGV));
      destroy_host(a);
    }
    if (installed_alt) {
      stack_t dis = { .ss_sp = altmem, .ss_size = SIGSTKSZ, .ss_flags = SS_DISABLE };
      CHECK(sigaltstack(&dis, NULL) == 0);
    }
    free(altmem);
  }
  /* Single-pass OBJECT_VALIDATE_LEASE: partial validation failure must unlease earlier handles (no leak),
   * and lists exceeding OBJECT_LEASE_INLINE (64) + heap realloc (128) with duplicates must balance retains. */
  {
    a = new_host();
    enum { NOBJ = 140 };
    uint64_t objs[NOBJ];
    for (int i = 0; i < NOBJ; i++) {
      owned = (struct unixcall_generic_obj_ret){0};
      CHECK(call(a, 4, &owned, sizeof owned) == 0 && owned.ret);
      objs[i] = owned.ret;
    }
    CHECK(alive == NOBJ);
    /* Build a valid render command list with 140 unique textures + consecutive duplicates via execute(). */
    struct {
      struct wmtr_req_ext r;
      uint32_t relocs[NOBJ * 2 + 1];
      struct unixcall_generic_obj_cmd_noret p;
      struct wmtcmd_render_settexture cmds[NOBJ * 2];
    } *big = calloc(1, sizeof *big + WMTR_COPY_SLACK);
    big->r.h.call = 38; big->r.h.flags = WMTR_F_SYNC; big->r.h.slot = 0;
    big->r.h.params_size = sizeof big->p;
    big->r.n_reloc = NOBJ * 2;
    uint32_t poff = wmtr_req_payload_offset(&big->r);
    uint8_t *base = (uint8_t *)big + poff;
    struct unixcall_generic_obj_cmd_noret *bp = (void *)base;
    struct wmtcmd_render_settexture *bc = (void *)(base + WMTR_ALIGN8(sizeof *bp));
    uint32_t *brel = (void *)((uint8_t *)big + sizeof big->r);
    bp->encoder = objs[0];
    uint32_t ri = 0;
    uint64_t ref0 = WMTR_REF_EXTRA | (uint32_t)((uint8_t *)&bc[0] - base);
    memcpy(&bp->cmd_head, &ref0, 8);
    brel[ri++] = (uint32_t)((uint8_t *)&bp->cmd_head - base);
    for (int i = 0; i < NOBJ * 2; i++) {
      bc[i].type = WMTRenderCommandSetFragmentTexture;
      bc[i].texture = objs[i / 2]; /* consecutive duplicates test last_leased + >128 unique tests heap growth */
      if (i + 1 < NOBJ * 2) {
        uint64_t ref = WMTR_REF_EXTRA | (uint32_t)((uint8_t *)&bc[i + 1] - base);
        memcpy(&bc[i].next, &ref, 8);
        brel[ri++] = (uint32_t)((uint8_t *)&bc[i].next - base);
      }
    }
    big->r.payload_size = (uint32_t)((uint8_t *)&bc[NOBJ * 2] - base);
    big->r.h.size = WMTR_ALIGN8(poff + big->r.payload_size);
    uint8_t *copy = calloc(1, big->r.h.size + WMTR_COPY_SLACK);
    memcpy(copy, big, big->r.h.size);
    execute(a, copy, big->r.h.size);
    CHECK(a->slots[0].status == STATUS_SUCCESS);
    /* Now corrupt the final command to a garbage handle: earlier 140 leases must be rolled back cleanly. */
    bc[NOBJ * 2 - 1].texture = 0xdeadbeefull;
    memcpy(copy, big, big->r.h.size);
    execute(a, copy, big->r.h.size);
    CHECK(a->slots[0].status == STATUS_INVALID_HANDLE);
    free(copy); free(big);
    for (int i = 0; i < NOBJ; i++) CHECK(call(a, 1, &objs[i], 8) == 0);
    CHECK(alive == 0);
    destroy_host(a);
    CHECK(!call_has_object_export[12] && !call_has_object_export[16] && !call_has_object_export[36] &&
          !call_has_object_export[37] && !call_has_object_export[38] && !call_has_object_export[47]);
    CHECK(call_has_object_export[0] && call_has_object_export[1] && call_has_object_export[4] &&
          call_has_object_export[32] && call_has_object_export[33] && call_has_object_export[71] &&
          call_has_object_export[73] && call_has_object_export[91] && call_has_object_export[114] &&
          call_has_object_export[116]);
  }
  { /* async client-handle nextDrawable + drawable.texture + nil propagation under strict object provenance */
    a = new_host();
    CHECK(call(a,10,&pa,sizeof pa)==0);
    struct unixcall_generic_obj_ret lyr = {0};
    CHECK(call(a,53,&lyr,sizeof lyr)==0 && alive == 1);
    DrawableProbe *dp = [[DrawableProbe alloc] init];
    LifetimeProbe *tp = [[LifetimeProbe alloc] init];
    dp->fakeTexture = tp;
    next_drawable_probe = dp;
    uint64_t dh = WMTR_HANDLE_TAG | 0x4001, th = WMTR_HANDLE_TAG | 0x4002;
    struct unixcall_generic_obj_obj_ret nd = {lyr.ret, dh};
    CHECK(call_flags(a,67,WMTR_F_CLIENT_HANDLE,&nd,sizeof nd)==0);
    next_drawable_probe = nil;
    [dp release];
    CHECK(atomic_load_explicit(&a->handles[handle_slot(dh)].obj, memory_order_acquire) == (uint64_t)dp && alive == 3);
    struct unixcall_generic_obj_obj_ret dt = {dh, th};
    CHECK(call_flags(a,66,WMTR_F_CLIENT_HANDLE,&dt,sizeof dt)==0);
    [tp release];
    CHECK(atomic_load_explicit(&a->handles[handle_slot(th)].obj, memory_order_acquire) == (uint64_t)tp && alive == 3);
    struct unixcall_generic_obj_ret q47 = {0};
    CHECK(call(a,62,&q47,sizeof q47)==0 && q47.ret);
    struct unixcall_generic_obj_obj_ret cb47 = {q47.ret, 0};
    CHECK(call(a,11,&cb47,sizeof cb47)==0 && cb47.ret);
    struct unixcall_generic_obj_obj_noret pr = {cb47.ret, dh};
    CHECK(call(a,47,&pr,sizeof pr)==0 && !a->faulted);
    /* nil drawable propagation (67 -> 66 -> 47) stores known-nil and skips cleanly */
    atomic_store(&drawable_force_nil, 1);
    uint64_t dh_nil = WMTR_HANDLE_TAG | 0x4003, th_nil = WMTR_HANDLE_TAG | 0x4004;
    struct unixcall_generic_obj_obj_ret nd_nil = {lyr.ret, dh_nil};
    CHECK(call_flags(a,67,WMTR_F_CLIENT_HANDLE,&nd_nil,sizeof nd_nil)==0);
    CHECK(atomic_load_explicit(&a->handles[handle_slot(dh_nil)].id, memory_order_acquire) == dh_nil &&
          atomic_load_explicit(&a->handles[handle_slot(dh_nil)].obj, memory_order_acquire) == 0);
    struct unixcall_generic_obj_obj_ret dt_nil = {dh_nil, th_nil};
    CHECK(call_flags(a,66,WMTR_F_CLIENT_HANDLE,&dt_nil,sizeof dt_nil)==0);
    CHECK(atomic_load_explicit(&a->handles[handle_slot(th_nil)].id, memory_order_acquire) == th_nil &&
          atomic_load_explicit(&a->handles[handle_slot(th_nil)].obj, memory_order_acquire) == 0);
    struct unixcall_generic_obj_obj_noret pr_nil = {cb47.ret, dh_nil};
    CHECK(call(a,47,&pr_nil,sizeof pr_nil)==0 && !a->faulted);
    atomic_store(&drawable_force_nil, 0);
    pool = pa.ret; CHECK(call(a,1,&pool,8)==0);
    CHECK(alive == 0);
    destroy_host(a);
  }
  { /* Real-ring executor() + present_q concurrency: dec_slot=1 cross-slot pool pop ordering + queue_recovery locking */
    drawable_hold_enter = dispatch_semaphore_create(0);
    drawable_hold_release = dispatch_semaphore_create(0);
    a = new_host();
    struct unixcall_generic_obj_ret p0 = {WMTR_HANDLE_TAG | WMTR_HANDLE_POOL | 1};
    struct unixcall_generic_obj_ret p1a = {WMTR_HANDLE_TAG | WMTR_HANDLE_POOL | (1ull << 32) | 1};
    struct unixcall_generic_obj_ret p1b = {WMTR_HANDLE_TAG | WMTR_HANDLE_POOL | (1ull << 32) | 2};
    uint64_t q1_seq = ring_push(a, 1, 10, WMTR_F_CLIENT_HANDLE, &p1a, sizeof p1a);
    (void)q1_seq;
    struct unixcall_generic_obj_ret pr1 = {0};
    ring_push(a, 1, 53, 0, &pr1, sizeof pr1); /* LifetimeProbe in P1a */
    ring_push(a, 0, 10, WMTR_F_CLIENT_HANDLE, &p0, sizeof p0);
    struct unixcall_generic_obj_ret lyr = {0};
    uint64_t lseq = ring_push(a, 0, 53, WMTR_F_SYNC, &lyr, sizeof lyr);
    CHECK(ring_wait(a, 0, lseq, &lyr, sizeof lyr) == 0 && lyr.ret);
    /* Create a client queue on slot 0 before holding present_q so both present_q and executor hit callbacks->lock */
    struct unixcall_generic_obj_uint64_obj_ret nq0 = {0, 4, 0};
    uint64_t nq0_seq = ring_push(a, 0, 9, WMTR_F_SYNC, &nq0, sizeof nq0);
    CHECK(ring_wait(a, 0, nq0_seq, &nq0, sizeof nq0) == 0 && nq0.ret);
    atomic_store_explicit(&drawable_hold_armed, 1, memory_order_release);
    struct unixcall_generic_obj_obj_ret nd_async = {lyr.ret, WMTR_HANDLE_TAG | 0x5001};
    ring_push(a, 0, 67, WMTR_F_CLIENT_HANDLE, &nd_async, sizeof nd_async);
    CHECK(dispatch_semaphore_wait(drawable_hold_enter, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
    /* While slot 0's async 67 blocks on present_q, slot 1 pops P1a then opens P1b + probe + pops P1b.
     * dec_slot=1 must defer P1b open/pop behind P1a drain on present_q instead of executing inline out of order. */
    uint64_t rel_p1a = p1a.ret;
    ring_push(a, 1, 1, 0, &rel_p1a, 8);
    ring_push(a, 1, 10, WMTR_F_CLIENT_HANDLE, &p1b, sizeof p1b);
    ring_push(a, 1, 53, 0, &pr1, sizeof pr1);
    uint64_t rel_p1b = p1b.ret;
    uint64_t s1_end = ring_push(a, 1, 1, WMTR_F_SYNC, &rel_p1b, 8);
    /* While present_q is still stalled, slot 0 queues call 11+137 (deferred via slot_deferred[0]), and slot 2
     * runs call 9/11/137/qr_failed/1 inline on wmtr-executor concurrently against callbacks->lock once present_q unblocks. */
    struct unixcall_generic_obj_obj_ret cb0 = {nq0.ret, WMTR_HANDLE_TAG | WMTR_HANDLE_CB | 0x5002};
    ring_push(a, 0, 11, WMTR_F_CLIENT_HANDLE, &cb0, sizeof cb0);
    struct unixcall_generic_obj_obj_noret rs0 = {nq0.ret, (uint64_t)nq0.ret};
    ring_push(a, 0, 137, 0, &rs0, sizeof rs0);
    struct unixcall_generic_obj_uint64_obj_ret nq2 = {0, 4, 0};
    uint64_t nq2_seq = ring_push(a, 2, 9, WMTR_F_SYNC, &nq2, sizeof nq2);
    CHECK(ring_wait(a, 2, nq2_seq, &nq2, sizeof nq2) == 0 && nq2.ret); /* executor stays responsive! */
    /* Release present_q and race slot 2 executor calls (9/11/137) concurrently with present_q drain */
    dispatch_semaphore_signal(drawable_hold_release);
    qr_failed(a->callbacks, (id)nq2.ret, (id)nq2.ret, MTLCommandBufferErrorTimeout);
    struct unixcall_generic_obj_obj_ret cb2 = {nq2.ret, 0};
    uint64_t cb2_seq = ring_push(a, 2, 11, WMTR_F_SYNC, &cb2, sizeof cb2);
    CHECK(ring_wait(a, 2, cb2_seq, &cb2, sizeof cb2) == 0 && cb2.ret);
    CHECK(ring_wait(a, 1, s1_end, &rel_p1b, 8) == 0 && !a->faulted);
    uint64_t rel_p0 = p0.ret;
    uint64_t s0_end = ring_push(a, 0, 1, WMTR_F_SYNC, &rel_p0, 8);
    CHECK(ring_wait(a, 0, s0_end, &rel_p0, 8) == 0);
    uint64_t rel_nq0 = nq0.ret, rel_nq2 = nq2.ret;
    uint64_t rn0 = ring_push(a, 0, 1, WMTR_F_SYNC, &rel_nq0, 8);
    uint64_t rn2 = ring_push(a, 2, 1, WMTR_F_SYNC, &rel_nq2, 8);
    CHECK(ring_wait(a, 0, rn0, &rel_nq0, 8) == 0 && ring_wait(a, 2, rn2, &rel_nq2, 8) == 0);
    uint64_t ping0 = ring_push(a, 0, WMTR_CTL_PING, WMTR_F_CONTROL | WMTR_F_SYNC, NULL, 0);
    CHECK(ring_wait(a, 0, ping0, NULL, 0) == 0 && !a->faulted);
    destroy_host(a);
    CHECK(alive == 0);
    dispatch_release(drawable_hold_enter);
    dispatch_release(drawable_hold_release);
  }
  { /* Blocker 2: handle_slot() strict disjointness + concurrent present_q/executor handle_store + cross-slot call 0 */
    uint64_t nh = WMTR_HANDLE_TAG | 0x1234;
    uint64_t ch = WMTR_HANDLE_TAG | WMTR_HANDLE_CB | 0x1234;
    uint64_t nh_wrap = WMTR_HANDLE_TAG | (0x1234 + WMTR_HANDLE_SLOTS / 2);
    CHECK(handle_slot(nh) < WMTR_HANDLE_SLOTS / 2);
    CHECK(handle_slot(ch) >= WMTR_HANDLE_SLOTS / 2 && handle_slot(ch) < WMTR_HANDLE_SLOTS);
    CHECK(handle_slot(nh_wrap) == handle_slot(nh));
    a = new_host();
    struct unixcall_generic_obj_ret p0 = {WMTR_HANDLE_TAG | WMTR_HANDLE_POOL | 1};
    struct unixcall_generic_obj_ret p2 = {WMTR_HANDLE_TAG | WMTR_HANDLE_POOL | (2ull << 32) | 1};
    ring_push(a, 0, 10, WMTR_F_CLIENT_HANDLE, &p0, sizeof p0);
    ring_push(a, 2, 10, WMTR_F_CLIENT_HANDLE, &p2, sizeof p2);
    struct unixcall_generic_obj_ret lyr = {0};
    uint64_t ls = ring_push(a, 0, 53, WMTR_F_SYNC, &lyr, sizeof lyr);
    CHECK(ring_wait(a, 0, ls, &lyr, sizeof lyr) == 0 && lyr.ret);
    /* Create a non-CB handle dh_keep and a CB handle sharing raw low bits: cb must not clobber dh_keep */
    uint64_t dh_keep = WMTR_HANDLE_TAG | 0x2222, cb_sep = WMTR_HANDLE_TAG | WMTR_HANDLE_CB | 0x2222;
    struct unixcall_generic_obj_obj_ret dk = {lyr.ret, dh_keep};
    uint64_t dks = ring_push(a, 0, 67, WMTR_F_CLIENT_HANDLE | WMTR_F_SYNC, &dk, sizeof dk);
    CHECK(ring_wait(a, 0, dks, &dk, sizeof dk) == 0);
    struct unixcall_generic_obj_uint64_obj_ret nq2 = {0, 8, 0};
    uint64_t nq2_s = ring_push(a, 2, 9, WMTR_F_SYNC, &nq2, sizeof nq2);
    CHECK(ring_wait(a, 2, nq2_s, &nq2, sizeof nq2) == 0 && nq2.ret);
    struct unixcall_generic_obj_obj_ret cb_d = {nq2.ret, cb_sep};
    uint64_t cbs = ring_push(a, 2, 11, WMTR_F_CLIENT_HANDLE | WMTR_F_SYNC, &cb_d, sizeof cb_d);
    CHECK(ring_wait(a, 2, cbs, &cb_d, sizeof cb_d) == 0);
    uint64_t resolved = 0; int knil = 0;
    CHECK(resolve_client_handle(a, dh_keep, &resolved, &knil) && resolved && !knil);
    /* Hold present_q while queuing async 67 (present_q) and racing executor async 66 on colliding handle_slot indices
     * plus cross-slot call 0 retain on dh_keep */
    drawable_hold_enter = dispatch_semaphore_create(0);
    drawable_hold_release = dispatch_semaphore_create(0);
    atomic_store_explicit(&drawable_hold_armed, 1, memory_order_release);
    struct unixcall_generic_obj_obj_ret nd_hold = {lyr.ret, WMTR_HANDLE_TAG | 0x2223};
    ring_push(a, 0, 67, WMTR_F_CLIENT_HANDLE, &nd_hold, sizeof nd_hold);
    CHECK(dispatch_semaphore_wait(drawable_hold_enter, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
    /* Cross-slot call 0 retain while present_inflight > 0 */
    uint64_t ret_h = dh_keep;
    uint64_t ret_s = ring_push(a, 1, 0, WMTR_F_SYNC, &ret_h, 8);
    /* Queue 64 async 67s on slot 0 (present_q) and release present_q while slot 2 executes 64 colliding 66s inline */
    for (uint32_t i = 0; i < 64; i++) {
      struct unixcall_generic_obj_obj_ret nd_r = {lyr.ret, WMTR_HANDLE_TAG | (0x100u + i)};
      ring_push(a, 0, 67, WMTR_F_CLIENT_HANDLE, &nd_r, sizeof nd_r);
    }
    dispatch_semaphore_signal(drawable_hold_release);
    for (uint32_t i = 0; i < 64; i++) {
      struct unixcall_generic_obj_obj_ret dt_r = {dh_keep, WMTR_HANDLE_TAG | (0x100u + WMTR_HANDLE_SLOTS / 2 + i)};
      ring_push(a, 2, 66, WMTR_F_CLIENT_HANDLE, &dt_r, sizeof dt_r);
    }
    CHECK(ring_wait(a, 1, ret_s, &ret_h, 8) == 0);
    uint64_t rel_dh = dh_keep;
    uint64_t rds = ring_push(a, 1, 1, WMTR_F_SYNC, &rel_dh, 8);
    CHECK(ring_wait(a, 1, rds, &rel_dh, 8) == 0);
    uint64_t rel_p0 = p0.ret, rel_p2 = p2.ret;
    uint64_t s0_w = ring_push(a, 0, 1, WMTR_F_SYNC, &rel_p0, 8);
    uint64_t s2_w = ring_push(a, 2, 1, WMTR_F_SYNC, &rel_p2, 8);
    CHECK(ring_wait(a, 0, s0_w, &rel_p0, 8) == 0 && ring_wait(a, 2, s2_w, &rel_p2, 8) == 0);
    uint64_t rel_nq2 = nq2.ret;
    uint64_t q2_w = ring_push(a, 2, 1, WMTR_F_SYNC, &rel_nq2, 8);
    CHECK(ring_wait(a, 2, q2_w, &rel_nq2, 8) == 0 && !a->faulted);
    destroy_host(a);
    CHECK(alive == 0);
    dispatch_release(drawable_hold_enter);
    dispatch_release(drawable_hold_release);
  }
  { /* Batched EndEncoding (30/36, 31/37, 32/38, 129/36 + WMTR_F_CLIENT_HANDLE), >16 open encoders on one CB,
     * mid-session object_drop open-encoder teardown (vpool_pop, VPOOL_LOOSE, call 1), and all guarded CB calls. */
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:4 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> rt_tex = [dev newTextureWithDescriptor:td];

    /* 1. All 4 encoder creation paths + batched EndEncoding (normal handles) -> 17 + 12 + 13 succeed */
    a = new_host();
    struct unixcall_generic_obj_ret pool_b = {0}; CHECK(call(a, 10, &pool_b, sizeof pool_b) == 0);
    struct unixcall_generic_obj_ret qr2 = {0}; CHECK(call(a, 62, &qr2, sizeof qr2) == 0);
    struct unixcall_generic_obj_obj_ret sev = {(obj_handle_t)dev, 0}; CHECK(call(a, 15, &sev, sizeof sev) == 0 && sev.ret);
    struct unixcall_generic_obj_obj_ret cb2 = {qr2.ret, 0}; CHECK(call(a, 11, &cb2, sizeof cb2) == 0 && cb2.ret);
    struct unixcall_generic_obj_obj_ret benc = {cb2.ret, 0}; CHECK(call(a, 30, &benc, sizeof benc) == 0 && benc.ret);
    CHECK(call_cmd_end(a, 36, benc.ret, WMTBlitCommandEndEncoding) == 0 && !a->faulted);
    struct unixcall_generic_obj_uint64_obj_ret cenc = {cb2.ret, 0, 0}; CHECK(call(a, 31, &cenc, sizeof cenc) == 0 && cenc.ret);
    CHECK(call_cmd_end(a, 37, cenc.ret, WMTComputeCommandEndEncoding) == 0 && !a->faulted);
    CHECK(call_render_enc(a, 0, cb2.ret, rt_tex, 0) == 0 && !a->faulted);
    uint64_t renc = ((struct unixcall_generic_obj_uint64_obj_ret *)a->slots[0].data)->ret; CHECK(renc);
    CHECK(call_cmd_end(a, 38, renc, WMTRenderCommandEndEncoding) == 0 && !a->faulted);
    struct unixcall_mtlcommandbuffer_blitcommandencoderwithsamplebuffers sbenc = {.cmdbuf = cb2.ret};
    CHECK(call(a, 129, &sbenc, sizeof sbenc) == 0 && sbenc.ret);
    CHECK(call_cmd_end(a, 36, sbenc.ret, WMTBlitCommandEndEncoding) == 0 && !a->faulted);
    os_unfair_lock_lock(&a->object_lock);
    struct object_entry *eb = object_find(a, benc.ret, 0), *ec = object_find(a, cenc.ret, 0),
                        *er = object_find(a, renc, 0), *es = object_find(a, sbenc.ret, 0), *ecb = object_find(a, cb2.ret, 0);
    CHECK(eb && !eb->open_encoder && ec && !ec->open_encoder && er && !er->open_encoder &&
          es && !es->open_encoder && ecb && ecb->cb_open_encoders == 0);
    os_unfair_lock_unlock(&a->object_lock);
    struct unixcall_generic_obj_obj_uint64_noret sig = {cb2.ret, sev.ret, 9};
    CHECK(call(a, 17, &sig, sizeof sig) == 0 && !a->faulted);
    struct unixcall_generic_obj_noret cm = {cb2.ret};
    CHECK(call(a, 12, &cm, sizeof cm) == 0 && !a->faulted);
    CHECK(call(a, 13, &cm, sizeof cm) == 0);

    /* 2. WMTR_F_CLIENT_HANDLE command buffer (11) + client-handle encoders (30/31/32) + batched EndEncoding */
    uint64_t ch_cb = WMTR_HANDLE_TAG | WMTR_HANDLE_CB | 0x7001;
    uint64_t ch_be = WMTR_HANDLE_TAG | 0x7002, ch_ce = WMTR_HANDLE_TAG | 0x7003, ch_re = WMTR_HANDLE_TAG | 0x7004;
    struct unixcall_generic_obj_obj_ret ch_cb_req = {qr2.ret, ch_cb};
    CHECK(call_flags(a, 11, WMTR_F_CLIENT_HANDLE, &ch_cb_req, sizeof ch_cb_req) == 0);
    struct unixcall_generic_obj_obj_ret ch_be_req = {ch_cb, ch_be};
    CHECK(call_flags(a, 30, WMTR_F_CLIENT_HANDLE, &ch_be_req, sizeof ch_be_req) == 0);
    CHECK(call_cmd_end(a, 36, ch_be, WMTBlitCommandEndEncoding) == 0 && !a->faulted);
    struct unixcall_generic_obj_uint64_obj_ret ch_ce_req = {ch_cb, 0, ch_ce};
    CHECK(call_flags(a, 31, WMTR_F_CLIENT_HANDLE, &ch_ce_req, sizeof ch_ce_req) == 0);
    CHECK(call_cmd_end(a, 37, ch_ce, WMTComputeCommandEndEncoding) == 0 && !a->faulted);
    CHECK(call_render_enc(a, WMTR_F_CLIENT_HANDLE, ch_cb, rt_tex, ch_re) == 0 && !a->faulted);
    CHECK(call_cmd_end(a, 38, ch_re, WMTRenderCommandEndEncoding) == 0 && !a->faulted);
    sig = (struct unixcall_generic_obj_obj_uint64_noret){ch_cb, sev.ret, 10};
    CHECK(call(a, 17, &sig, sizeof sig) == 0 && !a->faulted);
    cm = (struct unixcall_generic_obj_noret){ch_cb};
    CHECK(call(a, 12, &cm, sizeof cm) == 0 && !a->faulted);
    CHECK(call(a, 13, &cm, sizeof cm) == 0);
    destroy_host(a);

    /* 3. >16 (20) open encoders on one CB: guard ends ALL 20, sets faulted, returns STATUS_INVALID_PARAMETER */
    @autoreleasepool {
    a = new_host();
    pool_b = (struct unixcall_generic_obj_ret){0}; CHECK(call(a, 10, &pool_b, sizeof pool_b) == 0);
    qr2 = (struct unixcall_generic_obj_ret){0}; CHECK(call(a, 62, &qr2, sizeof qr2) == 0);
    cb2 = (struct unixcall_generic_obj_obj_ret){qr2.ret, 0}; CHECK(call(a, 11, &cb2, sizeof cb2) == 0 && cb2.ret);
    EncoderProbe *probes[20];
    for (int i = 0; i < 20; i++) {
      struct unixcall_generic_obj_obj_ret cb_tmp = {qr2.ret, 0}; CHECK(call(a, 11, &cb_tmp, sizeof cb_tmp) == 0 && cb_tmp.ret);
      probes[i] = [[EncoderProbe alloc] init];
      next_encoder_probe = [probes[i] autorelease];
      benc = (struct unixcall_generic_obj_obj_ret){cb_tmp.ret, 0};
      CHECK(call(a, 30, &benc, sizeof benc) == 0 && benc.ret == (uint64_t)probes[i]);
      next_encoder_probe = nil;
      os_unfair_lock_lock(&a->object_lock);
      struct object_entry *ep = object_find(a, benc.ret, 0), *ecbt = object_find(a, cb_tmp.ret, 0), *ecb2 = object_find(a, cb2.ret, 0);
      if (ecbt && ecbt->cb_open_encoders) ecbt->cb_open_encoders--;
      if (ep) ep->encoder_cb = cb2.ret;
      if (ecb2) ecb2->cb_open_encoders++;
      os_unfair_lock_unlock(&a->object_lock);
    }
    sig = (struct unixcall_generic_obj_obj_uint64_noret){cb2.ret, (obj_handle_t)0, 11};
    before = dispatched;
    CHECK(call(a, 17, &sig, sizeof sig) == STATUS_INVALID_PARAMETER && dispatched == before && a->faulted);
    int all_ended = 1;
    for (int i = 0; i < 20; i++) if (probes[i]->ended != 1) all_ended = 0;
    CHECK(all_ended);
    os_unfair_lock_lock(&a->object_lock);
    ecb = object_find(a, cb2.ret, 0);
    CHECK(ecb && ecb->cb_open_encoders == 0);
    os_unfair_lock_unlock(&a->object_lock);
    destroy_host(a);
    next_encoder_probe = nil;
    }
    CHECK(alive == 0);

    /* 4. Mid-session object_drop teardown (vpool_pop, call 1 NSObject_release, VPOOL_LOOSE eviction) ends open encoders */
    @autoreleasepool {
    a = new_host();
    qr2 = (struct unixcall_generic_obj_ret){0}; CHECK(call(a, 62, &qr2, sizeof qr2) == 0);
    cb2 = (struct unixcall_generic_obj_obj_ret){qr2.ret, 0}; CHECK(call(a, 11, &cb2, sizeof cb2) == 0 && cb2.ret);
    /* (a) vpool_pop containing real MTLBlitCommandEncoder + retained probe still lets cb2 commit cleanly! */
    struct unixcall_generic_obj_ret pool_inner = {0}; CHECK(call(a, 10, &pool_inner, sizeof pool_inner) == 0);
    benc = (struct unixcall_generic_obj_obj_ret){cb2.ret, 0}; CHECK(call(a, 30, &benc, sizeof benc) == 0 && benc.ret);
    uint64_t pool_rel = pool_inner.ret; CHECK(call(a, 1, &pool_rel, 8) == 0 && !a->faulted);
    cm = (struct unixcall_generic_obj_noret){cb2.ret};
    CHECK(call(a, 12, &cm, sizeof cm) == 0 && !a->faulted);
    CHECK(call(a, 13, &cm, sizeof cm) == 0);
    /* (b) call 1 dropping last ref after retain + vpool_pop ends EncoderProbe cleanly without fault */
    cb2 = (struct unixcall_generic_obj_obj_ret){qr2.ret, 0}; CHECK(call(a, 11, &cb2, sizeof cb2) == 0 && cb2.ret);
    pool_inner = (struct unixcall_generic_obj_ret){0}; CHECK(call(a, 10, &pool_inner, sizeof pool_inner) == 0);
    EncoderProbe *retained_probe = [[EncoderProbe alloc] init];
    next_encoder_probe = [retained_probe autorelease];
    benc = (struct unixcall_generic_obj_obj_ret){cb2.ret, 0}; CHECK(call(a, 30, &benc, sizeof benc) == 0 && benc.ret);
    uint64_t enc_h = benc.ret;
    CHECK(call(a, 0, &enc_h, 8) == 0); /* retain beyond pool */
    pool_rel = pool_inner.ret; CHECK(call(a, 1, &pool_rel, 8) == 0);
    CHECK(retained_probe->ended == 0);
    CHECK(call(a, 1, &enc_h, 8) == 0 && !a->faulted); /* drop last ref via call 1: must end before release */
    CHECK(retained_probe->ended == 1);
    os_unfair_lock_lock(&a->object_lock);
    ecb = object_find(a, cb2.ret, 0);
    CHECK(ecb && ecb->cb_open_encoders == 0);
    os_unfair_lock_unlock(&a->object_lock);
    /* (c) VPOOL_LOOSE eviction (no open vpool) ends evicted EncoderProbe before dealloc */
    EncoderProbe *loose_probe = [[EncoderProbe alloc] init];
    next_encoder_probe = loose_probe;
    struct unixcall_generic_obj_obj_ret cb_loose = {qr2.ret, 0}; CHECK(call(a, 11, &cb_loose, sizeof cb_loose) == 0 && cb_loose.ret);
    benc = (struct unixcall_generic_obj_obj_ret){cb_loose.ret, 0}; CHECK(call(a, 30, &benc, sizeof benc) == 0);
    for (int i = 0; i < VPOOL_LOOSE; i++) {
      struct unixcall_generic_obj_ret p53 = {0};
      CHECK(call(a, 53, &p53, sizeof p53) == 0);
    }
    CHECK(loose_probe->ended == 1);
    [loose_probe release];
    destroy_host(a);
    }
    CHECK(alive == 0);

    /* 5. Dangling-encoder refusal across every remaining guarded call (12, 17, 30, 31, 32, 58, 59, 102, 129) */
    const uint16_t guarded_calls[] = {12, 17, 30, 31, 32, 58, 59, 102, 129};
    for (size_t g = 0; g < sizeof guarded_calls / sizeof *guarded_calls; g++) {
      uint16_t gc = guarded_calls[g];
      a = new_host();
      pool_b = (struct unixcall_generic_obj_ret){0}; CHECK(call(a, 10, &pool_b, sizeof pool_b) == 0);
      qr2 = (struct unixcall_generic_obj_ret){0}; CHECK(call(a, 62, &qr2, sizeof qr2) == 0);
      cb2 = (struct unixcall_generic_obj_obj_ret){qr2.ret, 0}; CHECK(call(a, 11, &cb2, sizeof cb2) == 0 && cb2.ret);
      benc = (struct unixcall_generic_obj_obj_ret){cb2.ret, 0}; CHECK(call(a, 30, &benc, sizeof benc) == 0 && benc.ret);
      before = dispatched;
      NTSTATUS gst = STATUS_SUCCESS;
      if (gc == 12) {
        cm = (struct unixcall_generic_obj_noret){cb2.ret};
        gst = call(a, gc, &cm, sizeof cm);
      } else if (gc == 17 || gc == 102) {
        struct unixcall_generic_obj_obj_uint64_noret evp = {cb2.ret, 0, 1};
        gst = call(a, gc, &evp, sizeof evp);
      } else if (gc == 30) {
        struct unixcall_generic_obj_obj_ret p30 = {cb2.ret, 0};
        gst = call(a, gc, &p30, sizeof p30);
        CHECK(p30.ret == 0);
      } else if (gc == 31) {
        struct unixcall_generic_obj_uint64_obj_ret p31 = {cb2.ret, 0, 0};
        gst = call(a, gc, &p31, sizeof p31);
        CHECK(p31.ret == 0);
      } else if (gc == 32) {
        gst = call_render_enc(a, 0, cb2.ret, rt_tex, 0);
        CHECK(((struct unixcall_generic_obj_uint64_obj_ret *)a->slots[0].data)->ret == 0);
      } else if (gc == 58) {
        struct unixcall_mtlcommandbuffer_temporal_scale p58 = {.cmdbuf = cb2.ret};
        gst = call(a, gc, &p58, sizeof p58);
      } else if (gc == 59) {
        struct unixcall_mtlcommandbuffer_spatial_scale p59 = {.cmdbuf = cb2.ret};
        gst = call(a, gc, &p59, sizeof p59);
      } else if (gc == 129) {
        sbenc = (struct unixcall_mtlcommandbuffer_blitcommandencoderwithsamplebuffers){.cmdbuf = cb2.ret};
        gst = call(a, gc, &sbenc, sizeof sbenc);
        CHECK(sbenc.ret == 0);
      }
      CHECK(gst == STATUS_INVALID_PARAMETER && dispatched == before && a->faulted);
      os_unfair_lock_lock(&a->object_lock);
      ecb = object_find(a, cb2.ret, 0);
      CHECK(ecb && ecb->cb_open_encoders == 0);
      os_unfair_lock_unlock(&a->object_lock);
      destroy_host(a);
    }
    [rt_tex release];
    [dev release];
    CHECK(alive == 0);
  }
  printf("wmtr_lifetime_test: %s\n", failures ? "FAILED" : "all passed");
  return failures != 0;
} }
