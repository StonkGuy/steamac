// Concurrency / ASan regression test for vkr_resource refcounting (patch 0025).
//
// Drives the public virglrenderer API with an active Venus ring thread so
// vkr_dispatch_vkGetMemoryResourcePropertiesMESA, vkr_device_memory_allocate,
// vkr_dispatch_vkAllocateMemory's failure log, and vkExecuteCommandStreamsMESA
// (vkr_cs_decoder_set_resource_stream) run concurrently with
// virgl_renderer_ctx_detach_resource / virgl_renderer_resource_unref.
//
// Build (ASan):
//   clang -std=c11 -Wall -Wextra -Werror -fsanitize=address \
//     -Iwork/out/host/include -Wl,-rpath,work/out/host/lib \
//     host/virglrenderer/test/resource-import-race.c -o resource-import-race
// Run:
//   ./resource-import-race [path/to/libvirglrenderer.1.dylib]
#define _POSIX_C_SOURCE 200809L

#include <assert.h>
#include <dlfcn.h>
#include <errno.h>
#include <inttypes.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>
#include <virgl/virglrenderer.h>

#define VIRGL_RENDERER_CAPSET_VENUS 4

/* Venus protocol command and structure constants (venus-protocol 1.1.3). */
enum {
   CMD_VK_CREATE_INSTANCE = 0,
   CMD_VK_ENUMERATE_PHYSICAL_DEVICES = 2,
   CMD_VK_CREATE_DEVICE = 11,
   CMD_VK_ALLOCATE_MEMORY = 21,
   CMD_VK_FREE_MEMORY = 22,
   CMD_VK_SET_REPLY_COMMAND_STREAM_MESA = 178,
   CMD_VK_SEEK_REPLY_COMMAND_STREAM_MESA = 179,
   CMD_VK_EXECUTE_COMMAND_STREAMS_MESA = 180,
   CMD_VK_CREATE_RING_MESA = 188,
   CMD_VK_DESTROY_RING_MESA = 189,
   CMD_VK_NOTIFY_RING_MESA = 190,
   CMD_VK_GET_MEMORY_RESOURCE_PROPERTIES_MESA = 192,
};

enum {
   CMD_FLAG_GENERATE_REPLY = 1u << 0,
};

enum {
   STYPE_INSTANCE_CREATE_INFO = 1,
   STYPE_DEVICE_QUEUE_CREATE_INFO = 2,
   STYPE_DEVICE_CREATE_INFO = 3,
   STYPE_MEMORY_ALLOCATE_INFO = 5,
   STYPE_RING_CREATE_INFO_MESA = 1000384000,
   STYPE_MEMORY_RESOURCE_PROPERTIES_MESA = 1000384001,
   STYPE_IMPORT_MEMORY_RESOURCE_INFO_MESA = 1000384002,
   STYPE_MEMORY_RESOURCE_ALLOCATION_SIZE_PROPERTIES_MESA = 1000384003,
};

enum {
   RING_STATUS_IDLE = 1u << 0,
   RING_STATUS_FATAL = 1u << 1,
};

struct virgl_api {
   int (*init)(void *cookie, int flags, struct virgl_renderer_callbacks *cbs);
   void (*cleanup)(void *cookie);
   void (*set_log_cb)(virgl_log_callback_type cb, void *user_data,
                      virgl_free_data_callback_type free_cb);
   int (*ctx_create)(uint32_t ctx_id, uint32_t ctx_flags,
                     uint32_t nlen, const char *name);
   void (*ctx_destroy)(uint32_t ctx_id);
   int (*ctx_create_fence)(uint32_t ctx_id, uint32_t flags,
                           uint32_t ring_idx, uint64_t fence_id);
   int (*create_blob)(const struct virgl_renderer_resource_create_blob_args *args);
   int (*export_blob)(uint32_t res_handle, uint32_t *fd_type, int *fd);
   void (*detach_resource)(int ctx_id, int res_handle);
   void (*resource_unref)(uint32_t res_handle);
   int (*submit_cmd)(void *buffer, int ctx_id, int ndw);
};

static struct virgl_api api;
static atomic_uint bad_log_count;
static atomic_bool expect_too_small;
static atomic_uint_fast64_t retired_fence_id;
static uint64_t next_fence_id = 1;

static void load_sym(void *lib, const char *name, void *dst)
{
   void *sym = dlsym(lib, name);
   if (!sym) {
      fprintf(stderr, "dlsym(%s): %s\n", name, dlerror());
      exit(1);
   }
   memcpy(dst, &sym, sizeof(sym));
}

