/* Host-only object provenance. Each exported +1 or virtual-pool retain owns one registry reference.
 * Validation and temporary retains share a lock with removing the last owner: a worker never races a
 * pool drain/release into objc_msgSend. Unknown handles are rejected before any Objective-C call.
 * The wire still uses DXMT's object handles; this is not a hostile-guest sandbox/type system. */
static int object_checks(struct wmtr_host *h) {
#ifdef WMTR_TESTING
  return h->strict_objects;
#else
  return 1;
#endif
}
/* Unlike the bounded client-handle cache, provenance must cover every live pool/+1 owner.
 * Losing an export when the table fills also loses its open-encoder bit (STEAMAC-6Z/70). */
static void objects_grow(struct wmtr_host *h) {
  uint32_t capacity = h->object_capacity * 2;
  if (capacity <= h->object_capacity) return;
  struct object_entry *entries = calloc(capacity, sizeof *entries);
  if (!entries) return; /* existing slots remain usable; a full-table encoder is ended below */
  for (uint32_t i = 0; i < h->object_capacity; i++) {
    struct object_entry *e = &h->objects[i];
    if (!e->value || e->value == UINT64_MAX) continue;
    uint32_t slot = (uint32_t)((e->value >> 4) * 0x9e3779b1u) & (capacity - 1);
    while (entries[slot].value) slot = (slot + 1) & (capacity - 1);
    entries[slot] = *e;
  }
  LOG(0, "object registry grew %u -> %u slots (%u live owners); preserving encoder teardown tracking\n",
      h->object_capacity, capacity, h->object_count);
  free(h->objects);
  h->objects = entries;
  h->object_capacity = capacity;
}
static struct object_entry *object_find(struct wmtr_host *h, uint64_t value, int insert) {
  if (insert && h->object_count >= h->object_capacity - h->object_capacity / 4) objects_grow(h);
  uint32_t start = (uint32_t)((value >> 4) * 0x9e3779b1u) & (h->object_capacity - 1);
  struct object_entry *empty = NULL;
  for (uint32_t n = 0; n < h->object_capacity; n++) {
    struct object_entry *e = &h->objects[(start + n) & (h->object_capacity - 1)];
    if (e->value == value) return e;
    if (!e->value) return insert ? (empty ? empty : e) : NULL;
    if (e->value == UINT64_MAX && !empty) empty = e;
  }
  return insert ? empty : NULL;
}
struct drop_out {
  id end_enc;
  uint64_t end_enc_cb;
  uint64_t forget_queue;
  uint64_t drop_drawable_cid;
  uint8_t was_layer;
  uint8_t dropped_last;
  uint8_t flags;
};
static void object_encoder_ended(struct wmtr_host *h, uint64_t value);
static void end_dropped_encoder(id end_enc);
static void ready_layer_clear(struct wmtr_host *h, uint64_t layer);
static void display_invalidate_layer(struct wmtr_host *h, uint64_t layer);
static void drawable_handle_delete(struct wmtr_host *h, uint64_t cid);
static int cb_qr_take(struct wmtr_host *h, uint64_t cb, id *client_out, id *serving_out);

static void object_drop_locked(struct wmtr_host *h, uint64_t obj, int pool, struct drop_out *out) {
  memset(out, 0, sizeof *out);
  if (!obj || !object_checks(h)) return;
  struct object_entry *e = object_find(h, obj, 0);
  if (pool && e && e->pool_refs) e->pool_refs--;
  if (e && e->refs && !--e->refs) {
    if (e->queue) out->forget_queue = obj;
    if (e->open_encoder) {
      out->end_enc = [(id)(uintptr_t)obj retain];
      out->end_enc_cb = e->encoder_cb;
      e->open_encoder = 0;
      e->encoder_cb = 0;
    }
    out->was_layer = e->is_layer;
    out->drop_drawable_cid = e->drawable_cid;
    out->dropped_last = 1;
    out->flags = e->flags;
    e->value = UINT64_MAX; e->encoder_cb = 0; e->cb_open_encoders = 0;
    e->is_layer = 0; e->drawable_cid = 0; e->flags = 0;
    h->object_count--;
  }
}

