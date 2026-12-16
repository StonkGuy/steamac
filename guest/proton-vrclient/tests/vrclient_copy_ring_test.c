/*
 * Unit test for DXMT per-eye K=4 copy ring (vrclient_x64/dxmt-copy-ring.h) with mock
 * ID3D11Device5 / ID3D11DeviceContext4 / ID3D11Texture2D / ID3D11Fence / IMTLD3D11Exportable*.
 * Builds natively on macOS/Linux (POSIX mock COM vtables) and cross-compiles with mingw-w64 against d3d11_4.h.
 *
 * This library is free software; you can redistribute it and/or modify it under the terms of the GNU Lesser
 * General Public License as published by the Free Software Foundation; either version 2.1 of the License, or
 * (at your option) any later version.
 */
#define COBJMACROS
#define CINTERFACE
#ifdef _WIN32
#include <initguid.h>
#include <windows.h>
#include <d3d11_4.h>
#else
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
typedef int BOOL;
#define TRUE 1
#define FALSE 0
typedef int32_t HRESULT;
typedef int32_t LONG;
typedef uint32_t ULONG;
typedef uint32_t UINT;
typedef uint64_t UINT64;
typedef uint8_t BYTE;
typedef const void *REFIID;
#define S_OK 0
#define E_FAIL ((HRESULT)0x80004005)
#define E_NOINTERFACE ((HRESULT)0x80004002)
#define SUCCEEDED(hr) ((HRESULT)(hr) >= 0)
#define FAILED(hr) ((HRESULT)(hr) < 0)
#define STDMETHODCALLTYPE
typedef struct GUID { uint32_t Data1; uint16_t Data2, Data3; uint8_t Data4[8]; } GUID;
#define DEFINE_GUID(name, l, w1, w2, b1, b2, b3, b4, b5, b6, b7, b8) \
    static const GUID name = { l, w1, w2, { b1, b2, b3, b4, b5, b6, b7, b8 } }
static inline int IsEqualGUID(const GUID *a, const GUID *b) { return memcmp(a, b, sizeof(GUID)) == 0; }
DEFINE_GUID(IID_IUnknown, 0,0,0,0xc0,0,0,0,0,0,0,0x46);
DEFINE_GUID(IID_ID3D11Resource, 0xdc8e63f3,0xd12b,0x4952,0xb4,0x7b,0x5e,0x45,0x02,0x6a,0x86,0x2d);
DEFINE_GUID(IID_ID3D11Texture2D, 0x6f15aaf2,0xd208,0x4e89,0x9a,0xb4,0x48,0x95,0x35,0xd3,0x4f,0x9c);
DEFINE_GUID(IID_ID3D11Device, 0xdb6f6ddb,0xac77,0x4e88,0x82,0x53,0x81,0x9d,0xf9,0xbb,0xf1,0x40);
DEFINE_GUID(IID_ID3D11Device5, 0x8ffde202,0xa0e7,0x45df,0x9e,0x01,0xe8,0x37,0x80,0x1b,0x5e,0xa0);
DEFINE_GUID(IID_ID3D11DeviceContext, 0xc0bfa96c,0xe089,0x44fb,0x8e,0xaf,0x26,0xf8,0x79,0x61,0x90,0xda);
DEFINE_GUID(IID_ID3D11DeviceContext4, 0x917600da,0xf58c,0x4c33,0x98,0xd8,0x3e,0x15,0xb3,0x90,0xfa,0x24);
DEFINE_GUID(IID_ID3D11Fence, 0xaffde9d1,0x1df7,0x4bb7,0x8a,0x34,0x0f,0x46,0x25,0x1d,0xab,0x80);

typedef enum DXGI_FORMAT {
    DXGI_FORMAT_UNKNOWN = 0,
    DXGI_FORMAT_R16G16B16A16_TYPELESS = 9,
    DXGI_FORMAT_R16G16B16A16_FLOAT = 10,
    DXGI_FORMAT_R10G10B10A2_TYPELESS = 23,
    DXGI_FORMAT_R10G10B10A2_UNORM = 24,
    DXGI_FORMAT_R8G8B8A8_TYPELESS = 27,
    DXGI_FORMAT_R8G8B8A8_UNORM = 28,
    DXGI_FORMAT_R8G8B8A8_UNORM_SRGB = 29,
    DXGI_FORMAT_B8G8R8A8_UNORM = 87,
    DXGI_FORMAT_B8G8R8X8_UNORM = 88,
    DXGI_FORMAT_B8G8R8A8_TYPELESS = 90,
    DXGI_FORMAT_B8G8R8X8_TYPELESS = 92,
} DXGI_FORMAT;
typedef enum D3D11_USAGE { D3D11_USAGE_DEFAULT = 0 } D3D11_USAGE;
typedef enum D3D11_BIND_FLAG { D3D11_BIND_SHADER_RESOURCE = 0x8, D3D11_BIND_RENDER_TARGET = 0x20 } D3D11_BIND_FLAG;
typedef enum D3D11_FENCE_FLAG { D3D11_FENCE_FLAG_NONE = 0x1 } D3D11_FENCE_FLAG;
typedef struct DXGI_SAMPLE_DESC { UINT Count, Quality; } DXGI_SAMPLE_DESC;
typedef struct D3D11_TEXTURE2D_DESC {
    UINT Width, Height, MipLevels, ArraySize;
    DXGI_FORMAT Format;
    DXGI_SAMPLE_DESC SampleDesc;
    D3D11_USAGE Usage;
    UINT BindFlags, CPUAccessFlags, MiscFlags;
} D3D11_TEXTURE2D_DESC;
typedef struct D3D11_BOX { UINT left, top, front, right, bottom, back; } D3D11_BOX;

typedef struct IUnknown IUnknown;
typedef struct ID3D11Resource ID3D11Resource;
typedef struct ID3D11Texture2D ID3D11Texture2D;
typedef struct ID3D11Device ID3D11Device;
typedef struct ID3D11Device5 ID3D11Device5;
typedef struct ID3D11DeviceContext ID3D11DeviceContext;
typedef struct ID3D11DeviceContext4 ID3D11DeviceContext4;
typedef struct ID3D11Fence ID3D11Fence;

struct IUnknownVtbl {
    HRESULT (*QueryInterface)(IUnknown *, REFIID, void **);
    ULONG (*AddRef)(IUnknown *);
    ULONG (*Release)(IUnknown *);
};
struct IUnknown { const struct IUnknownVtbl *lpVtbl; };

struct ID3D11Resource { const void *lpVtbl; };
struct ID3D11Texture2DVtbl {
    HRESULT (*QueryInterface)(ID3D11Texture2D *, REFIID, void **);
    ULONG (*AddRef)(ID3D11Texture2D *);
    ULONG (*Release)(ID3D11Texture2D *);
    void (*GetDevice)(ID3D11Texture2D *, ID3D11Device **);
    void (*GetDesc)(ID3D11Texture2D *, D3D11_TEXTURE2D_DESC *);
};
struct ID3D11Texture2D { const struct ID3D11Texture2DVtbl *lpVtbl; };