static void load_virgl(const char *path)
{
   void *lib = dlopen(path, RTLD_NOW);
   if (!lib) {
      fprintf(stderr, "dlopen(%s): %s\n", path, dlerror());
      exit(1);
   }
   load_sym(lib, "virgl_renderer_init", &api.init);
   load_sym(lib, "virgl_renderer_cleanup", &api.cleanup);
   load_sym(lib, "virgl_set_log_callback", &api.set_log_cb);
   load_sym(lib, "virgl_renderer_context_create_with_flags", &api.ctx_create);
   load_sym(lib, "virgl_renderer_context_destroy", &api.ctx_destroy);
   load_sym(lib, "virgl_renderer_context_create_fence", &api.ctx_create_fence);
   load_sym(lib, "virgl_renderer_resource_create_blob", &api.create_blob);
   load_sym(lib, "virgl_renderer_resource_export_blob", &api.export_blob);
   load_sym(lib, "virgl_renderer_ctx_detach_resource", &api.detach_resource);
   load_sym(lib, "virgl_renderer_resource_unref", &api.resource_unref);
   load_sym(lib, "virgl_renderer_submit_cmd", &api.submit_cmd);
}

static void write_fence(void *cookie, uint32_t fence)
{
   (void)cookie;
   (void)fence;
}

static void write_context_fence(void *cookie, uint32_t ctx_id,
                                uint32_t ring_idx, uint64_t fence_id)
{
   (void)cookie;
   (void)ctx_id;
   if (ring_idx == 0) {
      uint64_t cur = atomic_load_explicit(&retired_fence_id, memory_order_relaxed);
      while (fence_id > cur &&
             !atomic_compare_exchange_weak_explicit(&retired_fence_id, &cur, fence_id,
                                                    memory_order_release,
                                                    memory_order_relaxed)) {
      }
   }
}

static void log_cb(enum virgl_log_level_flags level, const char *msg, void *data)
{
   (void)level;
   (void)data;
   /* On a freed vkr_resource, fd_type can hold poisoned/freed garbage values.
    * Internal VIRGL_RESOURCE_FD_SHM == 2 (not the exported blob fd_type 3). */
   if (strstr(msg, "fd_type ") &&
       !strstr(msg, "fd_type 2)") &&
       !strstr(msg, "fd_type -1)")) {
      fprintf(stderr, "unexpected fd_type log: %s", msg);
      atomic_fetch_add_explicit(&bad_log_count, 1, memory_order_relaxed);
   }
   /* Closing res->shm_fd or unmapping res->u.data under a live import produces EBADF/(-1 bytes). */
   if (strstr(msg, "Bad file descriptor") ||
       (!atomic_load_explicit(&expect_too_small, memory_order_acquire) &&
        strstr(msg, "is too small to import")) ||
       strstr(msg, "has no fd to import") ||
       strstr(msg, "cannot be imported as host memory")) {
      fprintf(stderr, "resource freed mid-import: %s", msg);
      atomic_fetch_add_explicit(&bad_log_count, 1, memory_order_relaxed);
   }
}

/* Wire stream writer: Venus scalars are 4-byte aligned, including 64-bit values. */
struct wire_buf {
   uint8_t data[16384];
   size_t len;
};

static void wb_reset(struct wire_buf *b)
{
   b->len = 0;
}

static void wb_u32(struct wire_buf *b, uint32_t v)
{
   assert(b->len + 4 <= sizeof(b->data));
   memcpy(b->data + b->len, &v, 4);
   b->len += 4;
}

static void wb_i32(struct wire_buf *b, int32_t v)
{
   wb_u32(b, (uint32_t)v);
}

static void wb_u64(struct wire_buf *b, uint64_t v)
{
   assert(b->len + 8 <= sizeof(b->data));
   memcpy(b->data + b->len, &v, 8);
   b->len += 8;
}

static void wb_f32(struct wire_buf *b, float v)
{
   uint32_t bits;
   memcpy(&bits, &v, 4);
   wb_u32(b, bits);
}

static void wb_hdr(struct wire_buf *b, uint32_t type, uint32_t flags)
{
   wb_u32(b, type);
   wb_u32(b, flags);
}

static void enc_set_reply(struct wire_buf *b, uint32_t res_id, uint64_t size)
{
   wb_hdr(b, CMD_VK_SET_REPLY_COMMAND_STREAM_MESA, CMD_FLAG_GENERATE_REPLY);
   wb_u64(b, 1); /* pStream */
   wb_u32(b, res_id);
   wb_u64(b, 0);
   wb_u64(b, size);
}

static void enc_seek_reply(struct wire_buf *b, uint64_t pos)
{
   wb_hdr(b, CMD_VK_SEEK_REPLY_COMMAND_STREAM_MESA, 0);
   wb_u64(b, pos);
}