static void object_drop_finish(struct wmtr_host *h, uint64_t obj, const struct drop_out *out) {
  if (out->drop_drawable_cid) drawable_handle_delete(h, out->drop_drawable_cid);
  if (out->dropped_last && h->queues) {
    id qr_c = nil, qr_s = nil;
    if (cb_qr_take(h, obj, &qr_c, &qr_s)) { [qr_c release]; [qr_s release]; }
  }
  if (out->forget_queue) qr_forget(h, out->forget_queue);
  if (out->end_enc) {
    end_dropped_encoder(out->end_enc);
    if (out->end_enc_cb) {
      os_unfair_lock_lock(&h->object_lock);
      struct object_entry *cbe = object_find(h, out->end_enc_cb, 0);
      if (cbe && cbe->cb_open_encoders) cbe->cb_open_encoders--;
      os_unfair_lock_unlock(&h->object_lock);
    }
  }
  if (out->dropped_last) {
    if (out->flags & WMTR_OBJ_IN_PATHA) patha_forget_obj(obj);
    if (out->flags & WMTR_OBJ_IN_FX) fx_drop_cb(obj);
  }
  if (out->was_layer && out->dropped_last) {
    ready_layer_clear(h, obj);
    display_invalidate_layer(h, obj);
  }
}

static id object_drop(struct wmtr_host *h, uint64_t obj, int pool) {
  struct drop_out out;
  if (!obj || !object_checks(h)) return nil;
  os_unfair_lock_lock(&h->object_lock);
  object_drop_locked(h, obj, pool, &out);
  os_unfair_lock_unlock(&h->object_lock);
  object_drop_finish(h, obj, &out);
  return nil;
}
struct present_job;
#define OBJECT_LEASE_INLINE 64
struct object_walk {
  struct wmtr_host *h; uint8_t *base; uint32_t size; int mode; uint16_t call;
  id *leased; uint32_t n_leased, cap_leased; uint64_t last_leased;
  uint64_t bad_handle; int saw_nil, saw_live, saw_end_encoding;
  uint8_t cb_has_open_encoders;
  uint8_t cb_committed, cb_is_known;
  uint8_t raw_relocs, pending_hit;
  uint64_t pending_bloom;
  struct present_job *pending_job;
  uint64_t lease_seen[128];
};
enum {
  OBJECT_VALIDATE,
  OBJECT_LEASE,
  OBJECT_UNLEASE,
  OBJECT_EXPORT,
  OBJECT_VALIDATE_LEASE,
  OBJECT_RESOLVE_CLIENT,
  OBJECT_RESOLVE_AND_VALIDATE,
  OBJECT_RESOLVE_AND_LEASE,
  OBJECT_CHECK_PENDING,
  OBJECT_COLLECT_PENDING
};
static inline int object_validating(int mode) {
  return mode == OBJECT_VALIDATE || mode == OBJECT_VALIDATE_LEASE ||
         mode == OBJECT_RESOLVE_AND_VALIDATE || mode == OBJECT_RESOLVE_AND_LEASE;
}
static inline int object_resolving(int mode) {
  return mode == OBJECT_RESOLVE_CLIENT || mode == OBJECT_RESOLVE_AND_VALIDATE || mode == OBJECT_RESOLVE_AND_LEASE;
}
static int object_lease_push(struct object_walk *w, uint64_t value) {
  if (value == w->last_leased) return 1;
  if (!w->n_leased) memset(w->lease_seen, 0, sizeof w->lease_seen);
  uint32_t b = (uint32_t)((value >> 4) * 0x9e3779b1u) & 127u;
  for (uint32_t p = 0; p < 8; p++) {
    uint64_t slot = w->lease_seen[(b + p) & 127u];
    if (slot == value) return 1;
    if (!slot) { w->lease_seen[(b + p) & 127u] = value; break; }
  }
  if (w->n_leased == w->cap_leased) {
    uint32_t nc = w->cap_leased ? w->cap_leased * 2 : OBJECT_LEASE_INLINE;
    id *p = w->cap_leased == OBJECT_LEASE_INLINE && w->leased ? malloc(nc * sizeof *p) : realloc(w->leased, nc * sizeof *p);
    if (!p) return 0;
    if (w->cap_leased == OBJECT_LEASE_INLINE && w->leased) memcpy(p, w->leased, w->n_leased * sizeof *p);
    w->leased = p;
    w->cap_leased = nc;
  }
  w->leased[w->n_leased++] = [(id)value retain];
  w->last_leased = value;
  return 1;
}
static void object_unlease_all(struct object_walk *w, id *inline_buf) {
  for (uint32_t i = 0; i < w->n_leased; i++) [w->leased[i] release];
  if (w->leased && w->leased != inline_buf) free(w->leased);
  w->leased = NULL; w->n_leased = w->cap_leased = 0; w->last_leased = 0;
}
/* listener handles of calls 104 (field), 109 and 110 are plain C structs: never retained or released */
static int object_plain_field(struct object_walk *w, obj_handle_t *field) {
  return (w->call == 104 && field == &((struct unixcall_mtlsharedevent_setevent *)w->base)->shared_event_listener) ||
         w->call == 110 || w->call == 109;
}
/* A handle the registry does not know is refused only if it is not a live heap block: garbage
 * (STEAMAC-5W's 0x365a41f3321aa8) and freed objects are, while objects from paths the metadata does
 * not cover go through as before 1.9.5 (refusing them gave DXMT nil libraries: dispatch data from
 * call 114 refused in MTLDevice_newLibrary, then Metal aborted on a nil vertex function, STEAMAC-6S). */