struct ID3D11FenceVtbl {
    HRESULT (*QueryInterface)(ID3D11Fence *, REFIID, void **);
    ULONG (*AddRef)(ID3D11Fence *);
    ULONG (*Release)(ID3D11Fence *);
    UINT64 (*GetCompletedValue)(ID3D11Fence *);
    HRESULT (*SetEventOnCompletion)(ID3D11Fence *, UINT64, void *);
};
struct ID3D11Fence { const struct ID3D11FenceVtbl *lpVtbl; };

struct ID3D11DeviceContextVtbl {
    HRESULT (*QueryInterface)(ID3D11DeviceContext *, REFIID, void **);
    ULONG (*AddRef)(ID3D11DeviceContext *);
    ULONG (*Release)(ID3D11DeviceContext *);
    void (*CopySubresourceRegion)(ID3D11DeviceContext *, ID3D11Resource *, UINT, UINT, UINT, UINT,
                                  ID3D11Resource *, UINT, const D3D11_BOX *);
    void (*ResolveSubresource)(ID3D11DeviceContext *, ID3D11Resource *, UINT, ID3D11Resource *, UINT, DXGI_FORMAT);
    void (*Flush)(ID3D11DeviceContext *);
};
struct ID3D11DeviceContext { const struct ID3D11DeviceContextVtbl *lpVtbl; };

struct ID3D11DeviceContext4Vtbl {
    HRESULT (*QueryInterface)(ID3D11DeviceContext4 *, REFIID, void **);
    ULONG (*AddRef)(ID3D11DeviceContext4 *);
    ULONG (*Release)(ID3D11DeviceContext4 *);
    HRESULT (*Signal)(ID3D11DeviceContext4 *, ID3D11Fence *, UINT64);
    HRESULT (*Wait)(ID3D11DeviceContext4 *, ID3D11Fence *, UINT64);
};
struct ID3D11DeviceContext4 { const struct ID3D11DeviceContext4Vtbl *lpVtbl; };

struct ID3D11DeviceVtbl {
    HRESULT (*QueryInterface)(ID3D11Device *, REFIID, void **);
    ULONG (*AddRef)(ID3D11Device *);
    ULONG (*Release)(ID3D11Device *);
    HRESULT (*CreateTexture2D)(ID3D11Device *, const D3D11_TEXTURE2D_DESC *, const void *, ID3D11Texture2D **);
    void (*GetImmediateContext)(ID3D11Device *, ID3D11DeviceContext **);
};
struct ID3D11Device { const struct ID3D11DeviceVtbl *lpVtbl; };

struct ID3D11Device5Vtbl {
    HRESULT (*QueryInterface)(ID3D11Device5 *, REFIID, void **);
    ULONG (*AddRef)(ID3D11Device5 *);
    ULONG (*Release)(ID3D11Device5 *);
    HRESULT (*CreateFence)(ID3D11Device5 *, UINT64, D3D11_FENCE_FLAG, REFIID, void **);
};
struct ID3D11Device5 { const struct ID3D11Device5Vtbl *lpVtbl; };
#endif /* _WIN32 */

#include <stdio.h>
#include "dxmt-interop.h"
#include "dxmt-copy-ring.h"

static int checks, failures;
#define CHECK(c, ...) do { \
    checks++; \
    if (!(c)) { failures++; fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } \
} while (0)

#ifndef CONTAINING_RECORD
#define CONTAINING_RECORD(ptr, type, field) ((type *)((char *)(ptr) - offsetof(type, field)))
#endif

static int live_devices, live_contexts, live_textures, live_fences;

struct mock_device;

struct mock_fence {
    ID3D11Fence fence;
    IMTLD3D11ExportableFence exp_fence;
    LONG refs;
    UINT64 completed;
    UINT64 handle;
    unsigned get_completed_calls;
    unsigned set_event_calls;
};

struct mock_texture {
    ID3D11Texture2D tex;
    IMTLD3D11ExportableTexture exp_tex;
    LONG refs;
    struct mock_device *dev;
    D3D11_TEXTURE2D_DESC desc;
    UINT64 metal_handle;
    UINT64 export_event;
    UINT64 export_val;
    unsigned exports;
};

struct mock_context {
    ID3D11DeviceContext ctx;
    ID3D11DeviceContext4 ctx4;
    LONG refs;
    unsigned copy_calls;
    ID3D11Resource *last_copy_dst, *last_copy_src;
    UINT last_copy_src_sub;
    BOOL last_had_box;
    D3D11_BOX last_box;
    unsigned resolve_calls;
    ID3D11Resource *last_resolve_dst, *last_resolve_src;
    UINT last_resolve_src_sub;
    DXGI_FORMAT last_resolve_fmt;
    unsigned flush_calls;
    unsigned gpu_wait_calls;
    ID3D11Fence *last_wait_fence;
    UINT64 last_wait_val;
};

struct mock_device {
    ID3D11Device dev;
    ID3D11Device5 dev5;
    LONG refs;
    struct mock_context *ctx;
    UINT64 next_tex_handle;
    UINT64 next_fence_handle;
    unsigned create_tex_calls;
    unsigned create_fence_calls;
    BOOL fail_exportable_fence;
    BOOL fail_misc_shared;
    UINT last_create_misc_flags;
};

static struct mock_fence *fence_from_i(ID3D11Fence *f) { return CONTAINING_RECORD(f, struct mock_fence, fence); }
static struct mock_fence *fence_from_exp(IMTLD3D11ExportableFence *f) { return CONTAINING_RECORD(f, struct mock_fence, exp_fence); }
static struct mock_texture *tex_from_i(ID3D11Texture2D *t) { return CONTAINING_RECORD(t, struct mock_texture, tex); }
static struct mock_texture *tex_from_exp(IMTLD3D11ExportableTexture *t) { return CONTAINING_RECORD(t, struct mock_texture, exp_tex); }
static struct mock_context *ctx_from_i(ID3D11DeviceContext *c) { return CONTAINING_RECORD(c, struct mock_context, ctx); }
static struct mock_context *ctx_from_4(ID3D11DeviceContext4 *c) { return CONTAINING_RECORD(c, struct mock_context, ctx4); }
static struct mock_device *dev_from_i(ID3D11Device *d) { return CONTAINING_RECORD(d, struct mock_device, dev); }
static struct mock_device *dev_from_5(ID3D11Device5 *d) { return CONTAINING_RECORD(d, struct mock_device, dev5); }

