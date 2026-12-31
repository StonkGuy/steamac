// A context whose ring thread is inside a slow driver call must not hold up the others.
//
// One Vulkan program of the guest may keep its ring thread busy for minutes: creating a
// pipeline or destroying a device can wait for the driver's shader compiles. Each case makes
// the renderer wait for such a ring in another way, and meanwhile measures a second context
// and the creation of a third, which the guest's compositor and every new program need:
//   exit      the program exits: its ring's memory is detached, then its context destroyed
//   destroy   the program destroys the ring (and goes on using its context)
//   wait      the program's context waits for the ring to reach a position
//
// Needs neither a VM nor a GPU (neptune-patches/0030 and 0904). The driver is this file built
// with -DSLOW_DRIVER: vkEnumerateInstanceVersion takes 3 s.
//   clang -std=gnu11 -Wall -Wextra -Werror -DSLOW_DRIVER -dynamiclib context-stall.c -o slow.dylib
//   clang -std=gnu11 -Wall -Wextra -Werror -Iwork/out/host/include context-stall.c \
//      -Wl,-rpath,$PWD/work/out/host/lib -o context-stall
//   ./context-stall <libvirglrenderer.1.dylib> <absolute path of slow.dylib>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>
#include <time.h>

#define SLOW_MS 3000

#ifdef SLOW_DRIVER
#define EXPORT __attribute__((visibility("default")))

EXPORT atomic_int slow_calls_running;

static int32_t enumerate_instance_version(uint32_t *version)
{
   atomic_fetch_add(&slow_calls_running, 1);
   struct timespec ts = { SLOW_MS / 1000, 0 };
   nanosleep(&ts, 0);
   *version = (1u << 22) | (3u << 12);
   atomic_fetch_sub(&slow_calls_running, 1);
   return 0;
}

static int32_t enumerate_nothing(const char *layer, uint32_t *count, void *properties)
{
   (void)layer;
   (void)properties;
   *count = 0;
   return 0;
}

EXPORT void *vkGetInstanceProcAddr(void *instance, const char *name)
{
   (void)instance;
   if (!strcmp(name, "vkEnumerateInstanceVersion"))
      return (void *)enumerate_instance_version;
   if (!strcmp(name, "vkEnumerateInstanceExtensionProperties"))
      return (void *)enumerate_nothing;
   return 0;
}

#else

#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>
#include <virgl/virglrenderer.h>

#define CHECK(test) do { if (!(test)) { fprintf(stderr, "failed at line %d: %s\n", __LINE__, #test); exit(1); } } while (0)

#define CAPSET_VENUS 4
#define LIMIT_MS 1000
#define MAP_SIZE 65536
#define RING_BUFFER_OFFSET 4096
#define RING_BUFFER_SIZE 32768

/* venus-protocol 1.1.3 */
enum {
   CMD_ENUMERATE_INSTANCE_VERSION = 137,
   CMD_CREATE_RING = 188,
   CMD_DESTROY_RING = 189,
   CMD_NOTIFY_RING = 190,
   CMD_WAIT_RING_SEQNO = 253,
   STYPE_RING_CREATE_INFO = 1000384000,
};

static struct {
   int (*init)(void *, int, struct virgl_renderer_callbacks *);
   void (*cleanup)(void *);
   int (*ctx_create)(uint32_t, uint32_t, uint32_t, const char *);
   void (*ctx_destroy)(uint32_t);
   int (*ctx_create_fence)(uint32_t, uint32_t, uint32_t, uint64_t);
   int (*create_blob)(const struct virgl_renderer_resource_create_blob_args *);
   int (*export_blob)(uint32_t, uint32_t *, int *);
   void (*detach_resource)(int, int);
   void (*resource_unref)(uint32_t);
   int (*submit_cmd)(void *, int, int);
} api;

static atomic_int *slow_calls_running;
static atomic_uint_fast64_t retired_fence;
static uint64_t next_fence;
static uint32_t next_ctx = 1, next_res = 100;
static int failures;

static uint64_t now_ms(void)
{
   return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000;
}

static void write_fence(void *cookie, uint32_t fence)
{
   (void)cookie;
   (void)fence;
}

static void write_context_fence(void *cookie, uint32_t ctx, uint32_t ring, uint64_t fence)
{
   (void)cookie;
   (void)ctx;
   (void)ring;
   atomic_store(&retired_fence, fence);
}