static _Atomic uint32_t object_unknown_logged;
static int object_unknown_ok(struct object_walk *w, uint64_t value) {
  int live = value > 0xffff && malloc_size((const void *)(uintptr_t)value) > 0;
  if (atomic_fetch_add_explicit(&object_unknown_logged, 1, memory_order_relaxed) < 32)
    LOG(0, "call %u: object handle %llx unknown to the registry: %s\n", w->call, (unsigned long long)value,
        live ? "live object, call proceeds" : "not a live object, refusing call");
  return live;
}
static inline uint64_t pending_bloom_mask(uint64_t key);
static int pending_has_key(struct wmtr_host *h, uint64_t key);
static void present_job_collect_key(struct wmtr_host *h, struct present_job *j, uint64_t key);
static int object_field(struct object_walk *w, obj_handle_t *field) {
  uint64_t value = *field;
  if (!value) return 1;
  if (w->mode == OBJECT_COLLECT_PENDING) {
    present_job_collect_key(w->h, w->pending_job, value);
    return 1;
  }
  if (w->mode == OBJECT_CHECK_PENDING) {
    if ((w->pending_bloom & pending_bloom_mask(value)) && pending_has_key(w->h, value)) {
      w->pending_hit = 1;
      return 0;
    }
    if ((value & WMTR_REF_MASK) == WMTR_HANDLE_TAG && !(value & WMTR_HANDLE_POOL)) {
      uint64_t obj = 0;
      int knil = 0;
      if (resolve_client_handle(w->h, value, &obj, &knil) && obj &&
          (w->pending_bloom & pending_bloom_mask(obj)) && pending_has_key(w->h, obj)) {
        w->pending_hit = 1;
        return 0;
      }
    }
    return 1;
  }
  if (object_resolving(w->mode)) {
    if (object_plain_field(w, field)) return 1;
    if ((value & WMTR_REF_MASK) != WMTR_HANDLE_TAG) {
      if (field != (obj_handle_t *)w->base) w->saw_live = 1;
      if (w->mode == OBJECT_RESOLVE_CLIENT) return 1;
    } else {
      uint64_t obj = 0;
      int knil = 0;
      if (!resolve_client_handle(w->h, value, &obj, &knil)) {
        w->bad_handle = value;
        return 0;
      }
      *field = obj;
      value = obj;
      if (field != (obj_handle_t *)w->base) {
        if (obj) w->saw_live = 1;
        else w->saw_nil = 1;
      }
      if (w->mode == OBJECT_RESOLVE_CLIENT || !value) return 1;
    }
  }
  if (w->mode == OBJECT_VALIDATE_LEASE || w->mode == OBJECT_RESOLVE_AND_LEASE) {
    if (value == w->last_leased) return 1;
    struct object_entry *e = object_find(w->h, value, 0);
    if (!e || !e->refs) {
      if (!object_unknown_ok(w, value)) return 0;
      return object_plain_field(w, field) ? 1 : object_lease_push(w, value);
    }
    if (w->call == 1 && e->refs == e->pool_refs) {
      LOG(0, "call 1: release of borrowed object %llx without retain; refusing call\n", (unsigned long long)value);
      return 0;
    }
    if (field == (obj_handle_t *)w->base) {
      if (e->cb_open_encoders > 0) w->cb_has_open_encoders = 1;
      if (e->flags & WMTR_OBJ_CB_COMMITTED) w->cb_committed = 1;
      if (e->flags & WMTR_OBJ_IS_CB) w->cb_is_known = 1;
    }
    return e->plain ? 1 : object_lease_push(w, value);
  }
  if (w->mode == OBJECT_UNLEASE) {
    if (!object_plain_field(w, field)) [(id)value release];
    return 1;
  }
  struct object_entry *e = object_find(w->h, value, w->mode == OBJECT_EXPORT);
  if (w->mode == OBJECT_EXPORT) {
    if (!e) {
      /* Allocation failure must not recreate the fatal untracked-encoder path. */
      if (w->call == 30 || w->call == 31 || w->call == 32 || w->call == 129) {
        [(id<MTLCommandEncoder>)(uintptr_t)value endEncoding];
        LOG(0, "call %u: object registry allocation failed; ended untracked encoder, losing context\n", w->call);
        __atomic_store_n(&w->h->faulted, 1, __ATOMIC_RELEASE);
        return 0;
      }
      return 1;
    }
    int is_enc = w->call == 30 || w->call == 31 || w->call == 32 || w->call == 129;
    uint64_t cb = is_enc ? *(uint64_t *)w->base : 0;
    if (e->value != value) {
      w->h->object_count++;
      e->value = value; e->refs = e->pool_refs = e->cb_open_encoders = 0;
      e->plain = w->call == 108; e->queue = w->call == 9;
      e->is_layer = (w->call == 72 && field != (obj_handle_t *)w->base) ? 1 : 0;
      e->open_encoder = 0; e->encoder_cb = 0; e->drawable_cid = 0; e->flags = 0;
    } else if (w->call == 72 && field != (obj_handle_t *)w->base) {
      e->is_layer = 1;
    }
    if (w->call == 11) e->flags = (e->flags | WMTR_OBJ_IS_CB) & (uint8_t)~WMTR_OBJ_CB_COMMITTED;
    if ((w->call == 32 || w->call == 66 || w->call == 67) && patha_has_any_hint(value))
      e->flags |= WMTR_OBJ_IN_PATHA;
    if (is_enc && (!e->open_encoder || e->encoder_cb != cb)) {
      if (e->open_encoder && e->encoder_cb) {
        struct object_entry *old_cbe = object_find(w->h, e->encoder_cb, 0);
        if (old_cbe && old_cbe->cb_open_encoders) old_cbe->cb_open_encoders--;
      }
      e->open_encoder = 1;
      e->encoder_cb = cb;
      if (cb) {
        struct object_entry *cbe = object_find(w->h, cb, 0);
        if (cbe) cbe->cb_open_encoders++;
      }
    }
    e->refs++;
    switch (w->call) {
    case 2: case 7: case 11: case 28: case 30: case 31: case 32: case 53: case 60: case 62:
    case 66: case 67: case 71: case 89: case 90: case 91: case 129: e->pool_refs++; break;
    default: break;
    }
    return 1;
  }
  if (!e || !e->refs) {
    if (w->mode == OBJECT_VALIDATE || w->mode == OBJECT_RESOLVE_AND_VALIDATE)
      return object_unknown_ok(w, value);
    /* lease what validation let through: UNLEASE releases every non-plain field */
    if (!object_plain_field(w, field)) [(id)value retain];
    return 1;
  }
  if (field == (obj_handle_t *)w->base) {
    if (e->cb_open_encoders > 0) w->cb_has_open_encoders = 1;
    if (e->flags & WMTR_OBJ_CB_COMMITTED) w->cb_committed = 1;
    if (e->flags & WMTR_OBJ_IS_CB) w->cb_is_known = 1;
  }
  if ((w->mode == OBJECT_VALIDATE || w->mode == OBJECT_RESOLVE_AND_VALIDATE) &&
      w->call == 1 && e->refs == e->pool_refs) {
    LOG(0, "call 1: release of borrowed object %llx without retain; refusing call\n", (unsigned long long)value);
    return 0;
  }
  if (w->mode == OBJECT_LEASE && !e->plain) [(id)value retain];
  return 1;
}
/* endEncoding (call 33 or batched WMT*CommandEndEncoding) ran: the encoder may be released (object_lock held) */
static void object_encoder_ended(struct wmtr_host *h, uint64_t value) {
  struct object_entry *e = value ? object_find(h, value, 0) : NULL;
  if (!e || !e->open_encoder) return;
  uint64_t cb = e->encoder_cb;
  e->open_encoder = 0;
  e->encoder_cb = 0;
  if (cb) {
    struct object_entry *cbe = object_find(h, cb, 0);
    if (cbe && cbe->cb_open_encoders) cbe->cb_open_encoders--;
  }
}
/* The client is gone (destroy): Metal aborts the process when an encoder is released without
 * endEncoding (STEAMAC-6Z/70, VRChat quitting on DXMT), so end every encoder still open first. */