static void enc_execute_command_streams(struct wire_buf *b, uint32_t res_id,
                                        uint64_t offset, uint64_t size)
{
   wb_hdr(b, CMD_VK_EXECUTE_COMMAND_STREAMS_MESA, 0);
   wb_u32(b, 1); /* streamCount */
   wb_u64(b, 1); /* pStreams array size */
   wb_u32(b, res_id);
   wb_u64(b, offset);
   wb_u64(b, size);
   wb_u64(b, 0); /* pReplyPositions = NULL */
   wb_u32(b, 0); /* dependencyCount */
   wb_u64(b, 0); /* pDependencies = NULL */
   wb_u32(b, 0); /* flags */
}

static void enc_create_instance(struct wire_buf *b, uint64_t inst_id)
{
   wb_hdr(b, CMD_VK_CREATE_INSTANCE, CMD_FLAG_GENERATE_REPLY);
   wb_u64(b, 1); /* pCreateInfo */
   wb_i32(b, STYPE_INSTANCE_CREATE_INFO);
   wb_u64(b, 0); /* pNext */
   wb_u32(b, 0); /* flags */
   wb_u64(b, 0); /* pApplicationInfo */
   wb_u32(b, 0); /* enabledLayerCount */
   wb_u64(b, 0); /* ppEnabledLayerNames */
   wb_u32(b, 0); /* enabledExtensionCount */
   wb_u64(b, 0); /* ppEnabledExtensionNames */
   wb_u64(b, 0); /* pAllocator */
   wb_u64(b, 1); /* pInstance */
   wb_u64(b, inst_id);
}

static void enc_enum_phys_dev(struct wire_buf *b, uint64_t inst_id, uint64_t phys_id)
{
   wb_hdr(b, CMD_VK_ENUMERATE_PHYSICAL_DEVICES, CMD_FLAG_GENERATE_REPLY);
   wb_u64(b, inst_id);
   wb_u64(b, 1); /* pPhysicalDeviceCount */
   wb_u32(b, 1); /* *pPhysicalDeviceCount */
   wb_u64(b, 1); /* pPhysicalDevices array size */
   wb_u64(b, phys_id);
}

static void enc_create_device(struct wire_buf *b, uint64_t phys_id, uint64_t dev_id)
{
   wb_hdr(b, CMD_VK_CREATE_DEVICE, CMD_FLAG_GENERATE_REPLY);
   wb_u64(b, phys_id);
   wb_u64(b, 1); /* pCreateInfo */
   wb_i32(b, STYPE_DEVICE_CREATE_INFO);
   wb_u64(b, 0); /* pNext */
   wb_u32(b, 0); /* flags */
   wb_u32(b, 1); /* queueCreateInfoCount */
   wb_u64(b, 1); /* pQueueCreateInfos array size */
   wb_i32(b, STYPE_DEVICE_QUEUE_CREATE_INFO);
   wb_u64(b, 0); /* pNext */
   wb_u32(b, 0); /* flags */
   wb_u32(b, 0); /* queueFamilyIndex */
   wb_u32(b, 1); /* queueCount */
   wb_u64(b, 1); /* pQueuePriorities array size */
   wb_f32(b, 1.0f);
   wb_u32(b, 0); /* enabledLayerCount */
   wb_u64(b, 0); /* ppEnabledLayerNames */
   wb_u32(b, 0); /* enabledExtensionCount */
   wb_u64(b, 0); /* ppEnabledExtensionNames */
   wb_u64(b, 0); /* pEnabledFeatures */
   wb_u64(b, 0); /* pAllocator */
   wb_u64(b, 1); /* pDevice */
   wb_u64(b, dev_id);
}

static void enc_create_ring(struct wire_buf *b, uint64_t ring_id, uint32_t res_id,
                            uint64_t res_size, uint64_t buf_offset, uint64_t buf_size)
{
   wb_hdr(b, CMD_VK_CREATE_RING_MESA, CMD_FLAG_GENERATE_REPLY);
   wb_u64(b, ring_id);
   wb_u64(b, 1); /* pCreateInfo */
   wb_i32(b, STYPE_RING_CREATE_INFO_MESA);
   wb_u64(b, 0); /* pNext */
   wb_u32(b, 0); /* flags */
   wb_u32(b, res_id);
   wb_u64(b, 0);        /* offset */
   wb_u64(b, res_size); /* size */
   wb_u64(b, 5000000);  /* idleTimeout = 5 ms */
   wb_u64(b, 0);        /* headOffset */
   wb_u64(b, 4);        /* tailOffset */
   wb_u64(b, 8);        /* statusOffset */
   wb_u64(b, buf_offset);
   wb_u64(b, buf_size);
   wb_u64(b, 12); /* extraOffset */
   wb_u64(b, 4);  /* extraSize */
}

