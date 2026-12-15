/*
 * Test for patches/0001 + 0002: D3D11 textures implementing DXMT's IMTLD3D11ExportableTexture submitted
 * through Proton's vrclient_x64.dll exercise the K=4 copy ring (dxmt_copy_ring_acquire/commit, CopySubresourceRegion
 * crop, MSAA ResolveSubresource, _TYPELESS format resolve, ID3D11Fence / IMTLD3D11ExportableFence, and
 * free_compositor_data_dxmt on cleanup), plus fallback to direct GetMetalTexture when GetDevice() == NULL,
 * while non-DXMT textures still route to DXVK.
 *
 *   vrclient_dxmt_test.exe [IVRCompositor_0NN [frames [manual-registry]]]
 *
 * This library is free software; you can redistribute it and/or modify it under the terms of the GNU Lesser
 * General Public License as published by the Free Software Foundation; either version 2.1 of the License, or
 * (at your option) any later version.
 */
#define COBJMACROS
#define CINTERFACE
#include <initguid.h>
#include <windows.h>
#include <d3d11_4.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

DEFINE_GUID(IID_IMTLD3D11ExportableTexture, 0xad6245d1, 0x3a11, 0x4dd6, 0x87,0xb7, 0x7a,0x58,0x04,0x8b,0x55,0xd3);
DEFINE_GUID(IID_IMTLD3D11ExportableFence,   0xfd549674, 0x9002, 0x4316, 0xaa,0x4e, 0x4d,0xcd,0xab,0x3c,0xcc,0x7b);