static void objects_end_open_encoders(struct wmtr_host *h) {
  for (uint32_t i = 0; i < h->object_capacity; i++) {
    struct object_entry *e = &h->objects[i];
    if (!e->open_encoder || !e->value || e->value == UINT64_MAX) continue;
    uint64_t cb = e->encoder_cb;
    e->open_encoder = 0;
    e->encoder_cb = 0;
    if (cb) {
      struct object_entry *cbe = object_find(h, cb, 0);
      if (cbe && cbe->cb_open_encoders) cbe->cb_open_encoders--;
    }
    @try { [(id<MTLCommandEncoder>)(uintptr_t)e->value endEncoding]; } @catch (NSException *exception) {}
  }
}
#define WMTR_OBJECT_STRUCTS
#include "wmtr_objects.inc"
#undef WMTR_OBJECT_STRUCTS
#define WMTR_OBJECT_EXPORT_TABLE
#include "wmtr_objects.inc"
#undef WMTR_OBJECT_EXPORT_TABLE
static int object_range(struct object_walk *w, const void *ptr, uint64_t count, uint64_t stride) {
  uintptr_t p = (uintptr_t)ptr, b = (uintptr_t)w->base;
  return !count || (ptr && p >= b && p - b <= w->size && count <= (w->size - (p - b)) / stride);
}
static void *object_walk_ptr(struct object_walk *w, uint64_t raw, uint64_t count, uint64_t stride) {
  if (!raw) return NULL;
  if (!w->raw_relocs) {
    void *p = (void *)(uintptr_t)raw;
    return object_range(w, p, count, stride) ? p : NULL;
  }
  uint64_t tag = raw & WMTR_REF_MASK;
  uint32_t off = (uint32_t)raw;
  if (tag == WMTR_REF_EXTRA) {
    if (off > w->size || (count && count > (w->size - off) / stride)) return NULL;
    return w->base + off;
  }
  if (tag == WMTR_REF_ARENA) {
    uint32_t blob = (uint32_t)((raw >> 32) & 0xffff);
    uint64_t bsize = 0;
    uint8_t *b = (w->h && w->h->ops && w->h->ops->blob_ptr) ? w->h->ops->blob_ptr(w->h->ctx, blob, &bsize) : NULL;
    if (!b || off > bsize || (count && count > (bsize - off) / stride)) return NULL;
    return b + off;
  }
  return NULL;
}
#define OBJECT_INFO(T, P) do { struct T *object_info_ptr = (void *)(P); if (!object_range(w, object_info_ptr, 1, sizeof *object_info_ptr) || !objects_##T(w, object_info_ptr, 0)) return 0; } while (0)
#define OBJECT_INFO_RAW(T, RAW) do { uint64_t raw_v_ = (uint64_t)(uintptr_t)(RAW); struct T *object_info_ptr = object_walk_ptr(w, raw_v_, 1, sizeof *object_info_ptr); if (!object_info_ptr || !objects_##T(w, object_info_ptr, 0)) return 0; } while (0)
#define PIPELINE(T) do { uint64_t info_raw_ = (uint64_t)(uintptr_t)((struct unixcall_mtldevice_newcomputepso *)payload)->info.ptr; \
  struct T *i = object_walk_ptr(w, info_raw_, 1, sizeof *i); \
  if (!i || !objects_##T(w, i, 0)) return 0; \
  if (i->num_binary_archives_for_lookup) { \
    obj_handle_t *a = object_walk_ptr(w, (uint64_t)(uintptr_t)i->binary_archives_for_lookup.ptr, i->num_binary_archives_for_lookup, sizeof *a); \
    if (!a) return 0; \
    for (uint32_t n = 0; n < i->num_binary_archives_for_lookup; n++) if (!object_field(w, &a[n])) return 0; \
  } } while (0)