static void enc_destroy_ring(struct wire_buf *b, uint64_t ring_id)
{
   wb_hdr(b, CMD_VK_DESTROY_RING_MESA, CMD_FLAG_GENERATE_REPLY);
   wb_u64(b, ring_id);
}

static void enc_notify_ring(struct wire_buf *b, uint64_t ring_id, uint32_t seqno)
{
   wb_hdr(b, CMD_VK_NOTIFY_RING_MESA, 0);
   wb_u64(b, ring_id);
   wb_u32(b, seqno);
   wb_u32(b, 0);
}

static void enc_get_mem_res_props(struct wire_buf *b, uint64_t dev_id, uint32_t res_id,
                                  uint32_t flags)
{
   wb_hdr(b, CMD_VK_GET_MEMORY_RESOURCE_PROPERTIES_MESA, flags);
   wb_u64(b, dev_id);
   wb_u32(b, res_id);
   wb_u64(b, 1); /* pMemoryResourceProperties */
   wb_i32(b, STYPE_MEMORY_RESOURCE_PROPERTIES_MESA);
   wb_u64(b, 1); /* pNext -> allocationSize properties */
   wb_i32(b, STYPE_MEMORY_RESOURCE_ALLOCATION_SIZE_PROPERTIES_MESA);
   wb_u64(b, 0); /* pNext */
}

static void enc_alloc_mem_resource(struct wire_buf *b, uint64_t dev_id, uint32_t res_id,
                                   uint64_t alloc_size, uint64_t mem_id, uint32_t flags)
{
   wb_hdr(b, CMD_VK_ALLOCATE_MEMORY, flags);
   wb_u64(b, dev_id);
   wb_u64(b, 1); /* pAllocateInfo */
   wb_i32(b, STYPE_MEMORY_ALLOCATE_INFO);
   wb_u64(b, 1); /* pNext */
   wb_i32(b, STYPE_IMPORT_MEMORY_RESOURCE_INFO_MESA);
   wb_u64(b, 0); /* pNext */
   wb_u32(b, res_id);
   wb_u64(b, alloc_size);
   wb_u32(b, 0); /* memoryTypeIndex */
   wb_u64(b, 0); /* pAllocator */
   wb_u64(b, 1); /* pMemory */
   wb_u64(b, mem_id);
}

static void enc_free_mem(struct wire_buf *b, uint64_t dev_id, uint64_t mem_id)
{
   wb_hdr(b, CMD_VK_FREE_MEMORY, 0);
   wb_u64(b, dev_id);
   wb_u64(b, mem_id);
   wb_u64(b, 0); /* pAllocator */
}