/* --- mock_fence --- */
static HRESULT STDMETHODCALLTYPE mf_qi(ID3D11Fence *iface, REFIID riid, void **out) {
    struct mock_fence *f = fence_from_i(iface);
    if (IsEqualGUID(riid, &IID_IUnknown) || IsEqualGUID(riid, &IID_ID3D11Fence)) *out = &f->fence;
    else if (IsEqualGUID(riid, &IID_IMTLD3D11ExportableFence)) *out = &f->exp_fence;
    else { *out = NULL; return E_NOINTERFACE; }
    f->refs++;
    return S_OK;
}
static ULONG STDMETHODCALLTYPE mf_addref(ID3D11Fence *iface) { return ++fence_from_i(iface)->refs; }
static ULONG STDMETHODCALLTYPE mf_release(ID3D11Fence *iface) {
    struct mock_fence *f = fence_from_i(iface);
    if (--f->refs == 0) { live_fences--; free(f); return 0; }
    return (ULONG)f->refs;
}
static UINT64 STDMETHODCALLTYPE mf_get_completed(ID3D11Fence *iface) {
    struct mock_fence *f = fence_from_i(iface);
    f->get_completed_calls++;
    return f->completed;
}
static HRESULT STDMETHODCALLTYPE mf_set_event(ID3D11Fence *iface, UINT64 v, void *ev) {
    (void)v; (void)ev;
    fence_from_i(iface)->set_event_calls++;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE mf_exp_qi(IMTLD3D11ExportableFence *iface, REFIID riid, void **out) {
    return mf_qi(&fence_from_exp(iface)->fence, riid, out);
}
static ULONG STDMETHODCALLTYPE mf_exp_addref(IMTLD3D11ExportableFence *iface) { return mf_addref(&fence_from_exp(iface)->fence); }
static ULONG STDMETHODCALLTYPE mf_exp_release(IMTLD3D11ExportableFence *iface) { return mf_release(&fence_from_exp(iface)->fence); }
static HRESULT STDMETHODCALLTYPE mf_get_shared_event(IMTLD3D11ExportableFence *iface, UINT64 *out) {
    *out = fence_from_exp(iface)->handle;
    return S_OK;
}
#ifdef _WIN32
static void STDMETHODCALLTYPE mf_get_device(ID3D11Fence *f, ID3D11Device **d) { (void)f; *d = NULL; }
static HRESULT STDMETHODCALLTYPE mf_get_pd(ID3D11Fence *f, REFGUID g, UINT *s, void *d) { (void)f; (void)g; (void)s; (void)d; return E_FAIL; }
static HRESULT STDMETHODCALLTYPE mf_set_pd(ID3D11Fence *f, REFGUID g, UINT s, const void *d) { (void)f; (void)g; (void)s; (void)d; return E_FAIL; }
static HRESULT STDMETHODCALLTYPE mf_set_pdi(ID3D11Fence *f, REFGUID g, const IUnknown *d) { (void)f; (void)g; (void)d; return E_FAIL; }
static HRESULT STDMETHODCALLTYPE mf_create_shared(ID3D11Fence *f, const SECURITY_ATTRIBUTES *a, DWORD ac, const WCHAR *n, HANDLE *h) { (void)f; (void)a; (void)ac; (void)n; (void)h; return E_FAIL; }
static HRESULT STDMETHODCALLTYPE mf_set_event_w(ID3D11Fence *f, UINT64 v, HANDLE ev) { return mf_set_event(f, v, ev); }
static ID3D11FenceVtbl g_fence_vtbl = { mf_qi, mf_addref, mf_release, mf_get_device, mf_get_pd, mf_set_pd, mf_set_pdi, mf_create_shared, mf_get_completed, mf_set_event_w };
#else
static const struct ID3D11FenceVtbl g_fence_vtbl = { mf_qi, mf_addref, mf_release, mf_get_completed, mf_set_event };
#endif
static const IMTLD3D11ExportableFenceVtbl g_exp_fence_vtbl = { mf_exp_qi, mf_exp_addref, mf_exp_release, mf_get_shared_event };

/* --- mock_texture --- */
static HRESULT STDMETHODCALLTYPE mt_qi(ID3D11Texture2D *iface, REFIID riid, void **out) {
    struct mock_texture *t = tex_from_i(iface);
    if (IsEqualGUID(riid, &IID_IUnknown) || IsEqualGUID(riid, &IID_ID3D11Resource) || IsEqualGUID(riid, &IID_ID3D11Texture2D))
        *out = &t->tex;
    else if (IsEqualGUID(riid, &IID_IMTLD3D11ExportableTexture))
        *out = &t->exp_tex;
    else { *out = NULL; return E_NOINTERFACE; }
    t->refs++;
    return S_OK;
}
static ULONG STDMETHODCALLTYPE mt_addref(ID3D11Texture2D *iface) { return ++tex_from_i(iface)->refs; }
static ULONG STDMETHODCALLTYPE mt_release(ID3D11Texture2D *iface) {
    struct mock_texture *t = tex_from_i(iface);
    if (--t->refs == 0) { live_textures--; free(t); return 0; }
    return (ULONG)t->refs;
}
static void STDMETHODCALLTYPE mt_get_device(ID3D11Texture2D *iface, ID3D11Device **out) {
    struct mock_texture *t = tex_from_i(iface);
    *out = t->dev ? &t->dev->dev : NULL;
    if (*out) (*out)->lpVtbl->AddRef(*out);
}
static void STDMETHODCALLTYPE mt_get_desc(ID3D11Texture2D *iface, D3D11_TEXTURE2D_DESC *d) { *d = tex_from_i(iface)->desc; }
static HRESULT STDMETHODCALLTYPE mt_exp_qi(IMTLD3D11ExportableTexture *iface, REFIID riid, void **out) {
    return mt_qi(&tex_from_exp(iface)->tex, riid, out);
}
static ULONG STDMETHODCALLTYPE mt_exp_addref(IMTLD3D11ExportableTexture *iface) { return mt_addref(&tex_from_exp(iface)->tex); }
static ULONG STDMETHODCALLTYPE mt_exp_release(IMTLD3D11ExportableTexture *iface) { return mt_release(&tex_from_exp(iface)->tex); }
static HRESULT STDMETHODCALLTYPE mt_get_metal_tex(IMTLD3D11ExportableTexture *iface, UINT64 *h, UINT64 *ev, UINT64 *val) {
    struct mock_texture *t = tex_from_exp(iface);
    t->exports++;
    *h = t->metal_handle;
    *ev = t->export_event;
    *val = ++t->export_val;
    return S_OK;
}
#ifdef _WIN32
static HRESULT STDMETHODCALLTYPE mt_get_pd(ID3D11Texture2D *t, REFGUID g, UINT *s, void *d) { (void)t; (void)g; (void)s; (void)d; return E_FAIL; }
static HRESULT STDMETHODCALLTYPE mt_set_pd(ID3D11Texture2D *t, REFGUID g, UINT s, const void *d) { (void)t; (void)g; (void)s; (void)d; return E_FAIL; }
static HRESULT STDMETHODCALLTYPE mt_set_pdi(ID3D11Texture2D *t, REFGUID g, const IUnknown *d) { (void)t; (void)g; (void)d; return E_FAIL; }
static void STDMETHODCALLTYPE mt_get_type(ID3D11Texture2D *t, D3D11_RESOURCE_DIMENSION *d) { (void)t; *d = D3D11_RESOURCE_DIMENSION_TEXTURE2D; }
static void STDMETHODCALLTYPE mt_set_evict(ID3D11Texture2D *t, UINT p) { (void)t; (void)p; }
static UINT STDMETHODCALLTYPE mt_get_evict(ID3D11Texture2D *t) { (void)t; return 0; }
static ID3D11Texture2DVtbl g_tex_vtbl = { mt_qi, mt_addref, mt_release, mt_get_device, mt_get_pd, mt_set_pd, mt_set_pdi, mt_get_type, mt_set_evict, mt_get_evict, mt_get_desc };
#else
static const struct ID3D11Texture2DVtbl g_tex_vtbl = { mt_qi, mt_addref, mt_release, mt_get_device, mt_get_desc };
#endif
static const IMTLD3D11ExportableTextureVtbl g_exp_tex_vtbl = { mt_exp_qi, mt_exp_addref, mt_exp_release, mt_get_metal_tex };

static struct mock_texture *create_mock_tex(struct mock_device *dev, const D3D11_TEXTURE2D_DESC *desc) {
    struct mock_texture *t = (struct mock_texture *)calloc(1, sizeof(*t));
    t->tex.lpVtbl = &g_tex_vtbl;
    t->exp_tex.lpVtbl = &g_exp_tex_vtbl;
    t->refs = 1;
    t->dev = dev;
    t->desc = *desc;
    t->metal_handle = dev ? ++dev->next_tex_handle : 0x1000;
    t->export_event = 0x9000;
    live_textures++;
    return t;
}

/* --- mock_context --- */
static HRESULT STDMETHODCALLTYPE mc_qi(ID3D11DeviceContext *iface, REFIID riid, void **out) {
    struct mock_context *c = ctx_from_i(iface);
    if (IsEqualGUID(riid, &IID_IUnknown) || IsEqualGUID(riid, &IID_ID3D11DeviceContext)) *out = &c->ctx;
    else if (IsEqualGUID(riid, &IID_ID3D11DeviceContext4)) *out = &c->ctx4;
    else { *out = NULL; return E_NOINTERFACE; }
    c->refs++;
    return S_OK;
}
static ULONG STDMETHODCALLTYPE mc_addref(ID3D11DeviceContext *iface) { return ++ctx_from_i(iface)->refs; }
static ULONG STDMETHODCALLTYPE mc_release(ID3D11DeviceContext *iface) {
    struct mock_context *c = ctx_from_i(iface);
    if (--c->refs == 0) { live_contexts--; free(c); return 0; }
    return (ULONG)c->refs;
}
static void STDMETHODCALLTYPE mc_copy_subresource_region(ID3D11DeviceContext *iface, ID3D11Resource *dst, UINT dst_sub,
                                                         UINT dx, UINT dy, UINT dz, ID3D11Resource *src, UINT src_sub,
                                                         const D3D11_BOX *box) {
    struct mock_context *c = ctx_from_i(iface);
    (void)dst_sub; (void)dx; (void)dy; (void)dz;
    c->copy_calls++;
    c->last_copy_dst = dst;
    c->last_copy_src = src;
    c->last_copy_src_sub = src_sub;
    c->last_had_box = box != NULL;
    if (box) c->last_box = *box;
}
static void STDMETHODCALLTYPE mc_resolve_subresource(ID3D11DeviceContext *iface, ID3D11Resource *dst, UINT dst_sub,
                                                      ID3D11Resource *src, UINT src_sub, DXGI_FORMAT fmt) {
    struct mock_context *c = ctx_from_i(iface);
    (void)dst_sub;
    c->resolve_calls++;
    c->last_resolve_dst = dst;
    c->last_resolve_src = src;
    c->last_resolve_src_sub = src_sub;
    c->last_resolve_fmt = fmt;
}
static void STDMETHODCALLTYPE mc_flush(ID3D11DeviceContext *iface) { ctx_from_i(iface)->flush_calls++; }
static HRESULT STDMETHODCALLTYPE mc4_qi(ID3D11DeviceContext4 *iface, REFIID riid, void **out) { return mc_qi(&ctx_from_4(iface)->ctx, riid, out); }
static ULONG STDMETHODCALLTYPE mc4_addref(ID3D11DeviceContext4 *iface) { return mc_addref(&ctx_from_4(iface)->ctx); }
static ULONG STDMETHODCALLTYPE mc4_release(ID3D11DeviceContext4 *iface) { return mc_release(&ctx_from_4(iface)->ctx); }
static HRESULT STDMETHODCALLTYPE mc4_signal(ID3D11DeviceContext4 *iface, ID3D11Fence *f, UINT64 v) { (void)iface; (void)f; (void)v; return S_OK; }
static HRESULT STDMETHODCALLTYPE mc4_wait(ID3D11DeviceContext4 *iface, ID3D11Fence *f, UINT64 v) {
    struct mock_context *c = ctx_from_4(iface);
    c->gpu_wait_calls++;
    c->last_wait_fence = f;
    c->last_wait_val = v;
    return S_OK;
}
#ifdef _WIN32
static ID3D11DeviceContextVtbl g_ctx_vtbl;
static ID3D11DeviceContext4Vtbl g_ctx4_vtbl;
static void init_ctx_vtbls(void) {
    g_ctx_vtbl.QueryInterface = mc_qi; g_ctx_vtbl.AddRef = mc_addref; g_ctx_vtbl.Release = mc_release;
    g_ctx_vtbl.CopySubresourceRegion = mc_copy_subresource_region;
    g_ctx_vtbl.ResolveSubresource = mc_resolve_subresource;
    g_ctx_vtbl.Flush = mc_flush;
    g_ctx4_vtbl.QueryInterface = mc4_qi; g_ctx4_vtbl.AddRef = mc4_addref; g_ctx4_vtbl.Release = mc4_release;
    g_ctx4_vtbl.Signal = mc4_signal; g_ctx4_vtbl.Wait = mc4_wait;
}
#else
static const struct ID3D11DeviceContextVtbl g_ctx_vtbl = { mc_qi, mc_addref, mc_release, mc_copy_subresource_region, mc_resolve_subresource, mc_flush };
static const struct ID3D11DeviceContext4Vtbl g_ctx4_vtbl = { mc4_qi, mc4_addref, mc4_release, mc4_signal, mc4_wait };
static void init_ctx_vtbls(void) {}
#endif

/* --- mock_device --- */
static HRESULT STDMETHODCALLTYPE md_qi(ID3D11Device *iface, REFIID riid, void **out) {
    struct mock_device *d = dev_from_i(iface);
    if (IsEqualGUID(riid, &IID_IUnknown) || IsEqualGUID(riid, &IID_ID3D11Device)) *out = &d->dev;
    else if (IsEqualGUID(riid, &IID_ID3D11Device5)) *out = &d->dev5;
    else { *out = NULL; return E_NOINTERFACE; }
    d->refs++;
    return S_OK;
}
static ULONG STDMETHODCALLTYPE md_addref(ID3D11Device *iface) { return ++dev_from_i(iface)->refs; }
static ULONG STDMETHODCALLTYPE md_release(ID3D11Device *iface) {
    struct mock_device *d = dev_from_i(iface);
    if (--d->refs == 0) {
        if (d->ctx) mc_release(&d->ctx->ctx);
        live_devices--;
        free(d);
        return 0;
    }
    return (ULONG)d->refs;
}
static HRESULT STDMETHODCALLTYPE md_create_tex2d(ID3D11Device *iface, const D3D11_TEXTURE2D_DESC *desc, const void *init, ID3D11Texture2D **out) {
    struct mock_device *d = dev_from_i(iface);
    (void)init;
    d->create_tex_calls++;
    d->last_create_misc_flags = desc->MiscFlags;
    if (d->fail_misc_shared && (desc->MiscFlags & D3D11_RESOURCE_MISC_SHARED))
        return E_FAIL;
    *out = &create_mock_tex(d, desc)->tex;
    return S_OK;
}
static void STDMETHODCALLTYPE md_get_imm_ctx(ID3D11Device *iface, ID3D11DeviceContext **out) {
    struct mock_device *d = dev_from_i(iface);
    *out = &d->ctx->ctx;
    d->ctx->refs++;
}
static HRESULT STDMETHODCALLTYPE md5_qi(ID3D11Device5 *iface, REFIID riid, void **out) { return md_qi(&dev_from_5(iface)->dev, riid, out); }
static ULONG STDMETHODCALLTYPE md5_addref(ID3D11Device5 *iface) { return md_addref(&dev_from_5(iface)->dev); }
static ULONG STDMETHODCALLTYPE md5_release(ID3D11Device5 *iface) { return md_release(&dev_from_5(iface)->dev); }
static HRESULT STDMETHODCALLTYPE md5_create_fence(ID3D11Device5 *iface, UINT64 init, D3D11_FENCE_FLAG flags, REFIID riid, void **out) {
    struct mock_device *d = dev_from_5(iface);
    struct mock_fence *f;
    HRESULT hr;
    (void)flags;
    d->create_fence_calls++;
    if (d->fail_exportable_fence) return E_FAIL;
    f = (struct mock_fence *)calloc(1, sizeof(*f));
    f->fence.lpVtbl = &g_fence_vtbl;
    f->exp_fence.lpVtbl = &g_exp_fence_vtbl;
    f->refs = 1;
    f->completed = init;
    f->handle = ++d->next_fence_handle;
    live_fences++;
    hr = mf_qi(&f->fence, riid, out);
    mf_release(&f->fence);
    return hr;
}
#ifdef _WIN32
static ID3D11DeviceVtbl g_dev_vtbl;
static ID3D11Device5Vtbl g_dev5_vtbl;
static void init_dev_vtbls(void) {
    g_dev_vtbl.QueryInterface = md_qi; g_dev_vtbl.AddRef = md_addref; g_dev_vtbl.Release = md_release;
    g_dev_vtbl.CreateTexture2D = (void *)md_create_tex2d; g_dev_vtbl.GetImmediateContext = md_get_imm_ctx;
    g_dev5_vtbl.QueryInterface = md5_qi; g_dev5_vtbl.AddRef = md5_addref; g_dev5_vtbl.Release = md5_release;
    g_dev5_vtbl.CreateFence = md5_create_fence;
}
#else
static const struct ID3D11DeviceVtbl g_dev_vtbl = { md_qi, md_addref, md_release, md_create_tex2d, md_get_imm_ctx };
static const struct ID3D11Device5Vtbl g_dev5_vtbl = { md5_qi, md5_addref, md5_release, md5_create_fence };
static void init_dev_vtbls(void) {}
#endif

static struct mock_device *create_mock_device(UINT64 tex_base, UINT64 fence_base) {
    struct mock_device *d = (struct mock_device *)calloc(1, sizeof(*d));
    struct mock_context *c = (struct mock_context *)calloc(1, sizeof(*c));
    c->ctx.lpVtbl = &g_ctx_vtbl;
    c->ctx4.lpVtbl = &g_ctx4_vtbl;
    c->refs = 1;
    live_contexts++;
    d->dev.lpVtbl = &g_dev_vtbl;
    d->dev5.lpVtbl = &g_dev5_vtbl;
    d->refs = 1;
    d->ctx = c;
    d->next_tex_handle = tex_base;
    d->next_fence_handle = fence_base;
    live_devices++;
    return d;
}

#ifdef TEST_VRCOMPOSITOR_DXMT_GLUE
typedef void ID3D12DXVKInteropDevice;
typedef void ID3D12DXVKInteropDevice2;
typedef void ID3D12CommandQueue;
typedef struct { void *handle; uint32_t eType, eColorSpace; } w_Texture_t;
typedef struct { float m[3][4]; } w_HmdMatrix34_t;
typedef struct { void *handle; uint32_t eType, eColorSpace; w_HmdMatrix34_t mDeviceToAbsoluteTracking; } w_VRTextureWithPose_t;
typedef struct { float uMin, vMin, uMax, vMax; } VRTextureBounds_t;
enum { TextureType_DirectX = 0, TextureType_DirectX12 = 4, TextureType_Metal = 6 };
enum { Submit_TextureWithPose = 0x08, Submit_TextureWithDepth = 0x10, Submit_TextureWithMotion = 0x200 | 0x08 | 0x10 };
#define TRACE(...) ((void)0)
#define WARN(...) ((void)0)
#include "vrcompositor_manual_dxmt.h"

static void test_vrcompositor_manual_dxmt_glue(void) {
    struct mock_device *dev = create_mock_device(0x3000, 0x7000);
    D3D11_TEXTURE2D_DESC desc = {
        .Width = 2000, .Height = 1000, .MipLevels = 1, .ArraySize = 1,
        .Format = DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = {1, 0},
        .Usage = D3D11_USAGE_DEFAULT, .BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE,
    };
    struct mock_texture *rt = create_mock_tex(dev, &desc);
    struct mock_texture *direct_rt = create_mock_tex(NULL, &desc);

    /* 1. Normal Submit via load_compositor_texture -> bounds cropped, TextureType_Metal, commit on 0 vs non-0 */
    VRTextureBounds_t crop_in = {0.0f, 1.0f, 0.5f, 0.0f};
    const VRTextureBounds_t *bptr = &crop_in;
    w_VRTextureWithPose_t in_pose = {
        .handle = &rt->tex, .eType = TextureType_DirectX, .eColorSpace = 1,
        .mDeviceToAbsoluteTracking = {{{1,0,0,0.5f},{0,1,0,1.5f},{0,0,1,-0.25f}}},
    };
    struct submit_state st = {0};
    uint32_t flags = Submit_TextureWithMotion; /* SubmitWithMotion strips Depth/Motion but keeps Pose */
    w_Texture_t direct_in;
    const w_Texture_t *conv = load_compositor_texture(0, (const w_Texture_t *)&in_pose, &bptr, &flags, &st, ~0u);
    CHECK(conv != NULL && conv->eType == TextureType_Metal && conv->handle == &st.mtdata, "glue copy-ring Metal wrap");
    CHECK(flags == Submit_TextureWithPose, "glue cleared Depth/Motion bits while preserving Pose (%#x)", flags);
    CHECK(st.texture.texture_with_pose.mDeviceToAbsoluteTracking.m[0][3] == 0.5f, "glue preserved pose matrix");
    CHECK(bptr == &st.dxmt_bounds && bptr->uMin == 0.0f && bptr->vMin == 1.0f && bptr->uMax == 1.0f && bptr->vMax == 0.0f,
          "glue rewrote bounds pointer after crop");
    CHECK(st.mtdata.width == 1000 && st.mtdata.signal_event == 0x7001 && st.mtdata.signal_value == 1,
          "glue populated mtdata signal fence %#llx val=%llu", (unsigned long long)st.mtdata.signal_event,
          (unsigned long long)st.mtdata.signal_value);
    /* Failed submit (108) must NOT commit pending_val */
    free_compositor_texture(TextureType_DirectX, &st, 108);
    CHECK(dxmt_ring.eyes[0].slots[0].pending_val == 0 && !dxmt_ring.eyes[0].slots[0].in_flight,
          "glue failed submit kept pending_val=0 (%llu)", (unsigned long long)dxmt_ring.eyes[0].slots[0].pending_val);

    /* Successful submit (0) commits pending_val */
    memset(&st, 0, sizeof(st));
    bptr = &crop_in;
    flags = 0;
    conv = load_compositor_texture(0, (const w_Texture_t *)&in_pose, &bptr, &flags, &st, ~0u);
    CHECK(conv != NULL && st.mtdata.signal_value == 2, "glue retry signal_value=%llu", (unsigned long long)st.mtdata.signal_value);
    free_compositor_texture(TextureType_DirectX, &st, 0);
    CHECK(dxmt_ring.eyes[0].slots[0].pending_val == 2 && !dxmt_ring.eyes[0].slots[0].in_flight,
          "glue ok submit committed pending_val=2 (%llu)", (unsigned long long)dxmt_ring.eyes[0].slots[0].pending_val);

    /* 2. Fallback when GetDevice() == NULL -> direct GetMetalTexture (signal_event=0) */
    memset(&st, 0, sizeof(st));
    memset(&direct_in, 0, sizeof(direct_in));
    direct_in.handle = &direct_rt->tex;
    direct_in.eType = TextureType_DirectX;
    direct_in.eColorSpace = 1;
    bptr = &crop_in;
    conv = load_compositor_texture(1, &direct_in, &bptr, &flags, &st, 1);
    CHECK(conv != NULL && conv->eType == TextureType_Metal && st.mtdata.signal_event == 0 && st.mtdata.signal_value == 0 &&
          st.mtdata.array_index == 1 && direct_rt->exports == 1, "glue direct GetMetalTexture fallback");
    free_compositor_texture(TextureType_DirectX, &st, 0);

    rt->tex.lpVtbl->Release(&rt->tex);
    direct_rt->tex.lpVtbl->Release(&direct_rt->tex);
    dev->dev.lpVtbl->Release(&dev->dev);
    free_compositor_data_dxmt();
    CHECK(live_textures == 0 && live_fences == 0 && live_devices == 0 && live_contexts == 0,
          "glue cleanup leaks: tex=%d fence=%d dev=%d ctx=%d", live_textures, live_fences, live_devices, live_contexts);
}
#else
static void test_vrcompositor_manual_dxmt_glue(void) {}
#endif

int main(void) {
    struct dxmt_copy_ring ring;
    struct mock_device *dev, *dev2;
    D3D11_TEXTURE2D_DESC eye_desc = {
        .Width = 1024, .Height = 1024, .MipLevels = 1, .ArraySize = 1,
        .Format = DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc = {1, 0},
        .Usage = D3D11_USAGE_DEFAULT, .BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE,
    };
    D3D11_TEXTURE2D_DESC wide_desc, msaa_desc, odd_desc;
    struct mock_texture *src_l, *src_r, *wide_tex, *msaa_tex, *odd_tex, *src2;
    struct dxmt_acquire_result acq, acq2;
    int frame, i, textures_before_resize;
    uint32_t eye, oldest_idx;
    ID3D11Fence *oldest_fence;
    UINT64 oldest_pending, prev_p, retired_val;
    BOOL ok5;
    unsigned waits_before;
    float flipped_left[4] = {0.0f, 1.0f, 0.5f, 0.0f};
    float right_half[4] = {0.5f, 0.0f, 1.0f, 1.0f};
    struct mock_fence *retired_f;

    init_ctx_vtbls();
    init_dev_vtbls();

    memset(&ring, 0, sizeof(ring));
    dev = create_mock_device(0x1000, 0x5000);
    src_l = create_mock_tex(dev, &eye_desc);
    src_r = create_mock_tex(dev, &eye_desc);

    /* 1. Steady-state K=4 cycling: 0 Flush splits, 0 CPU waits, 0 GPU Waits */
    for (frame = 0; frame < 12; frame++) {
        for (eye = 0; eye < 2; eye++) {
            struct mock_texture *src = eye ? src_r : src_l;
            BOOL ok = dxmt_copy_ring_acquire(&ring, eye, (IUnknown *)&src->tex, NULL, ~0u, &acq);
            CHECK(ok, "steady acquire failed frame %d eye %u", frame, eye);
            CHECK(acq.used_ring && acq.mtdata.size == sizeof(struct svr_metal_texture), "mtdata size");
            CHECK(acq.mtdata.signal_event != 0 && acq.mtdata.signal_value == (UINT64)(frame + 1),
                  "signal value %llu", (unsigned long long)acq.mtdata.signal_value);
            dxmt_copy_ring_commit(&ring, &acq, 0);
            /* simulate wmtr_vr GPU completion before slot wraps at frame+4 */
            fence_from_i(ring.eyes[eye].slots[acq.slot_idx].fence)->completed = acq.next_val;
        }
    }
    CHECK(dev->create_tex_calls == 8 && dev->create_fence_calls == 8,
          "lazy K=4 per eye: tex %u fence %u", dev->create_tex_calls, dev->create_fence_calls);
    CHECK(dev->ctx->flush_calls == 0, "0 Flush splits, got %u", dev->ctx->flush_calls);
    CHECK(dev->ctx->gpu_wait_calls == 0, "0 GPU waits in steady state, got %u", dev->ctx->gpu_wait_calls);
    CHECK(dev->ctx->copy_calls == 24 && !dev->ctx->last_had_box, "24 whole-texture copies");
    for (i = 0; i < 4; i++) {
        CHECK(fence_from_i(ring.eyes[0].slots[i].fence)->set_event_calls == 0, "0 CPU waits");
    }

    /* 2. All-4-slots busy -> GPU ctx4->Wait on oldest slot (still 0 CPU waits) */
    for (i = 0; i < 4; i++) {
        BOOL ok = dxmt_copy_ring_acquire(&ring, 0, (IUnknown *)&src_l->tex, NULL, ~0u, &acq);
        CHECK(ok, "fill slot %d", i);
        dxmt_copy_ring_commit(&ring, &acq, 0);
        /* do NOT advance completed */
    }
    CHECK(dev->ctx->gpu_wait_calls == 0, "no wait while filling 4 busy slots");
    oldest_idx = ring.eyes[0].cursor;
    oldest_fence = ring.eyes[0].slots[oldest_idx].fence;
    oldest_pending = ring.eyes[0].slots[oldest_idx].pending_val;
    ok5 = dxmt_copy_ring_acquire(&ring, 0, (IUnknown *)&src_l->tex, NULL, ~0u, &acq);
    CHECK(ok5 && acq.slot_idx == oldest_idx, "5th submit picks oldest busy slot");
    CHECK(dev->ctx->gpu_wait_calls == 1 && dev->ctx->last_wait_fence == oldest_fence &&
          dev->ctx->last_wait_val == oldest_pending, "ctx4->Wait on oldest slot fence/pending_val");

    /* 3. Commit pending_val ONLY when Submit returns VRCompositorError_None (0):
     *    error return preserves prior pending_val instead of committing acq.next_val */
    dxmt_copy_ring_commit(&ring, &acq, 108 /* VRCompositorError_DoNotHaveFocus */);
    CHECK(ring.eyes[0].slots[oldest_idx].pending_val == oldest_pending, "failed submit must not commit next_val");
    /* Now complete all 4 eye-0 slots and test free-slot failure leaves pending_val completed */
    for (i = 0; i < 4; i++) {
        fence_from_i(ring.eyes[0].slots[i].fence)->completed = ring.eyes[0].slots[i].pending_val;
    }
    waits_before = dev->ctx->gpu_wait_calls;
    CHECK(dxmt_copy_ring_acquire(&ring, 0, (IUnknown *)&src_l->tex, NULL, ~0u, &acq), "acquire free slot");
    prev_p = ring.eyes[0].slots[acq.slot_idx].pending_val;
    dxmt_copy_ring_commit(&ring, &acq, 108);
    CHECK(ring.eyes[0].slots[acq.slot_idx].pending_val == prev_p, "failed submit keeps completed pending_val");
    CHECK(dxmt_copy_ring_acquire(&ring, 0, (IUnknown *)&src_l->tex, NULL, ~0u, &acq2), "re-acquire same free slot");
    CHECK(acq2.slot_idx == acq.slot_idx && dev->ctx->gpu_wait_calls == waits_before, "still free with 0 GPU waits");
    dxmt_copy_ring_commit(&ring, &acq2, 0);
    fence_from_i(ring.eyes[0].slots[acq2.slot_idx].fence)->completed = acq2.next_val;

    /* 4. Sub-rect crop via CopySubresourceRegion (double-wide flipped left half) */
    wide_desc = eye_desc;
    wide_desc.Width = 2000; wide_desc.Height = 1000;
    wide_tex = create_mock_tex(dev, &wide_desc);
    CHECK(dxmt_copy_ring_acquire(&ring, 1, (IUnknown *)&wide_tex->tex, flipped_left, ~0u, &acq), "crop acquire");
    CHECK(acq.mtdata.width == 1000 && acq.mtdata.height == 1000, "cropped dimensions %ux%u", acq.mtdata.width, acq.mtdata.height);
    CHECK(acq.bounds_cropped && acq.cropped_bounds[0] == 0.0f && acq.cropped_bounds[1] == 1.0f &&
          acq.cropped_bounds[2] == 1.0f && acq.cropped_bounds[3] == 0.0f, "cropped bounds preserve Y-flip");
    CHECK(dev->ctx->last_had_box && dev->ctx->last_box.left == 0 && dev->ctx->last_box.top == 0 &&
          dev->ctx->last_box.right == 1000 && dev->ctx->last_box.bottom == 1000, "CopySubresourceRegion box");
    dxmt_copy_ring_commit(&ring, &acq, 0);
    /* Remember 1000x1000 eye-1 slot is STILL pending (completed=0 < pending_val) -> test retired list next! */
    retired_f = fence_from_i(ring.eyes[1].slots[acq.slot_idx].fence);
    retired_val = acq.next_val;
    /* 5. Array slice + MSAA ResolveSubresource + typeless format -> retires old pending eye-1 slot without freeing yet */
    msaa_desc = eye_desc;
    msaa_desc.Width = 1600; msaa_desc.Height = 1200;
    msaa_desc.ArraySize = 2;
    msaa_desc.SampleDesc.Count = 4;
    msaa_desc.Format = DXGI_FORMAT_R8G8B8A8_TYPELESS;
    msaa_tex = create_mock_tex(dev, &msaa_desc);
    textures_before_resize = live_textures;
    CHECK(dxmt_copy_ring_acquire(&ring, 1, (IUnknown *)&msaa_tex->tex, flipped_left, 1, &acq), "MSAA acquire");
    CHECK(dev->ctx->resolve_calls == 1 && dev->ctx->last_resolve_src_sub == 1 &&
          dev->ctx->last_resolve_fmt == DXGI_FORMAT_R8G8B8A8_UNORM, "ResolveSubresource slice & format");
    CHECK(!acq.bounds_cropped, "MSAA preserves original bounds");
    CHECK(acq.mtdata.sample_count == 1 && acq.mtdata.dxgi_format == DXGI_FORMAT_R8G8B8A8_UNORM &&
          acq.mtdata.array_size == 1 && acq.mtdata.array_index == 0, "resolved single-sample export");
    CHECK(ring.retired != NULL, "pending old slot moved to retired list");
    CHECK(live_textures == textures_before_resize + 1, "retired pending texture kept alive (%d vs %d)",
          live_textures, textures_before_resize + 1);
    dxmt_copy_ring_commit(&ring, &acq, 0);
    fence_from_i(ring.eyes[1].slots[acq.slot_idx].fence)->completed = acq.next_val;

    /* Once retired fence completes, next acquire drains and frees retired slot (on eye 0, all 4 slots already allocated) */
    retired_f->completed = retired_val;
    CHECK(dxmt_copy_ring_acquire(&ring, 0, (IUnknown *)&src_l->tex, NULL, ~0u, &acq), "acquire after retire");
    CHECK(ring.retired == NULL, "completed retired slot drained and released");
    CHECK(live_textures == textures_before_resize, "retired slot texture freed (%d vs %d)",
          live_textures, textures_before_resize);
    dxmt_copy_ring_commit(&ring, &acq, 0);

    /* 6. R10G10B10A2_TYPELESS -> UNORM, R16G16B16A16_FLOAT passthrough, and odd-width crop rounding */
    CHECK(dxmt_resolve_copy_format(DXGI_FORMAT_R10G10B10A2_TYPELESS) == DXGI_FORMAT_R10G10B10A2_UNORM,
          "R10G10B10A2_TYPELESS resolves to UNORM");
    CHECK(dxmt_resolve_copy_format(DXGI_FORMAT_R16G16B16A16_FLOAT) == DXGI_FORMAT_R16G16B16A16_FLOAT,
          "R16G16B16A16_FLOAT passthrough");
    odd_desc = eye_desc;
    odd_desc.Width = 1001; odd_desc.Height = 1001;
    odd_desc.Format = DXGI_FORMAT_R10G10B10A2_TYPELESS;
    odd_tex = create_mock_tex(dev, &odd_desc);
    CHECK(dxmt_copy_ring_acquire(&ring, 0, (IUnknown *)&odd_tex->tex, right_half, ~0u, &acq), "odd-width crop acquire");
    CHECK(acq.mtdata.width == 500 && acq.mtdata.height == 1001 && acq.mtdata.dxgi_format == DXGI_FORMAT_R10G10B10A2_UNORM,
          "odd-width cropped=%ux%u fmt=%u", acq.mtdata.width, acq.mtdata.height, acq.mtdata.dxgi_format);
    CHECK(dev->ctx->last_box.left == 501 && dev->ctx->last_box.right == 1001,
          "odd-width CopySubresourceRegion box %u..%u", dev->ctx->last_box.left, dev->ctx->last_box.right);
    dxmt_copy_ring_commit(&ring, &acq, 0);
    fence_from_i(ring.eyes[0].slots[acq.slot_idx].fence)->completed = acq.next_val;
    odd_tex->tex.lpVtbl->Release(&odd_tex->tex);

    /* 7. Verify SHARED MiscFlags + device switch retires pending slots instead of UAF + MISC_SHARED fallback */
    CHECK((tex_from_i(ring.eyes[0].slots[0].tex)->desc.MiscFlags & D3D11_RESOURCE_MISC_SHARED) != 0,
          "copy-ring slot created with D3D11_RESOURCE_MISC_SHARED");
    CHECK(dxmt_copy_ring_acquire(&ring, 0, (IUnknown *)&src_l->tex, NULL, ~0u, &acq), "pre-switch pending acquire");
    dxmt_copy_ring_commit(&ring, &acq, 0);
    retired_f = fence_from_i(ring.eyes[0].slots[acq.slot_idx].fence);
    retired_val = acq.next_val;
    textures_before_resize = live_textures;

    dev2 = create_mock_device(0x2000, 0x6000);
    dev2->fail_misc_shared = TRUE;
    src2 = create_mock_tex(dev2, &eye_desc);
    CHECK(dxmt_copy_ring_acquire(&ring, 0, (IUnknown *)&src2->tex, NULL, ~0u, &acq), "device switch acquire");
    CHECK(ring.device == &dev2->dev, "ring switched to new device");
    CHECK(ring.retired != NULL, "device switch kept pending old slot retired instead of freeing early");
    CHECK(tex_from_i(ring.eyes[0].slots[acq.slot_idx].tex)->desc.MiscFlags == 0,
          "device switch fallback to MiscFlags=0 when MISC_SHARED fails");

    /* Complete old retired fence; fill remaining 3 slots, then verify lost-device ~(UINT64)0 on slot 0 completes without GPU wait */
    fence_from_i(ring.eyes[0].slots[acq.slot_idx].fence)->completed = ~(UINT64)0;
    dxmt_copy_ring_commit(&ring, &acq, 0);
    for (i = 0; i < 3; i++) {
        CHECK(dxmt_copy_ring_acquire(&ring, 0, (IUnknown *)&src2->tex, NULL, ~0u, &acq2), "fill dev2 slot");
        dxmt_copy_ring_commit(&ring, &acq2, 0);
    }
    textures_before_resize = live_textures;
    retired_f->completed = retired_val;
    waits_before = dev2->ctx->gpu_wait_calls;
    CHECK(dxmt_copy_ring_acquire(&ring, 0, (IUnknown *)&src2->tex, NULL, ~0u, &acq2), "reacquire with ~(UINT64)0 fence");
    CHECK(acq2.slot_idx == acq.slot_idx && dev2->ctx->gpu_wait_calls == waits_before,
          "lost-device sentinel ~(UINT64)0 treated as completed with 0 GPU waits");
    CHECK(live_textures == textures_before_resize - 1,
          "retired pre-switch slot drained once completed (%d vs %d)", live_textures, textures_before_resize - 1);
    dxmt_copy_ring_commit(&ring, &acq2, 0);
    for (i = 0; i < 4; i++)
        if (ring.eyes[0].slots[i].fence)
            fence_from_i(ring.eyes[0].slots[i].fence)->completed = ring.eyes[0].slots[i].pending_val;

    src_l->tex.lpVtbl->Release(&src_l->tex);
    src_r->tex.lpVtbl->Release(&src_r->tex);
    wide_tex->tex.lpVtbl->Release(&wide_tex->tex);
    msaa_tex->tex.lpVtbl->Release(&msaa_tex->tex);
    src2->tex.lpVtbl->Release(&src2->tex);
    dev->dev.lpVtbl->Release(&dev->dev);
    dev2->dev.lpVtbl->Release(&dev2->dev);
    dxmt_copy_ring_destroy(&ring);

    CHECK(live_textures == 0 && live_fences == 0 && live_devices == 0 && live_contexts == 0,
          "leaks: tex=%d fence=%d dev=%d ctx=%d", live_textures, live_fences, live_devices, live_contexts);
    test_vrcompositor_manual_dxmt_glue();
    printf("%s: %d checks, %d failures\n", failures ? "FAIL" : "PASS", checks, failures);
    return failures ? 1 : 0;
}