static int checks, failures;
#define CHECK(cond, ...) \
    do { checks++; if (!(cond)) { failures++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

/* OpenVR, as seen through vrclient_x64.dll: C++ interfaces, this in rcx */
struct iface { void **vtbl; };
struct texture { void *handle; int32_t type; int32_t color_space; };
struct bounds { float u_min, v_min, u_max, v_max; };
enum { TextureType_DirectX = 0, ColorSpace_Gamma = 1, VRApplication_Scene = 1 };
#define CALL(type, obj, slot) ((type)((struct iface *)(obj))->vtbl[slot])
typedef int (*core_init_fn)(void *, int, const char *);
typedef void (*core_cleanup_fn)(void *);
typedef void *(*core_get_iface_fn)(void *, const char *, int *);
typedef int (*wait_get_poses_fn)(void *, void *, uint32_t, void *, uint32_t);
typedef int (*submit_fn)(void *, int, const struct texture *, const struct bounds *, int);
typedef int (*submit_array_fn)(void *, int, const struct texture *, uint32_t, const struct bounds *, int);
enum { CORE_INIT = 0, CORE_CLEANUP = 1, CORE_GET_IFACE = 3, COMP_WAIT_GET_POSES = 2, COMP_SUBMIT = 5, COMP_SUBMIT_ARRAY = 6 };

typedef struct IMTLD3D11ExportableTexture IMTLD3D11ExportableTexture;
typedef struct IMTLD3D11ExportableTextureVtbl
{
    HRESULT (STDMETHODCALLTYPE *QueryInterface)(IMTLD3D11ExportableTexture *, REFIID, void **);
    ULONG (STDMETHODCALLTYPE *AddRef)(IMTLD3D11ExportableTexture *);
    ULONG (STDMETHODCALLTYPE *Release)(IMTLD3D11ExportableTexture *);
    HRESULT (STDMETHODCALLTYPE *GetMetalTexture)(IMTLD3D11ExportableTexture *, UINT64 *, UINT64 *, UINT64 *);
} IMTLD3D11ExportableTextureVtbl;
struct IMTLD3D11ExportableTexture { const IMTLD3D11ExportableTextureVtbl *lpVtbl; };

typedef struct IMTLD3D11ExportableFence IMTLD3D11ExportableFence;
typedef struct IMTLD3D11ExportableFenceVtbl
{
    HRESULT (STDMETHODCALLTYPE *QueryInterface)(IMTLD3D11ExportableFence *, REFIID, void **);
    ULONG (STDMETHODCALLTYPE *AddRef)(IMTLD3D11ExportableFence *);
    ULONG (STDMETHODCALLTYPE *Release)(IMTLD3D11ExportableFence *);
    HRESULT (STDMETHODCALLTYPE *GetMetalSharedEvent)(IMTLD3D11ExportableFence *, UINT64 *);
} IMTLD3D11ExportableFenceVtbl;
struct IMTLD3D11ExportableFence { const IMTLD3D11ExportableFenceVtbl *lpVtbl; };

struct fake_device;

struct fake_fence
{
    ID3D11Fence fence;
    IMTLD3D11ExportableFence exp_fence;
    LONG refs;
    struct fake_device *dev;
    UINT64 handle, completed, last_exported_val;
};

struct fake_texture
{
    ID3D11Texture2D texture2d;
    IMTLD3D11ExportableTexture exportable_iface;
    BOOL exportable, heap_owned;
    LONG refs;
    struct fake_device *dev;
    UINT64 handle, event, value;
    D3D11_TEXTURE2D_DESC desc;
    unsigned int exports, other_queries;
};

struct fake_context
{
    ID3D11DeviceContext ctx;
    ID3D11DeviceContext4 ctx4;
    LONG refs;
    unsigned int copy_calls, resolve_calls, flush_calls, gpu_wait_calls;
    BOOL last_had_box;
    D3D11_BOX last_box;
    UINT last_resolve_sub;
    DXGI_FORMAT last_resolve_fmt;
};

struct fake_device
{
    ID3D11Device dev;
    ID3D11Device5 dev5;
    LONG refs;
    struct fake_context *ctx;
    UINT64 next_tex_handle, next_fence_handle;
    unsigned int create_tex_calls, create_fence_calls, live_ring_textures, live_fences, ring_slot_exports;
    struct fake_fence *fences[32];
    unsigned int num_fences;
};

static struct fake_fence *fence_from_i(ID3D11Fence *f) { return CONTAINING_RECORD(f, struct fake_fence, fence); }
static struct fake_fence *fence_from_exp(IMTLD3D11ExportableFence *f) { return CONTAINING_RECORD(f, struct fake_fence, exp_fence); }
static struct fake_texture *from_texture2d(ID3D11Texture2D *iface) { return CONTAINING_RECORD(iface, struct fake_texture, texture2d); }
static struct fake_texture *from_exportable(IMTLD3D11ExportableTexture *iface) { return CONTAINING_RECORD(iface, struct fake_texture, exportable_iface); }
static struct fake_context *ctx_from_i(ID3D11DeviceContext *c) { return CONTAINING_RECORD(c, struct fake_context, ctx); }
static struct fake_context *ctx_from_4(ID3D11DeviceContext4 *c) { return CONTAINING_RECORD(c, struct fake_context, ctx4); }
static struct fake_device *dev_from_i(ID3D11Device *d) { return CONTAINING_RECORD(d, struct fake_device, dev); }
static struct fake_device *dev_from_5(ID3D11Device5 *d) { return CONTAINING_RECORD(d, struct fake_device, dev5); }

/* --- fake_fence --- */
static HRESULT STDMETHODCALLTYPE fn_QueryInterface(ID3D11Fence *iface, REFIID riid, void **out)
{
    struct fake_fence *f = fence_from_i(iface);
    if (IsEqualGUID(riid, &IID_IUnknown) || IsEqualGUID(riid, &IID_ID3D11DeviceChild) || IsEqualGUID(riid, &IID_ID3D11Fence))
        *out = &f->fence;
    else if (IsEqualGUID(riid, &IID_IMTLD3D11ExportableFence))
        *out = &f->exp_fence;
    else { *out = NULL; return E_NOINTERFACE; }
    InterlockedIncrement(&f->refs);
    return S_OK;
}
static ULONG STDMETHODCALLTYPE fn_AddRef(ID3D11Fence *iface) { return InterlockedIncrement(&fence_from_i(iface)->refs); }
static ULONG STDMETHODCALLTYPE fn_Release(ID3D11Fence *iface)
{
    struct fake_fence *f = fence_from_i(iface);
    ULONG r = InterlockedDecrement(&f->refs);
    if (r == 0) {
        if (f->dev) f->dev->live_fences--;
        free(f);
    }
    return r;
}
static UINT64 STDMETHODCALLTYPE fn_GetCompletedValue(ID3D11Fence *iface) { return fence_from_i(iface)->completed; }
static HRESULT STDMETHODCALLTYPE fn_SetEventOnCompletion(ID3D11Fence *iface, UINT64 v, HANDLE e) { return S_OK; }
static HRESULT STDMETHODCALLTYPE fn_exp_QueryInterface(IMTLD3D11ExportableFence *iface, REFIID riid, void **out)
{
    return fn_QueryInterface(&fence_from_exp(iface)->fence, riid, out);
}
static ULONG STDMETHODCALLTYPE fn_exp_AddRef(IMTLD3D11ExportableFence *iface) { return fn_AddRef(&fence_from_exp(iface)->fence); }
static ULONG STDMETHODCALLTYPE fn_exp_Release(IMTLD3D11ExportableFence *iface) { return fn_Release(&fence_from_exp(iface)->fence); }
static HRESULT STDMETHODCALLTYPE fn_GetMetalSharedEvent(IMTLD3D11ExportableFence *iface, UINT64 *out)
{
    *out = fence_from_exp(iface)->handle;
    return S_OK;
}
static ID3D11FenceVtbl fence_vtbl = {
    .QueryInterface = fn_QueryInterface,
    .AddRef = fn_AddRef,
    .Release = fn_Release,
    .GetCompletedValue = fn_GetCompletedValue,
    .SetEventOnCompletion = fn_SetEventOnCompletion,
};
static const IMTLD3D11ExportableFenceVtbl exp_fence_vtbl = {
    fn_exp_QueryInterface, fn_exp_AddRef, fn_exp_Release, fn_GetMetalSharedEvent,
};

/* --- fake_texture --- */
static HRESULT STDMETHODCALLTYPE tex_QueryInterface(ID3D11Texture2D *iface, REFIID riid, void **out)
{
    struct fake_texture *t = from_texture2d(iface);
    if (IsEqualGUID(riid, &IID_IUnknown) || IsEqualGUID(riid, &IID_ID3D11DeviceChild) ||
        IsEqualGUID(riid, &IID_ID3D11Resource) || IsEqualGUID(riid, &IID_ID3D11Texture2D))
        *out = &t->texture2d;
    else if (t->exportable && IsEqualGUID(riid, &IID_IMTLD3D11ExportableTexture))
        *out = &t->exportable_iface;
    else
    {
        if (!IsEqualGUID(riid, &IID_IMTLD3D11ExportableTexture)) t->other_queries++;
        *out = NULL;
        return E_NOINTERFACE;
    }
    InterlockedIncrement(&t->refs);
    return S_OK;
}
static ULONG STDMETHODCALLTYPE tex_AddRef(ID3D11Texture2D *iface) { return InterlockedIncrement(&from_texture2d(iface)->refs); }
static ULONG STDMETHODCALLTYPE tex_Release(ID3D11Texture2D *iface)
{
    struct fake_texture *t = from_texture2d(iface);
    ULONG r = InterlockedDecrement(&t->refs);
    if (r == 0 && t->heap_owned)
    {
        if (t->dev) t->dev->live_ring_textures--;
        free(t);
    }
    return r;
}
static void STDMETHODCALLTYPE tex_GetDevice(ID3D11Texture2D *iface, ID3D11Device **device)
{
    struct fake_texture *t = from_texture2d(iface);
    *device = t->dev ? &t->dev->dev : NULL;
    if (*device) (*device)->lpVtbl->AddRef(*device);
}
static HRESULT STDMETHODCALLTYPE tex_GetPrivateData(ID3D11Texture2D *iface, REFGUID guid, UINT *size, void *data) { return E_NOTIMPL; }
static HRESULT STDMETHODCALLTYPE tex_SetPrivateData(ID3D11Texture2D *iface, REFGUID guid, UINT size, const void *data) { return E_NOTIMPL; }
static HRESULT STDMETHODCALLTYPE tex_SetPrivateDataInterface(ID3D11Texture2D *iface, REFGUID guid, const IUnknown *data) { return E_NOTIMPL; }
static void STDMETHODCALLTYPE tex_GetType(ID3D11Texture2D *iface, D3D11_RESOURCE_DIMENSION *type) { *type = D3D11_RESOURCE_DIMENSION_TEXTURE2D; }
static void STDMETHODCALLTYPE tex_SetEvictionPriority(ID3D11Texture2D *iface, UINT priority) {}
static UINT STDMETHODCALLTYPE tex_GetEvictionPriority(ID3D11Texture2D *iface) { return 0; }
static void STDMETHODCALLTYPE tex_GetDesc(ID3D11Texture2D *iface, D3D11_TEXTURE2D_DESC *desc) { *desc = from_texture2d(iface)->desc; }
static ID3D11Texture2DVtbl texture2d_vtbl =
{
    tex_QueryInterface, tex_AddRef, tex_Release, tex_GetDevice, tex_GetPrivateData, tex_SetPrivateData,
    tex_SetPrivateDataInterface, tex_GetType, tex_SetEvictionPriority, tex_GetEvictionPriority, tex_GetDesc,
};

static HRESULT STDMETHODCALLTYPE exp_QueryInterface(IMTLD3D11ExportableTexture *iface, REFIID riid, void **out)
{
    return tex_QueryInterface(&from_exportable(iface)->texture2d, riid, out);
}
static ULONG STDMETHODCALLTYPE exp_AddRef(IMTLD3D11ExportableTexture *iface) { return InterlockedIncrement(&from_exportable(iface)->refs); }
static ULONG STDMETHODCALLTYPE exp_Release(IMTLD3D11ExportableTexture *iface) { return tex_Release(&from_exportable(iface)->texture2d); }
static HRESULT STDMETHODCALLTYPE exp_GetMetalTexture(IMTLD3D11ExportableTexture *iface, UINT64 *texture, UINT64 *event, UINT64 *value)
{
    struct fake_texture *t = from_exportable(iface);
    t->exports++;
    if (t->heap_owned && t->dev) t->dev->ring_slot_exports++;
    *texture = t->handle;
    *event = t->event;
    *value = ++t->value;
    return S_OK;
}
static const IMTLD3D11ExportableTextureVtbl exportable_vtbl = { exp_QueryInterface, exp_AddRef, exp_Release, exp_GetMetalTexture };

/* --- fake_context --- */
static HRESULT STDMETHODCALLTYPE ctx_QueryInterface(ID3D11DeviceContext *iface, REFIID riid, void **out)
{
    struct fake_context *c = ctx_from_i(iface);
    if (IsEqualGUID(riid, &IID_IUnknown) || IsEqualGUID(riid, &IID_ID3D11DeviceChild) || IsEqualGUID(riid, &IID_ID3D11DeviceContext))
        *out = &c->ctx;
    else if (IsEqualGUID(riid, &IID_ID3D11DeviceContext4))
        *out = &c->ctx4;
    else { *out = NULL; return E_NOINTERFACE; }
    InterlockedIncrement(&c->refs);
    return S_OK;
}
static ULONG STDMETHODCALLTYPE ctx_AddRef(ID3D11DeviceContext *iface) { return InterlockedIncrement(&ctx_from_i(iface)->refs); }
static ULONG STDMETHODCALLTYPE ctx_Release(ID3D11DeviceContext *iface) { return InterlockedDecrement(&ctx_from_i(iface)->refs); }
static void STDMETHODCALLTYPE ctx_CopySubresourceRegion(ID3D11DeviceContext *iface, ID3D11Resource *dst, UINT dst_sub,
                                                        UINT dx, UINT dy, UINT dz, ID3D11Resource *src, UINT src_sub,
                                                        const D3D11_BOX *box)
{
    struct fake_context *c = ctx_from_i(iface);
    c->copy_calls++;
    c->last_had_box = box != NULL;
    if (box) c->last_box = *box;
}
static void STDMETHODCALLTYPE ctx_ResolveSubresource(ID3D11DeviceContext *iface, ID3D11Resource *dst, UINT dst_sub,
                                                     ID3D11Resource *src, UINT src_sub, DXGI_FORMAT fmt)
{
    struct fake_context *c = ctx_from_i(iface);
    c->resolve_calls++;
    c->last_resolve_sub = src_sub;
    c->last_resolve_fmt = fmt;
}
static void STDMETHODCALLTYPE ctx_Flush(ID3D11DeviceContext *iface) { ctx_from_i(iface)->flush_calls++; }
static HRESULT STDMETHODCALLTYPE ctx4_QueryInterface(ID3D11DeviceContext4 *iface, REFIID riid, void **out)
{
    return ctx_QueryInterface(&ctx_from_4(iface)->ctx, riid, out);
}
static ULONG STDMETHODCALLTYPE ctx4_AddRef(ID3D11DeviceContext4 *iface) { return ctx_AddRef(&ctx_from_4(iface)->ctx); }
static ULONG STDMETHODCALLTYPE ctx4_Release(ID3D11DeviceContext4 *iface) { return ctx_Release(&ctx_from_4(iface)->ctx); }
static HRESULT STDMETHODCALLTYPE ctx4_Signal(ID3D11DeviceContext4 *iface, ID3D11Fence *f, UINT64 v) { return S_OK; }
static HRESULT STDMETHODCALLTYPE ctx4_Wait(ID3D11DeviceContext4 *iface, ID3D11Fence *f, UINT64 v)
{
    struct fake_context *c = ctx_from_4(iface);
    c->gpu_wait_calls++;
    if (f) fence_from_i(f)->completed = v;
    return S_OK;
}
static ID3D11DeviceContextVtbl ctx_vtbl = {
    .QueryInterface = ctx_QueryInterface,
    .AddRef = ctx_AddRef,
    .Release = ctx_Release,
    .CopySubresourceRegion = ctx_CopySubresourceRegion,
    .ResolveSubresource = ctx_ResolveSubresource,
    .Flush = ctx_Flush,
};
static ID3D11DeviceContext4Vtbl ctx4_vtbl = {
    .QueryInterface = ctx4_QueryInterface,
    .AddRef = ctx4_AddRef,
    .Release = ctx4_Release,
    .Signal = ctx4_Signal,
    .Wait = ctx4_Wait,
};

/* --- fake_device --- */
static HRESULT STDMETHODCALLTYPE dev_QueryInterface(ID3D11Device *iface, REFIID riid, void **out)
{
    struct fake_device *d = dev_from_i(iface);
    if (IsEqualGUID(riid, &IID_IUnknown) || IsEqualGUID(riid, &IID_ID3D11Device))
        *out = &d->dev;
    else if (IsEqualGUID(riid, &IID_ID3D11Device5))
        *out = &d->dev5;
    else { *out = NULL; return E_NOINTERFACE; }
    InterlockedIncrement(&d->refs);
    return S_OK;
}
static ULONG STDMETHODCALLTYPE dev_AddRef(ID3D11Device *iface) { return InterlockedIncrement(&dev_from_i(iface)->refs); }
static ULONG STDMETHODCALLTYPE dev_Release(ID3D11Device *iface) { return InterlockedDecrement(&dev_from_i(iface)->refs); }
static HRESULT STDMETHODCALLTYPE dev_CreateTexture2D(ID3D11Device *iface, const D3D11_TEXTURE2D_DESC *desc,
                                                     const D3D11_SUBRESOURCE_DATA *init, ID3D11Texture2D **out)
{
    struct fake_device *d = dev_from_i(iface);
    struct fake_texture *t = calloc(1, sizeof(*t));
    d->create_tex_calls++;
    t->texture2d.lpVtbl = &texture2d_vtbl;
    t->exportable_iface.lpVtbl = &exportable_vtbl;
    t->exportable = TRUE;
    t->heap_owned = TRUE;
    t->refs = 1;
    t->dev = d;
    t->handle = ++d->next_tex_handle;
    t->event = 0x2000;
    t->desc = *desc;
    d->live_ring_textures++;
    *out = &t->texture2d;
    return S_OK;
}
static void STDMETHODCALLTYPE dev_GetImmediateContext(ID3D11Device *iface, ID3D11DeviceContext **out)
{
    struct fake_device *d = dev_from_i(iface);
    *out = &d->ctx->ctx;
    InterlockedIncrement(&d->ctx->refs);
}
static HRESULT STDMETHODCALLTYPE dev5_QueryInterface(ID3D11Device5 *iface, REFIID riid, void **out)
{
    return dev_QueryInterface(&dev_from_5(iface)->dev, riid, out);
}
static ULONG STDMETHODCALLTYPE dev5_AddRef(ID3D11Device5 *iface) { return dev_AddRef(&dev_from_5(iface)->dev); }
static ULONG STDMETHODCALLTYPE dev5_Release(ID3D11Device5 *iface) { return dev_Release(&dev_from_5(iface)->dev); }
static HRESULT STDMETHODCALLTYPE dev5_CreateFence(ID3D11Device5 *iface, UINT64 init, D3D11_FENCE_FLAG flags,
                                                  REFIID riid, void **out)
{
    struct fake_device *d = dev_from_5(iface);
    struct fake_fence *f = calloc(1, sizeof(*f));
    HRESULT hr;
    d->create_fence_calls++;
    f->fence.lpVtbl = &fence_vtbl;
    f->exp_fence.lpVtbl = &exp_fence_vtbl;
    f->refs = 1;
    f->dev = d;
    f->completed = init;
    f->handle = ++d->next_fence_handle;
    d->live_fences++;
    if (d->num_fences < 32) d->fences[d->num_fences++] = f;
    hr = fn_QueryInterface(&f->fence, riid, out);
    fn_Release(&f->fence);
    return hr;
}
static ID3D11DeviceVtbl dev_vtbl = {
    .QueryInterface = dev_QueryInterface,
    .AddRef = dev_AddRef,
    .Release = dev_Release,
    .CreateTexture2D = dev_CreateTexture2D,
    .GetImmediateContext = dev_GetImmediateContext,
};
static ID3D11Device5Vtbl dev5_vtbl = {
    .QueryInterface = dev5_QueryInterface,
    .AddRef = dev5_AddRef,
    .Release = dev5_Release,
    .CreateFence = dev5_CreateFence,
};

static void init_device(struct fake_device *d, struct fake_context *c)
{
    memset(c, 0, sizeof(*c));
    c->ctx.lpVtbl = &ctx_vtbl;
    c->ctx4.lpVtbl = &ctx4_vtbl;
    c->refs = 1;
    memset(d, 0, sizeof(*d));
    d->dev.lpVtbl = &dev_vtbl;
    d->dev5.lpVtbl = &dev5_vtbl;
    d->refs = 1;
    d->ctx = c;
    d->next_tex_handle = 0x3000;
    d->next_fence_handle = 0x4000;
}

static void complete_all_fences(struct fake_device *d, UINT64 val)
{
    unsigned int i;
    for (i = 0; i < d->num_fences; i++)
        if (d->fences[i] && d->fences[i]->completed < val) d->fences[i]->completed = val;
}

static void init_texture(struct fake_texture *t, struct fake_device *dev, BOOL exportable, UINT64 handle, UINT array_size)
{
    memset(t, 0, sizeof(*t));
    t->texture2d.lpVtbl = &texture2d_vtbl;
    t->exportable_iface.lpVtbl = &exportable_vtbl;
    t->exportable = exportable;
    t->refs = 1;
    t->dev = dev;
    t->handle = handle;
    t->event = 0x2000;
    t->desc.Width = 2016;
    t->desc.Height = 2240;
    t->desc.MipLevels = 1;
    t->desc.ArraySize = array_size;
    t->desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    t->desc.SampleDesc.Count = 1;
    t->desc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
}

static DWORD wait_vr_state(void)
{
    DWORD value = 0, size, type, i;
    HKEY key;

    for (i = 0; i < 600; i++, Sleep(50))
    {
        if (RegOpenKeyExA(HKEY_CURRENT_USER, "Software\\Wine\\VR", 0, KEY_READ, &key)) continue;
        size = sizeof(value);
        if (RegQueryValueExA(key, "state", NULL, &type, (BYTE *)&value, &size)) value = 0;
        RegCloseKey(key);
        if (value) break;
    }
    return value;
}

int main(int argc, char **argv)
{
    void *(CDECL *client_core_factory)(const char *, int *);
    BOOL (CDECL *init_registry)(void);
    const char *compositor_version = argc > 1 ? argv[1] : "IVRCompositor_028";
    int frames = argc > 2 ? atoi(argv[2]) : 60, err = -1, i, ok = 0, ret;
    struct fake_context ctx;
    struct fake_device dev;
    struct fake_texture left, right, array, direct_fallback, foreign;
    struct bounds whole = {0, 0, 1, 1}, flipped_half = {0, 1, 0.5f, 0};
    struct texture tex;
    void *core, *compositor;
    static char poses[64 * 128];
    BOOL manual_registry = argc > 3 && !strcmp(argv[3], "manual-registry");
    /* IVRCompositor_029 has GetSubmitTexture before Submit */
    int shift = strcmp(compositor_version, "IVRCompositor_029") >= 0;
    HMODULE vrclient;
    DWORD state;
    HKEY key;

    setvbuf(stdout, NULL, _IONBF, 0);
    if (!(vrclient = LoadLibraryA("vrclient_x64.dll")))
    {
        printf("FAIL: cannot load vrclient_x64.dll, error %lu\n", GetLastError());
        return 2;
    }
    init_registry = (void *)GetProcAddress(vrclient, "vrclient_init_registry");
    client_core_factory = (void *)GetProcAddress(vrclient, "VRClientCoreFactory");
    if (!init_registry || !client_core_factory) { printf("FAIL: vrclient_x64.dll exports\n"); return 2; }

    /* Proton's steam.exe does this once per session; games wait for state 1 */
    if (manual_registry)
    {
        state = 1;
        RegCreateKeyExA(HKEY_CURRENT_USER, "Software\\Wine\\VR", 0, NULL, REG_OPTION_VOLATILE, KEY_ALL_ACCESS, NULL, &key, NULL);
        RegSetValueExA(key, "openvr_vulkan_instance_extensions", 0, REG_SZ, (const BYTE *)"", 1);
        RegSetValueExA(key, "state", 0, REG_DWORD, (const BYTE *)&state, sizeof(state));
        RegCloseKey(key);
    }
    else CHECK(init_registry(), "vrclient_init_registry");
    state = wait_vr_state();
    CHECK(state == 1, "HKCU\\Software\\Wine\\VR state %ld, expected 1", (long)state);
    if (state != 1) goto done;

    core = client_core_factory("IVRClientCore_003", &err);
    CHECK(core != NULL, "IVRClientCore_003, error %d", err);
    if (!core) goto done;
    ret = CALL(core_init_fn, core, CORE_INIT)(core, VRApplication_Scene, NULL);
    CHECK(!ret, "IVRClientCore::Init error %d", ret);
    compositor = CALL(core_get_iface_fn, core, CORE_GET_IFACE)(core, compositor_version, &err);
    CHECK(compositor != NULL, "%s, error %d", compositor_version, err);
    if (!compositor) goto done;

    init_device(&dev, &ctx);
    init_texture(&left, &dev, TRUE, 0x1000, 1);
    init_texture(&right, &dev, TRUE, 0x1001, 1);
    for (i = 0; i < frames; i++)
    {
        ret = CALL(wait_get_poses_fn, compositor, COMP_WAIT_GET_POSES)(compositor, poses, 64, NULL, 0);
        if (ret) { CHECK(0, "WaitGetPoses error %d at frame %d", ret, i); break; }
        /* Hold fence completed=0 for frames 0..3 (0 GPU waits); frame 4 saturates K=4 and triggers ctx4->Wait,
         * then complete earlier fences so steady state runs lock-free. */
        if (i == 4) CHECK(ctx.gpu_wait_calls == 0, "0 waits while filling 4 copy-ring slots (%u)", ctx.gpu_wait_calls);
        if (i >= 5) complete_all_fences(&dev, (UINT64)(i + 1));
        tex.handle = &left.texture2d, tex.type = TextureType_DirectX, tex.color_space = ColorSpace_Gamma;
        ret = CALL(submit_fn, compositor, COMP_SUBMIT + shift)(compositor, 0, &tex, &whole, 0);
        tex.handle = &right.texture2d;
        ret |= CALL(submit_fn, compositor, COMP_SUBMIT + shift)(compositor, 1, &tex, &flipped_half, 0);
        if (i == 4) CHECK(ctx.gpu_wait_calls == 2, "5th submit triggered ctx4->Wait on both eyes (%u)", ctx.gpu_wait_calls);
        if (!ret) ok++;
    }
    CHECK(ok == frames, "submits ok on %d/%d frames", ok, frames);
    CHECK(left.exports == 0 && right.exports == 0, "copy ring must not call GetMetalTexture on source RTs (%u/%u)",
          left.exports, right.exports);
    CHECK(dev.create_tex_calls == (frames >= 4 ? 8u : (unsigned)frames * 2u) &&
          dev.create_fence_calls == dev.create_tex_calls,
          "ring allocations tex=%u fence=%u", dev.create_tex_calls, dev.create_fence_calls);
    CHECK(ctx.copy_calls == (unsigned)frames * 2u && dev.ring_slot_exports == (unsigned)frames * 2u,
          "copy_calls=%u slot_exports=%u", ctx.copy_calls, dev.ring_slot_exports);
    CHECK(ctx.last_had_box && ctx.last_box.right == 1008 && ctx.last_box.bottom == 2240,
          "cropped CopySubresourceRegion box (%u,%u)", ctx.last_box.right, ctx.last_box.bottom);
    CHECK(left.refs == 1 && right.refs == 1, "texture references leaked: %ld/%ld", (long)left.refs, (long)right.refs);
    CHECK(!left.other_queries, "an exportable texture must not be offered to the DXVK path");

    /* Array MSAA + R10G10B10A2_TYPELESS -> resolves via ResolveSubresource into single-sample UNORM slots */
    init_texture(&array, &dev, TRUE, 0x1100, 2);
    array.desc.SampleDesc.Count = 4;
    array.desc.Format = DXGI_FORMAT_R10G10B10A2_TYPELESS;
    complete_all_fences(&dev, (UINT64)(frames + 10));
    CALL(wait_get_poses_fn, compositor, COMP_WAIT_GET_POSES)(compositor, poses, 64, NULL, 0);
    tex.handle = &array.texture2d;
    ret = CALL(submit_array_fn, compositor, COMP_SUBMIT_ARRAY + shift)(compositor, 0, &tex, 1, &whole, 0);
    ret |= CALL(submit_array_fn, compositor, COMP_SUBMIT_ARRAY + shift)(compositor, 1, &tex, 0, &whole, 0);
    CHECK(!ret, "SubmitWithArrayIndex MSAA error %d", ret);
    CHECK(ctx.resolve_calls == 2 && ctx.last_resolve_fmt == DXGI_FORMAT_R10G10B10A2_UNORM &&
          array.exports == 0 && array.refs == 1,
          "array MSAA resolve=%u fmt=%u exports=%u refs=%ld",
          ctx.resolve_calls, ctx.last_resolve_fmt, array.exports, (long)array.refs);

    /* Fallback path: GetDevice() == NULL falls back cleanly to direct GetMetalTexture */
    init_texture(&direct_fallback, NULL, TRUE, 0x1300, 1);
    CALL(wait_get_poses_fn, compositor, COMP_WAIT_GET_POSES)(compositor, poses, 64, NULL, 0);
    tex.handle = &direct_fallback.texture2d;
    ret = CALL(submit_fn, compositor, COMP_SUBMIT + shift)(compositor, 0, &tex, &whole, 0);
    ret |= CALL(submit_fn, compositor, COMP_SUBMIT + shift)(compositor, 1, &tex, &whole, 0);
    CHECK(!ret && direct_fallback.exports == 2 && direct_fallback.refs == 1,
          "direct fallback ret=%d exports=%u refs=%ld", ret, direct_fallback.exports, (long)direct_fallback.refs);

    /* A D3D11 texture from another implementation: offered to DXVK path as before, refused by this runtime */
    init_texture(&foreign, NULL, FALSE, 0x1200, 1);
    CALL(wait_get_poses_fn, compositor, COMP_WAIT_GET_POSES)(compositor, poses, 64, NULL, 0);
    tex.handle = &foreign.texture2d;
    ret = CALL(submit_fn, compositor, COMP_SUBMIT + shift)(compositor, 0, &tex, &whole, 0);
    CHECK(ret != 0, "a non-DXMT D3D11 texture was accepted");
    CHECK(!foreign.exports && foreign.other_queries >= 1 && foreign.refs == 1,
          "non-DXMT texture: exports %u, DXVK queries %u, refs %ld",
          foreign.exports, foreign.other_queries, (long)foreign.refs);

    CALL(core_cleanup_fn, core, CORE_CLEANUP)(core);
    CHECK(dev.live_ring_textures == 0 && dev.live_fences == 0 && ctx.refs == 1 && dev.refs == 1,
          "free_compositor_data_dxmt cleanup: tex=%u fence=%u ctx_refs=%ld dev_refs=%ld",
          dev.live_ring_textures, dev.live_fences, (long)ctx.refs, (long)dev.refs);
done:
    printf("%s: %d checks, %d failures\n", failures ? "FAIL" : "PASS", checks, failures);
    return failures ? 1 : 0;
}