static uint64_t now_ns(void)
{
   struct timespec ts;
   clock_gettime(CLOCK_MONOTONIC, &ts);
   return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static void sleep_us(unsigned us)
{
   struct timespec ts = { .tv_sec = 0, .tv_nsec = (long)us * 1000L };
   nanosleep(&ts, NULL);
}

static void raise_nofile_limit(void)
{
   struct rlimit rl;
   if (getrlimit(RLIMIT_NOFILE, &rl) != 0)
      return;
   const rlim_t target = (rl.rlim_max == RLIM_INFINITY || rl.rlim_max > 8192)
                            ? 8192
                            : rl.rlim_max;
   if (target > rl.rlim_cur) {
      rl.rlim_cur = target;
      setrlimit(RLIMIT_NOFILE, &rl);
   }
}

static void *create_and_map_blob(uint32_t ctx_id, uint32_t res_id, size_t size)
{
   struct virgl_renderer_resource_create_blob_args blob = {
      .res_handle = res_id,
      .ctx_id = ctx_id,
      .blob_mem = VIRGL_RENDERER_BLOB_MEM_HOST3D,
      .blob_flags = VIRGL_RENDERER_BLOB_FLAG_USE_MAPPABLE,
      .size = size,
   };
   int ret = api.create_blob(&blob);
   if (ret != 0) {
      fprintf(stderr, "create_blob(ctx=%u, res=%u) failed: ret=%d (errno=%d: %s)\n",
              ctx_id, res_id, ret, errno, strerror(errno));
      exit(1);
   }
   uint32_t fd_type = 0;
   int fd = -1;
   if (api.export_blob(res_id, &fd_type, &fd) != 0 || fd_type != VIRGL_RENDERER_BLOB_FD_TYPE_SHM ||
       fd < 0) {
      fprintf(stderr, "export_blob(res=%u) failed\n", res_id);
      exit(1);
   }
   void *ptr = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
   close(fd);
   if (ptr == MAP_FAILED) {
      perror("mmap");
      exit(1);
   }
   memset(ptr, 0, size);
   return ptr;
}

static void submit_and_wait_reply(uint32_t ctx_id, struct wire_buf *b,
                                  uint8_t *reply_map, uint32_t expected_cmd)
{
   uint32_t *reply_cmd = (uint32_t *)reply_map;
   *reply_cmd = 0xffffffffu;
   if (api.submit_cmd(b->data, (int)ctx_id, (int)(b->len / 4)) != 0) {
      fprintf(stderr, "submit_cmd failed for cmd %u\n", expected_cmd);
      exit(1);
   }

   /* Synchronize via a CPU-timeline context fence before reading reply fields so
    * polling cannot observe the command header before the payload is written. */
   const uint64_t fence_id = next_fence_id++;
   if (api.ctx_create_fence(ctx_id, 0, 0, fence_id) != 0) {
      fprintf(stderr, "ctx_create_fence failed for cmd %u\n", expected_cmd);
      exit(1);
   }

   uint64_t deadline = now_ns() + 5000000000ULL;
   while (atomic_load_explicit(&retired_fence_id, memory_order_acquire) < fence_id) {
      if (now_ns() > deadline) {
         fprintf(stderr, "timeout waiting for fence %" PRIu64 " (cmd %u)\n",
                 fence_id, expected_cmd);
         exit(1);
      }
      sleep_us(50);
   }

   if (*reply_cmd != expected_cmd) {
      fprintf(stderr, "unexpected reply cmd %u (expected %u)\n", *reply_cmd, expected_cmd);
      exit(1);
   }
}

struct race_ctx {
   uint32_t ctx_id;
   uint32_t reply_res;
   uint32_t ring_res;
   uint32_t canary_res;
   uint8_t *reply_map;
   uint8_t *ring_map;
   uint8_t *canary_map;
   size_t map_size;
   uint64_t inst_id;
   uint64_t phys_id;
   uint64_t dev_id;
   uint64_t ring_id;
   volatile atomic_uint *head;
   volatile atomic_uint *tail;
   volatile atomic_uint *status;
   uint8_t *ring_buf;
   uint32_t ring_buf_size;
   uint32_t ring_cur;
};

static uint32_t next_ctx_id = 1;
static uint32_t next_res_id = 100;
static uint64_t next_obj_id = 1000;

static void race_ctx_init(struct race_ctx *rc)
{
   memset(rc, 0, sizeof(*rc));
   rc->ctx_id = next_ctx_id++;
   rc->reply_res = next_res_id++;
   rc->ring_res = next_res_id++;
   rc->canary_res = next_res_id++;
   rc->map_size = 65536;
   rc->ring_buf_size = 32768;
   rc->inst_id = next_obj_id++;
   rc->phys_id = next_obj_id++;
   rc->dev_id = next_obj_id++;
   rc->ring_id = next_obj_id++;

   char name[32];
   snprintf(name, sizeof(name), "race-%u", rc->ctx_id);
   if (api.ctx_create(rc->ctx_id, VIRGL_RENDERER_CAPSET_VENUS, (uint32_t)strlen(name), name) != 0) {
      fprintf(stderr, "ctx_create(%u) failed\n", rc->ctx_id);
      exit(1);
   }

   rc->reply_map = create_and_map_blob(rc->ctx_id, rc->reply_res, rc->map_size);
   rc->ring_map = create_and_map_blob(rc->ctx_id, rc->ring_res, rc->map_size);
   rc->canary_map = create_and_map_blob(rc->ctx_id, rc->canary_res, 16384);
   rc->head = (volatile atomic_uint *)(rc->ring_map + 0);
   rc->tail = (volatile atomic_uint *)(rc->ring_map + 4);
   rc->status = (volatile atomic_uint *)(rc->ring_map + 8);
   rc->ring_buf = rc->ring_map + 4096;

   struct wire_buf b;
   wb_reset(&b);
   enc_set_reply(&b, rc->reply_res, rc->map_size);
   submit_and_wait_reply(rc->ctx_id, &b, rc->reply_map, CMD_VK_SET_REPLY_COMMAND_STREAM_MESA);

   wb_reset(&b);
   enc_seek_reply(&b, 0);
   enc_create_instance(&b, rc->inst_id);
   submit_and_wait_reply(rc->ctx_id, &b, rc->reply_map, CMD_VK_CREATE_INSTANCE);
   int32_t ret = 0;
   memcpy(&ret, rc->reply_map + 4, 4);
   if (ret != 0) {
      fprintf(stderr, "vkCreateInstance failed: %d\n", ret);
      exit(1);
   }

   wb_reset(&b);
   enc_seek_reply(&b, 0);
   enc_enum_phys_dev(&b, rc->inst_id, rc->phys_id);
   submit_and_wait_reply(rc->ctx_id, &b, rc->reply_map, CMD_VK_ENUMERATE_PHYSICAL_DEVICES);
   memcpy(&ret, rc->reply_map + 4, 4);
   if (ret != 0 && ret != 5 /* VK_INCOMPLETE */) {
      fprintf(stderr, "vkEnumeratePhysicalDevices failed: %d\n", ret);
      exit(1);
   }

   wb_reset(&b);
   enc_seek_reply(&b, 0);
   enc_create_device(&b, rc->phys_id, rc->dev_id);
   submit_and_wait_reply(rc->ctx_id, &b, rc->reply_map, CMD_VK_CREATE_DEVICE);
   memcpy(&ret, rc->reply_map + 4, 4);
   if (ret != 0) {
      fprintf(stderr, "vkCreateDevice failed: %d\n", ret);
      exit(1);
   }

   wb_reset(&b);
   enc_seek_reply(&b, 0);
   enc_create_ring(&b, rc->ring_id, rc->ring_res, rc->map_size, 4096, rc->ring_buf_size);
   submit_and_wait_reply(rc->ctx_id, &b, rc->reply_map, CMD_VK_CREATE_RING_MESA);
}

static void race_ctx_destroy(struct race_ctx *rc)
{
   if (!(atomic_load_explicit(rc->status, memory_order_acquire) & RING_STATUS_FATAL)) {
      struct wire_buf b;
      wb_reset(&b);
      enc_seek_reply(&b, 0);
      enc_destroy_ring(&b, rc->ring_id);
      submit_and_wait_reply(rc->ctx_id, &b, rc->reply_map, CMD_VK_DESTROY_RING_MESA);
   }
   api.ctx_destroy(rc->ctx_id);
   munmap(rc->canary_map, 16384);
   munmap(rc->ring_map, rc->map_size);
   munmap(rc->reply_map, rc->map_size);
   api.resource_unref(rc->canary_res);
   api.resource_unref(rc->ring_res);
   api.resource_unref(rc->reply_res);
   if ((rc->ctx_id % 8) == 0)
      sleep_us(5000);
}

static void ring_push_and_notify(struct race_ctx *rc, const struct wire_buf *b)
{
   assert(b->len <= rc->ring_buf_size);
   uint32_t mask = rc->ring_buf_size - 1;
   uint32_t offset = rc->ring_cur & mask;
   if (offset + b->len <= rc->ring_buf_size) {
      memcpy(rc->ring_buf + offset, b->data, b->len);
   } else {
      size_t first = rc->ring_buf_size - offset;
      memcpy(rc->ring_buf + offset, b->data, first);
      memcpy(rc->ring_buf, b->data + first, b->len - first);
   }
   rc->ring_cur += (uint32_t)b->len;
   atomic_store_explicit(rc->tail, rc->ring_cur, memory_order_seq_cst);

   if (atomic_load_explicit(rc->status, memory_order_seq_cst) & RING_STATUS_IDLE) {
      struct wire_buf notify;
      wb_reset(&notify);
      enc_notify_ring(&notify, rc->ring_id, rc->ring_cur);
      api.submit_cmd(notify.data, (int)rc->ctx_id, (int)(notify.len / 4));
   }
}

static bool ring_wait_until(struct race_ctx *rc, uint32_t target_head, uint64_t timeout_ns)
{
   uint64_t deadline = now_ns() + timeout_ns;
   uint64_t next_notify = 0;
   while (now_ns() < deadline) {
      uint32_t h = atomic_load_explicit(rc->head, memory_order_acquire);
      uint32_t s = atomic_load_explicit(rc->status, memory_order_seq_cst);
      if ((s & RING_STATUS_FATAL) || (int32_t)(h - target_head) >= 0)
         return true;
      if ((s & RING_STATUS_IDLE) && (int32_t)(rc->ring_cur - h) > 0) {
         uint64_t t = now_ns();
         if (t >= next_notify) {
            struct wire_buf notify;
            wb_reset(&notify);
            enc_notify_ring(&notify, rc->ring_id, rc->ring_cur);
            api.submit_cmd(notify.data, (int)rc->ctx_id, (int)(notify.len / 4));
            next_notify = t + 1000000ULL;
         }
      }
   }
   return false;
}

static void run_control_sanity(struct race_ctx *rc)
{
   uint32_t res_id = next_res_id++;
   void *map = create_and_map_blob(rc->ctx_id, res_id, 65536);

   struct wire_buf b;
   wb_reset(&b);
   enc_seek_reply(&b, 0);
   enc_get_mem_res_props(&b, rc->dev_id, res_id, CMD_FLAG_GENERATE_REPLY);
   submit_and_wait_reply(rc->ctx_id, &b, rc->reply_map,
                         CMD_VK_GET_MEMORY_RESOURCE_PROPERTIES_MESA);
   int32_t ret = -1;
   uint32_t type_bits = 0;
   uint64_t alloc_size = 0;
   memcpy(&ret, rc->reply_map + 4, 4);
   /* Reply layout: u32 cmd, i32 ret, u64 ptr, i32 sType, u64 pNext_ptr, i32 sType2,
    * u64 pNext2_ptr, u64 allocationSize, u32 memoryTypeBits. */
   memcpy(&alloc_size, rc->reply_map + 40, 8);
   memcpy(&type_bits, rc->reply_map + 48, 4);
   if (ret != 0 || type_bits == 0 || alloc_size != 65536) {
      fprintf(stderr, "control get_mem_res_props failed: ret=%d bits=0x%x size=%" PRIu64 "\n",
              ret, type_bits, alloc_size);
      exit(1);
   }

   uint64_t mem_id = next_obj_id++;
   wb_reset(&b);
   enc_seek_reply(&b, 0);
   enc_alloc_mem_resource(&b, rc->dev_id, res_id, 65536, mem_id, CMD_FLAG_GENERATE_REPLY);
   submit_and_wait_reply(rc->ctx_id, &b, rc->reply_map, CMD_VK_ALLOCATE_MEMORY);
   memcpy(&ret, rc->reply_map + 4, 4);
   if (ret != 0) {
      fprintf(stderr, "control vkAllocateMemory resource import failed: ret=%d\n", ret);
      exit(1);
   }

   wb_reset(&b);
   enc_free_mem(&b, rc->dev_id, mem_id);
   if (api.submit_cmd(b.data, (int)rc->ctx_id, (int)(b.len / 4)) != 0) {
      fprintf(stderr, "control vkFreeMemory submit failed\n");
      exit(1);
   }

   munmap(map, 65536);
   api.detach_resource((int)rc->ctx_id, (int)res_id);
   api.resource_unref(res_id);
   printf("control sanity: PASS (type_bits=0x%x size=%" PRIu64 ")\n", type_bits, alloc_size);
}

enum race_kind {
   RACE_PROPS = 0,
   RACE_ALLOC_OK = 1,
   RACE_ALLOC_FAIL_LOG = 2,
   RACE_EXEC_STREAM = 3,
};

static void run_race_scenario(enum race_kind kind, const char *label, int iterations)
{
   struct race_ctx rc;
   race_ctx_init(&rc);

   atomic_store_explicit(&expect_too_small, kind == RACE_ALLOC_FAIL_LOG, memory_order_release);

   int fatal_count = 0;
   int completed_count = 0;
   int drained_allocs = 0;
   int canary_pad = 16;

   for (int iter = 0; iter < iterations; iter++) {
      if ((atomic_load_explicit(rc.status, memory_order_acquire) & RING_STATUS_FATAL) ||
          drained_allocs >= 32) {
         race_ctx_destroy(&rc);
         race_ctx_init(&rc);
         drained_allocs = 0;
      }

      uint32_t victim_res = next_res_id++;
      const size_t victim_size = 4096;
      void *map = create_and_map_blob(rc.ctx_id, victim_res, victim_size);

      uint64_t exec_stream_bytes = 0;
      if (kind == RACE_EXEC_STREAM) {
         struct wire_buf nested;
         wb_reset(&nested);
         enc_get_mem_res_props(&nested, rc.dev_id, rc.canary_res, 0);
         memcpy(map, nested.data, nested.len);
         exec_stream_bytes = (uint64_t)nested.len;
         atomic_thread_fence(memory_order_release);
      }

      struct wire_buf canary_single;
      wb_reset(&canary_single);
      enc_get_mem_res_props(&canary_single, rc.dev_id, rc.canary_res, 0);
      const uint32_t canary_bytes = (uint32_t)canary_single.len;

      const int vbatch = (kind == RACE_PROPS || kind == RACE_EXEC_STREAM) ? 4 : 1;
      uint64_t mem_id = 0;

      /* Pad with canary queries and track detach arrival time adaptively so
       * detach_resource repeatedly lands inside the unpinned victim dispatch. */
      struct wire_buf burst;
      wb_reset(&burst);
      for (int j = 0; j < canary_pad; j++)
         enc_get_mem_res_props(&burst, rc.dev_id, rc.canary_res, 0);
      for (int j = 0; j < vbatch; j++) {
         if (kind == RACE_PROPS) {
            enc_get_mem_res_props(&burst, rc.dev_id, victim_res, 0);
         } else if (kind == RACE_ALLOC_OK) {
            mem_id = next_obj_id++;
            enc_alloc_mem_resource(&burst, rc.dev_id, victim_res, victim_size, mem_id, 0);
         } else if (kind == RACE_ALLOC_FAIL_LOG) {
            enc_alloc_mem_resource(&burst, rc.dev_id, victim_res, 131072, next_obj_id++, 0);
         } else {
            enc_execute_command_streams(&burst, victim_res, 0, exec_stream_bytes);
         }
      }

      uint32_t start_head = rc.ring_cur;
      uint32_t wake_target = canary_pad > 0 ? start_head + canary_bytes : start_head;
      uint32_t end_tail = start_head + (uint32_t)burst.len;
      ring_push_and_notify(&rc, &burst);

      if (canary_pad > 0 && !ring_wait_until(&rc, wake_target, 5000000000ULL)) {
         fprintf(stderr, "%s iter %d: timeout waiting for ring start (head=%u wake=%u tail=%u status=0x%x)\n",
                 label, iter,
                 atomic_load_explicit(rc.head, memory_order_relaxed),
                 wake_target,
                 atomic_load_explicit(rc.tail, memory_order_relaxed),
                 atomic_load_explicit(rc.status, memory_order_relaxed));
         exit(1);
      }

      /* Concurrently detach and unref while the ring thread advances toward victim. */
      api.detach_resource((int)rc.ctx_id, (int)victim_res);
      api.resource_unref(victim_res);
      munmap(map, victim_size);

      if (!ring_wait_until(&rc, end_tail, 5000000000ULL)) {
         fprintf(stderr, "%s iter %d: timeout waiting for ring drain\n", label, iter);
         exit(1);
      }

      if (atomic_load_explicit(rc.status, memory_order_acquire) & RING_STATUS_FATAL) {
         fatal_count++;
         if (canary_pad >= 2)
            canary_pad -= 2;
         else
            canary_pad = 0;
      } else {
         completed_count++;
         if (canary_pad < 200)
            canary_pad += 2;
         if (kind == RACE_ALLOC_OK) {
            struct wire_buf free_buf;
            wb_reset(&free_buf);
            enc_free_mem(&free_buf, rc.dev_id, mem_id);
            uint32_t free_tail = rc.ring_cur + (uint32_t)free_buf.len;
            ring_push_and_notify(&rc, &free_buf);
            if (!ring_wait_until(&rc, free_tail, 5000000000ULL)) {
               fprintf(stderr, "%s iter %d: timeout waiting for vkFreeMemory\n", label, iter);
               exit(1);
            }
            drained_allocs++;
         }
      }
   }

   race_ctx_destroy(&rc);
   printf("%s: PASS (%d iters: %d mid-burst detach, %d drained)\n",
          label, iterations, fatal_count, completed_count);
}

int main(int argc, char **argv)
{
   setenv("MVK_CONFIG_LOG_LEVEL", "1", 0);
   raise_nofile_limit();

   const char *lib_path = argc > 1 ? argv[1] : "@rpath/libvirglrenderer.1.dylib";
   load_virgl(lib_path);

   api.set_log_cb(log_cb, NULL, NULL);

   struct virgl_renderer_callbacks cbs = {
      .version = 3,
      .write_fence = write_fence,
      .write_context_fence = write_context_fence,
   };
   int flags = VIRGL_RENDERER_THREAD_SYNC | VIRGL_RENDERER_VENUS |
               VIRGL_RENDERER_NO_VIRGL | VIRGL_RENDERER_ASYNC_FENCE_CB |
               VIRGL_RENDERER_RENDER_SERVER;
   if (api.init(NULL, flags, &cbs) != 0) {
      fprintf(stderr, "virgl_renderer_init failed\n");
      return 1;
   }

   struct race_ctx sanity;
   race_ctx_init(&sanity);
   run_control_sanity(&sanity);
   race_ctx_destroy(&sanity);

   run_race_scenario(RACE_PROPS, "vkGetMemoryResourcePropertiesMESA vs detach", 400);
   run_race_scenario(RACE_ALLOC_OK, "vkAllocateMemory(import) vs detach", 400);
   run_race_scenario(RACE_ALLOC_FAIL_LOG, "vkAllocateMemory(fail log) vs detach", 200);
   run_race_scenario(RACE_EXEC_STREAM, "vkExecuteCommandStreamsMESA vs detach", 200);

   api.cleanup(NULL);

   if (atomic_load_explicit(&bad_log_count, memory_order_acquire) != 0) {
      fprintf(stderr, "detected corrupted vkr_resource fd_type in logs\n");
      return 1;
   }

   printf("resource-import-race: PASS\n");
   return 0;
}