static int objects_walk(struct object_walk *w, uint8_t *payload, int output) {
  uint16_t call = w->call;
  if (call == 0 || call == 1) {
    if (output) return 1;
    if (w->mode == OBJECT_COLLECT_PENDING || w->mode == OBJECT_CHECK_PENDING)
      return object_field(w, (void *)payload);
    uint64_t value = *(uint64_t *)payload;
    if (is_vpool(w->h, value))
      return !object_validating(w->mode) || atomic_load_explicit(&((struct vpool *)(uintptr_t)value)->used, memory_order_acquire);
    return object_field(w, (void *)payload);
  }
  if (!output) switch (call) {
  case 29: PIPELINE(WMTComputePipelineInfo); break;
  case 34: {
    PIPELINE(WMTRenderPipelineInfo);
    /* Metal aborts the process on a nil vertex function; a nil pipeline only drops draws */
    struct WMTRenderPipelineInfo *ri = object_walk_ptr(w, (uint64_t)(uintptr_t)((struct unixcall_mtldevice_newrenderpso *)payload)->info.ptr, 1, sizeof *ri);
    if (object_validating(w->mode) && (!ri || !ri->vertex_function)) {
      LOG(0, "call 34: render pipeline without a vertex function; refusing call\n");
      return 0;
    }
    break;
  }
  case 35: PIPELINE(WMTMeshRenderPipelineInfo); break;
  case 131: PIPELINE(WMTTileRenderPipelineInfo); break;
  case 32: OBJECT_INFO_RAW(WMTRenderPassInfo, ((struct unixcall_generic_obj_uint64_obj_ret *)payload)->arg); break;
  case 54: OBJECT_INFO_RAW(WMTCaptureInfo, ((struct unixcall_mtlcapturemanager_startcapture *)payload)->info.ptr); break;
  case 70: OBJECT_INFO_RAW(WMTLayerProps, ((struct unixcall_generic_obj_constptr_noret *)payload)->arg.ptr); break;
  case 129: {
    struct unixcall_mtlcommandbuffer_blitcommandencoderwithsamplebuffers *p = (void *)payload;
    if (p->num_attachments) {
      struct WMTSampleBufferAttachmentInfo *a = object_walk_ptr(w, (uint64_t)(uintptr_t)p->attachments.ptr, p->num_attachments, sizeof *a);
      if (!a) return 0;
      for (uint64_t i = 0; i < p->num_attachments; i++) if (!objects_WMTSampleBufferAttachmentInfo(w, &a[i], 0)) return 0;
    }
    break;
  }
  case 133: case 134: {
    struct unixcall_mtlresidencyset_addallocations *p = (void *)payload;
    if (!p->count) break;
    obj_handle_t *a = object_walk_ptr(w, (uint64_t)(uintptr_t)p->allocations.ptr, p->count, sizeof *a);
    if (!a) return 0;
    if (object_resolving(w->mode)) {
      uint64_t out_n = 0;
      for (uint64_t i = 0; i < p->count; i++) {
        int was_nz = a[i] != 0;
        if (!object_field(w, &a[i])) return 0;
        if (!was_nz || a[i]) a[out_n++] = a[i];
      }
      p->count = out_n;
      if (!out_n) w->saw_nil = 1;
    } else {
      for (uint64_t i = 0; i < p->count; i++) if (!object_field(w, &a[i])) return 0;
    }
    break;
  }
  case 36: case 37: case 38: {
    struct wmtcmd_base *prev = NULL;
    uint64_t raw_c = (uint64_t)(uintptr_t)((struct unixcall_generic_obj_cmd_noret *)payload)->cmd_head.ptr;
    struct wmtcmd_base *c = raw_c ? object_walk_ptr(w, raw_c, 1, sizeof *c) : NULL;
    if (raw_c && !c) return 0;
    for (uint32_t n = 0; c; n++) {
      if (n > w->size / sizeof *c) return 0;
      uint64_t raw_next = (uint64_t)(uintptr_t)c->next.ptr;
      struct wmtcmd_base *next = raw_next ? object_walk_ptr(w, raw_next, 1, sizeof *next) : NULL;
      if (raw_next && !next) return 0;
      /* Nop (type 0) carries no objects. DXMT heads every blit/compute/render list with one, but
       * winemetal_unix.c names only the render Nop, so the generated table lacks blit/compute */
      if (c->type == 0) { prev = c; c = next; raw_c = raw_next; continue; }
      int prev_nil = w->saw_nil;
      if (object_resolving(w->mode)) w->saw_nil = 0;
      if ((call == 36 && c->type == WMTBlitCommandEndEncoding) ||
          (call == 37 && c->type == WMTComputeCommandEndEncoding) ||
          (call == 38 && c->type == WMTRenderCommandEndEncoding))
        w->saw_end_encoding = 1;
      switch (call - 36) {
#define CMDS(K) switch (c->type) {
#define CMD(kind, value, type) case value: do { struct type *cmd_p_ = object_walk_ptr(w, raw_c, 1, sizeof *cmd_p_); if (!cmd_p_ || !objects_##type(w, cmd_p_, 0)) return 0; } while (0); break;
      case 0: CMDS(BLIT)
#define WMTR_COMMAND_BLIT
#include "wmtr_object_cmds.inc"
#undef WMTR_COMMAND_BLIT
        default: return 0; } break;
      case 1: CMDS(COMPUTE)
#define WMTR_COMMAND_COMPUTE
#include "wmtr_object_cmds.inc"
#undef WMTR_COMMAND_COMPUTE
        default: return 0; } break;
      case 2: CMDS(RENDER)
#define WMTR_COMMAND_RENDER
#include "wmtr_object_cmds.inc"
#undef WMTR_COMMAND_RENDER
        default: return 0; } break;
#undef CMD
#undef CMDS
      }
      if (object_resolving(w->mode) && w->saw_nil &&
          (call == 36 || (call == 37 && c->type == WMTComputeCommandUseResource) ||
           (call == 38 && c->type == WMTRenderCommandUseResource))) {
        if (prev) prev->next.ptr = next;
        else ((struct unixcall_generic_obj_cmd_noret *)payload)->cmd_head.ptr = next;
        w->saw_nil = prev_nil | 1;
      } else {
        if (object_resolving(w->mode)) w->saw_nil |= prev_nil;
        prev = c;
      }
      c = next;
      raw_c = raw_next;
    }
    break;
  }
  default: break;
  }
  if (call == 114) return !output || object_field(w, &((struct unixcall_generic_obj_uint64_obj_ret *)payload)->ret);
  if (call == 71 && output) {
    struct WMTLayerProps *p = ((struct unixcall_generic_obj_ptr_noret *)payload)->arg.ptr;
    if (!object_range(w, p, 1, sizeof *p) || !object_field(w, &p->device)) return 0;
  }
  if (call == 91 && output) {
    struct unixcall_enumerate *p = (void *)payload;
    obj_handle_t *a = p->buffer.ptr;
    if (p->ret_read > p->buffer_size || !object_range(w, a, p->ret_read, sizeof *a)) return 0;
    for (uint64_t i = 0; i < p->ret_read; i++) if (!object_field(w, &a[i])) return 0;
  }
  switch (call) {
#define WMTR_OBJECT_CALLS
#include "wmtr_objects.inc"
#undef WMTR_OBJECT_CALLS
  default: return 1;
  }
}
#undef PIPELINE
#undef OBJECT_INFO