struct commands {
   uint32_t dw[64];
   int count;
};

static void u32(struct commands *c, uint32_t v)
{
   c->dw[c->count++] = v;
}

static void u64(struct commands *c, uint64_t v)
{
   u32(c, (uint32_t)v);
   u32(c, (uint32_t)(v >> 32));
}

static void submit(uint32_t ctx, struct commands *c)
{
   CHECK(!api.submit_cmd(c->dw, (int)ctx, c->count));
}

/* The context has executed everything submitted to it before. */
static bool round_trip(uint32_t ctx, unsigned limit_ms)
{
   const uint64_t fence = ++next_fence, start = now_ms();
   CHECK(!api.ctx_create_fence(ctx, 0, 0, fence));
   while (atomic_load(&retired_fence) != fence) {
      if (now_ms() - start > limit_ms)
         return false;
      usleep(200);
   }
   return true;
}

static void create_context(uint32_t ctx)
{
   CHECK(!api.ctx_create(ctx, CAPSET_VENUS, 5, "stall"));
}

static void *create_memory(uint32_t ctx, uint32_t res)
{
   const struct virgl_renderer_resource_create_blob_args blob = {
      .res_handle = res,
      .ctx_id = ctx,
      .blob_mem = VIRGL_RENDERER_BLOB_MEM_HOST3D,
      .blob_flags = VIRGL_RENDERER_BLOB_FLAG_USE_MAPPABLE,
      .size = MAP_SIZE,
   };
   CHECK(!api.create_blob(&blob));
   uint32_t type;
   int fd;
   CHECK(!api.export_blob(res, &type, &fd) && type == VIRGL_RENDERER_BLOB_FD_TYPE_SHM);
   void *map = mmap(NULL, MAP_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
   CHECK(map != MAP_FAILED);
   close(fd);
   return map;
}

struct program {
   uint32_t ctx, res;
   uint64_t ring;
   uint8_t *map;
   uint32_t tail;
};

/* A program whose ring thread is in the slow driver call. */
static void start_program(struct program *p)
{
   p->ctx = next_ctx++;
   p->res = next_res++;
   p->ring = 0x1000 + p->ctx;
   create_context(p->ctx);
   p->map = create_memory(p->ctx, p->res);

   struct commands c = { .count = 0 };
   u32(&c, CMD_CREATE_RING);
   u32(&c, 0);
   u64(&c, p->ring);
   u64(&c, 1);
   u32(&c, STYPE_RING_CREATE_INFO);
   u64(&c, 0); /* pNext */
   u32(&c, 0); /* flags */
   u32(&c, p->res);
   u64(&c, 0);        /* offset */
   u64(&c, MAP_SIZE); /* size */
   u64(&c, 5000000);  /* idleTimeout */
   u64(&c, 0);        /* headOffset */
   u64(&c, 4);        /* tailOffset */
   u64(&c, 8);        /* statusOffset */
   u64(&c, RING_BUFFER_OFFSET);
   u64(&c, RING_BUFFER_SIZE);
   u64(&c, 12); /* extraOffset */
   u64(&c, 4);  /* extraSize */
   submit(p->ctx, &c);
   CHECK(round_trip(p->ctx, LIMIT_MS));

   struct commands r = { .count = 0 };
   u32(&r, CMD_ENUMERATE_INSTANCE_VERSION);
   u32(&r, 0);
   u64(&r, 1);
   memcpy(p->map + RING_BUFFER_OFFSET, r.dw, r.count * 4);
   p->tail = r.count * 4;
   atomic_store((_Atomic uint32_t *)(p->map + 4), p->tail);

   struct commands n = { .count = 0 };
   u32(&n, CMD_NOTIFY_RING);
   u32(&n, 0);
   u64(&n, p->ring);
   u32(&n, p->tail);
   u32(&n, 0);
   submit(p->ctx, &n);
   for (int i = 0; i < 2000 && !atomic_load(slow_calls_running); i++)
      usleep(1000);
   CHECK(atomic_load(slow_calls_running) == 1);
}

static void check_others(const char *name, uint32_t other)
{
   usleep(100000); /* the case's commands have reached the program's context */
   uint64_t start = now_ms();
   round_trip(other, 2 * SLOW_MS);
   const unsigned existing = now_ms() - start;
   start = now_ms();
   const uint32_t ctx = next_ctx++, res = next_res++;
   create_context(ctx);
   void *map = create_memory(ctx, res);
   round_trip(ctx, 2 * SLOW_MS);
   const unsigned created = now_ms() - start;
   const bool ok = existing < LIMIT_MS && created < LIMIT_MS;
   CHECK(!ok || atomic_load(slow_calls_running) == 1);
   printf("%-8s %s: another context answered after %u ms, a new one after %u ms\n", name,
          ok ? "ok" : "FAIL", existing, created);
   failures += !ok;
   munmap(map, MAP_SIZE);
   api.ctx_destroy(ctx);
   api.resource_unref(res);
}

static void end_program(struct program *p)
{
   api.ctx_destroy(p->ctx);
   munmap(p->map, MAP_SIZE);
   api.resource_unref(p->res);
   while (atomic_load(slow_calls_running))
      usleep(1000);
   usleep(50000);
}

int main(int argc, char **argv)
{
   CHECK(argc == 3 && argv[2][0] == '/');
   setvbuf(stdout, NULL, _IOLBF, 0);
   setenv("VKR_VULKAN_DRIVER", argv[2], 1);
   void *driver = dlopen(argv[2], RTLD_NOW), *lib = dlopen(argv[1], RTLD_NOW);
   if (!driver || !lib) {
      fprintf(stderr, "%s\n", dlerror());
      return 1;
   }
   slow_calls_running = dlsym(driver, "slow_calls_running");
   CHECK(slow_calls_running);
#define LOAD(field, name) CHECK((*(void **)&api.field = dlsym(lib, name)))
   LOAD(init, "virgl_renderer_init");
   LOAD(cleanup, "virgl_renderer_cleanup");
   LOAD(ctx_create, "virgl_renderer_context_create_with_flags");
   LOAD(ctx_destroy, "virgl_renderer_context_destroy");
   LOAD(ctx_create_fence, "virgl_renderer_context_create_fence");
   LOAD(create_blob, "virgl_renderer_resource_create_blob");
   LOAD(export_blob, "virgl_renderer_resource_export_blob");
   LOAD(detach_resource, "virgl_renderer_ctx_detach_resource");
   LOAD(resource_unref, "virgl_renderer_resource_unref");
   LOAD(submit_cmd, "virgl_renderer_submit_cmd");

   struct virgl_renderer_callbacks cbs = {
      .version = 3,
      .write_fence = write_fence,
      .write_context_fence = write_context_fence,
   };
   CHECK(!api.init(&cbs, VIRGL_RENDERER_VENUS | VIRGL_RENDERER_NO_VIRGL |
                         VIRGL_RENDERER_RENDER_SERVER | VIRGL_RENDERER_THREAD_SYNC |
                         VIRGL_RENDERER_ASYNC_FENCE_CB, &cbs));
   const uint32_t other = next_ctx++;
   create_context(other);
   CHECK(round_trip(other, LIMIT_MS));

   struct program p;
   start_program(&p);
   api.detach_resource((int)p.ctx, (int)p.res);
   api.ctx_destroy(p.ctx);
   check_others("exit", other);
   munmap(p.map, MAP_SIZE);
   api.resource_unref(p.res);
   while (atomic_load(slow_calls_running))
      usleep(1000);

   start_program(&p);
   struct commands c = { .count = 0 };
   u32(&c, CMD_DESTROY_RING);
   u32(&c, 0);
   u64(&c, p.ring);
   submit(p.ctx, &c);
   check_others("destroy", other);
   if (!round_trip(p.ctx, LIMIT_MS)) {
      printf("destroy  FAIL: the program's own context waits for the ring\n");
      failures++;
   }
   end_program(&p);

   start_program(&p);
   c.count = 0;
   u32(&c, CMD_WAIT_RING_SEQNO);
   u32(&c, 0);
   u64(&c, p.ring);
   u64(&c, p.tail);
   submit(p.ctx, &c);
   check_others("wait", other);
   CHECK(round_trip(p.ctx, 2 * SLOW_MS));
   CHECK(!atomic_load(slow_calls_running));
   end_program(&p);

   api.ctx_destroy(other);
   api.cleanup(&cbs);
   puts(failures ? "FAIL" : "PASS");
   return failures != 0;
}
#endif
