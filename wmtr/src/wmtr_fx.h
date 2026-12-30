/* D2D overlay view wrapper, zero-pass TBDR Metal cursor fusion (SDR/HDR),
 * and MetalFX SpatialScaler integration for wmtr_host. Generated frames: the launcher's CFrameGeneration. */
#ifndef WMTR_FX_H
#define WMTR_FX_H

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import <objc/message.h>
#import <os/lock.h>

@interface WMTRPresentView : NSObject {
@public
  NSView *view;
  CAMetalLayer *layer;
  BOOL overlay;
  BOOL usedAttachSelector;
}
@end

@implementation WMTRPresentView
- (void)dealloc {
  [layer release];
  [view release];
  [super dealloc];
}
@end

static os_unfair_lock fx_lock = OS_UNFAIR_LOCK_INIT;
static _Atomic uint64_t fx_cfg_gen = 1;
static _Atomic uint32_t fx_live_contexts = 0;
static _Atomic uint32_t fx_edr_bits = 0x3f800000u; /* 1.0f */

static void fx_context_attach(void) {
  atomic_fetch_add_explicit(&fx_live_contexts, 1u, memory_order_relaxed);
}

static void fx_context_detach(void) {
  atomic_fetch_sub_explicit(&fx_live_contexts, 1u, memory_order_acq_rel);
}

static void fx_set_edr_scale(float s) {
  if (!isfinite(s) || s < 1.0f) s = 1.0f;
  uint32_t b;
  memcpy(&b, &s, sizeof b);
  atomic_store_explicit(&fx_edr_bits, b, memory_order_relaxed);
}

static float fx_get_edr_scale(void) {
  uint32_t b = atomic_load_explicit(&fx_edr_bits, memory_order_relaxed);
  float s = 1.0f;
  memcpy(&s, &b, sizeof s);
  return (isfinite(s) && s >= 1.0f) ? s : 1.0f;
}

/* A frame generator (CFrameGeneration, attached to the layer by the launcher) copies from and into the layer's
 * drawables, but DXMT makes its layers framebufferOnly (dxgi.framebufferOnly). Open such a layer while a generator
 * is attached and close it again afterwards. The mark is on the layer: it was framebufferOnly before. */
static char fx_opened_key;
static _Atomic uint32_t fx_opened_layers; /* nonzero: some layer may carry the mark */

static void fx_layer_mark_opened(CAMetalLayer *layer) {
  if (objc_getAssociatedObject(layer, &fx_opened_key)) return;
  objc_setAssociatedObject(layer, &fx_opened_key, @YES, OBJC_ASSOCIATION_RETAIN);
  atomic_fetch_add_explicit(&fx_opened_layers, 1u, memory_order_relaxed);
}

static int fx_layer_clear_opened(CAMetalLayer *layer) {
  if (!atomic_load_explicit(&fx_opened_layers, memory_order_relaxed) || !objc_getAssociatedObject(layer, &fx_opened_key)) return 0;
  objc_setAssociatedObject(layer, &fx_opened_key, nil, OBJC_ASSOCIATION_RETAIN);
  atomic_fetch_sub_explicit(&fx_opened_layers, 1u, memory_order_relaxed);
  return 1;
}

/* before nextDrawable; capturing: the launcher keeps the layer open for the stream */
static void fx_layer_open_for_framegen(CAMetalLayer *layer, int generating, int capturing) {
  if (generating) {
    if (!layer.framebufferOnly) return;
    fx_layer_mark_opened(layer);
    layer.framebufferOnly = NO;
  } else if (!capturing && fx_layer_clear_opened(layer)) {
    layer.framebufferOnly = YES;
  }
}

static struct {
  int spatial;
  float upscale_cap;
  float render_scale;
  uint32_t backing_w, backing_h;
  float backing_scale;
  float view_w, view_h;
} fx_cfg = {0, 0.0f, 1.0f, 0, 0, 1.0f, 0.0f, 0.0f};

static os_unfair_lock cursor_lock = OS_UNFAIR_LOCK_INIT;
static struct {
  uint8_t *bgra;
  uint32_t w, h, bpr;
  uint64_t gen;
  float norm_x, norm_y, norm_w, norm_h;
  int visible;
  int suppressed;
} cursor_st;

__attribute__((visibility("default"))) void
wmtr_view_set_backing(uint32_t backing_w, uint32_t backing_h, float backing_scale, float view_w, float view_h) {
  os_unfair_lock_lock(&fx_lock);
  fx_cfg.backing_w = backing_w;
  fx_cfg.backing_h = backing_h;
  fx_cfg.backing_scale = backing_scale > 0.0f ? backing_scale : 1.0f;
  fx_cfg.view_w = view_w > 0.0f ? view_w : 0.0f;
  fx_cfg.view_h = view_h > 0.0f ? view_h : 0.0f;
  atomic_fetch_add_explicit(&fx_cfg_gen, 1, memory_order_release);
  os_unfair_lock_unlock(&fx_lock);
}

__attribute__((visibility("default"))) void
wmtr_cursor_set_image(const void *bgra_premul, uint32_t width, uint32_t height, uint32_t bytes_per_row, uint64_t generation) {
  os_unfair_lock_lock(&cursor_lock);
  free(cursor_st.bgra);
  cursor_st.bgra = NULL;
  cursor_st.w = 0;
  cursor_st.h = 0;
  cursor_st.bpr = 0;
  if (bgra_premul && width > 0 && height > 0 && width <= 512 && height <= 512 && bytes_per_row >= width * 4) {
    size_t row_bytes = (size_t)width * 4;
    cursor_st.bgra = malloc(row_bytes * height);
    if (cursor_st.bgra) {
      const uint8_t *src = (const uint8_t *)bgra_premul;
      for (uint32_t r = 0; r < height; r++)
        memcpy(cursor_st.bgra + (size_t)r * row_bytes, src + (size_t)r * bytes_per_row, row_bytes);
      cursor_st.w = width;
      cursor_st.h = height;
      cursor_st.bpr = (uint32_t)row_bytes;
    }
  }
  cursor_st.gen = generation ? generation : (cursor_st.gen + 1);
  os_unfair_lock_unlock(&cursor_lock);
}

__attribute__((visibility("default"))) void
wmtr_cursor_set_state(int visible, int suppressed, float norm_x, float norm_y, float norm_w, float norm_h) {
  os_unfair_lock_lock(&cursor_lock);
  if (!isfinite(norm_x) || !isfinite(norm_y) || !isfinite(norm_w) || !isfinite(norm_h) ||
      norm_w <= 0.0f || norm_h <= 0.0f) {
    cursor_st.visible = 0;
    cursor_st.suppressed = suppressed ? 1 : 0;
    cursor_st.norm_x = 0.0f;
    cursor_st.norm_y = 0.0f;
    cursor_st.norm_w = 0.0f;
    cursor_st.norm_h = 0.0f;
  } else {
    cursor_st.visible = visible ? 1 : 0;
    cursor_st.suppressed = suppressed ? 1 : 0;
    cursor_st.norm_x = norm_x;
    cursor_st.norm_y = norm_y;
    cursor_st.norm_w = norm_w;
    cursor_st.norm_h = norm_h;
  }
  os_unfair_lock_unlock(&cursor_lock);
}

static os_unfair_lock fx_caps_lock = OS_UNFAIR_LOCK_INIT;
static struct {
  void *dev;
  uint8_t sp_ok;
} fx_caps[8];
static uint32_t fx_n_caps;
static Class fx_sp_cls;
static dispatch_once_t fx_cls_once;

/* MetalFX is linked weakly (macOS 15): its classes are looked up */
static int
fx_spatial_supported(id<MTLDevice> dev) {
  dispatch_once(&fx_cls_once, ^{ fx_sp_cls = NSClassFromString(@"MTLFXSpatialScalerDescriptor"); });
  if (!dev) return fx_sp_cls != Nil;
  os_unfair_lock_lock(&fx_caps_lock);
  for (uint32_t i = 0; i < fx_n_caps; i++) {
    if (fx_caps[i].dev == (void *)dev) {
      int ok = fx_caps[i].sp_ok;
      os_unfair_lock_unlock(&fx_caps_lock);
      return ok;
    }
  }
  os_unfair_lock_unlock(&fx_caps_lock);
  int sp_ok = (fx_sp_cls != Nil) &&
              (![(id)fx_sp_cls respondsToSelector:@selector(supportsDevice:)] ||
               ((BOOL (*)(id, SEL, id))objc_msgSend)((id)fx_sp_cls, @selector(supportsDevice:), dev) ? 1 : 0);
  os_unfair_lock_lock(&fx_caps_lock);
  int known = 0;
  for (uint32_t i = 0; i < fx_n_caps; i++) known |= fx_caps[i].dev == (void *)dev;
  if (!known && fx_n_caps < 8) {
    fx_caps[fx_n_caps].dev = (void *)dev;
    fx_caps[fx_n_caps].sp_ok = (uint8_t)sp_ok;
    fx_n_caps++;
  }
  os_unfair_lock_unlock(&fx_caps_lock);
  return sp_ok;
}

__attribute__((visibility("default"))) void
wmtr_fx_configure(int spatial, int reserved, float upscale_cap, float render_scale) {
  (void)reserved;
  os_unfair_lock_lock(&fx_lock);
  fx_cfg.spatial = spatial ? 1 : 0;
  fx_cfg.upscale_cap = upscale_cap > 0.0f ? upscale_cap : 0.0f;
  fx_cfg.render_scale = (render_scale > 0.0f && render_scale <= 1.0f) ? render_scale : 1.0f;
  atomic_fetch_add_explicit(&fx_cfg_gen, 1, memory_order_release);
  os_unfair_lock_unlock(&fx_lock);
}

static inline int
cursor_should_draw(void) {
  os_unfair_lock_lock(&cursor_lock);
  int draw = cursor_st.visible && !cursor_st.suppressed && cursor_st.bgra &&
             cursor_st.w > 0 && cursor_st.h > 0 && cursor_st.norm_w > 0.0f && cursor_st.norm_h > 0.0f;
  os_unfair_lock_unlock(&cursor_lock);
  return draw;
}

/* Runtime MSL source for fullscreen/aspect-fit blit + 4-format premultiplied BGRA8 cursor overlay */
static NSString *const fx_msl_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct QuadVSOut { float4 pos [[position]]; float2 uv; };\n"
     "struct QuadUni { float4 dstRect; };\n"
     "vertex QuadVSOut wmtr_quad_vs(uint vid [[vertex_id]], constant QuadUni &u [[buffer(0)]]) {\n"
     "  const float2 c[6] = { float2(0,0), float2(1,0), float2(0,1), float2(1,0), float2(1,1), float2(0,1) };\n"
     "  float2 p = c[vid];\n"
     "  QuadVSOut o;\n"
     "  o.pos = float4(mix(u.dstRect.xy, u.dstRect.zw, p), 0.0, 1.0);\n"
     "  o.uv = float2(p.x, 1.0 - p.y);\n"
     "  return o;\n"
     "}\n"
     "fragment float4 wmtr_quad_fs(QuadVSOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {\n"
     "  constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
     "  return tex.sample(s, in.uv);\n"
     "}\n"
     "struct CursorUni { float4 rectPx; float2 vpPx; float edrScale; uint mode; };\n"
     "vertex QuadVSOut wmtr_cursor_vs(uint vid [[vertex_id]], constant CursorUni &u [[buffer(0)]]) {\n"
     "  const float2 c[6] = { float2(0,0), float2(1,0), float2(0,1), float2(1,0), float2(1,1), float2(0,1) };\n"
     "  float2 uv = c[vid];\n"
     "  float2 px = mix(u.rectPx.xy, u.rectPx.zw, uv);\n"
     "  float2 ndc = float2(px.x / u.vpPx.x * 2.0 - 1.0, 1.0 - px.y / u.vpPx.y * 2.0);\n"
     "  QuadVSOut o; o.pos = float4(ndc, 0.0, 1.0); o.uv = uv;\n"
     "  return o;\n"
     "}\n"
     "static inline float3 srgb_to_lin(float3 c) {\n"
     "  return select(pow((c + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045);\n"
     "}\n"
     "static inline float3 pq_oetf(float3 l) {\n"
     "  float3 p = pow(clamp(l, 0.0, 1.0), 0.1593017578125);\n"
     "  return pow((0.8359375 + 18.8515625 * p) / (1.0 + 18.6875 * p), 78.84375);\n"
     "}\n"
     "fragment float4 wmtr_cursor_fs(QuadVSOut in [[stage_in]], texture2d<float> tex [[texture(0)]], constant CursorUni &u [[buffer(0)]]) {\n"
     "  constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
     "  float4 pm = tex.sample(s, in.uv);\n"
     "  if (u.mode == 0u || pm.a <= 1e-5) return pm;\n"
     "  float3 straight = clamp(pm.rgb / pm.a, 0.0, 1.0);\n"
     "  float3 lin = srgb_to_lin(straight);\n"
     "  if (u.mode == 2u) {\n"
     "    float3 r2020 = float3(\n"
     "      dot(lin, float3(0.627404, 0.329283, 0.043313)),\n"
     "      dot(lin, float3(0.069097, 0.919540, 0.011362)),\n"
     "      dot(lin, float3(0.016391, 0.088013, 0.895595)));\n"
     "    lin = pq_oetf(r2020 * (203.0 / 10000.0));\n"
     "  } else if (u.mode == 3u) {\n"
     "    lin *= u.edrScale;\n"
     "  }\n"
     "  return float4(lin * pm.a, pm.a);\n"
     "}\n";

struct fx_pso_ent {
  MTLPixelFormat pf;
  id<MTLRenderPipelineState> quad_pso;
  id<MTLRenderPipelineState> cursor_pso;
};

struct fx_dev_cache {
  id<MTLDevice> dev;
  id<MTLLibrary> lib;
  id<MTLFunction> quad_vs, quad_fs, cur_vs, cur_fs;
  struct fx_pso_ent psos[8];
  uint32_t n_psos;
  id<MTLTexture> cursor_tex;
  uint64_t cursor_tex_gen;
};

static struct fx_dev_cache fx_devs[4];
static uint32_t fx_n_devs;

static struct fx_dev_cache *
fx_dev_for_locked(id<MTLDevice> dev) {
  if (!dev) return NULL;
  for (uint32_t i = 0; i < fx_n_devs; i++)
    if (fx_devs[i].dev == dev) return &fx_devs[i];
  if (fx_n_devs >= 4) return NULL;
  struct fx_dev_cache *dc = &fx_devs[fx_n_devs++];
  memset(dc, 0, sizeof *dc);
  dc->dev = [dev retain];
  NSError *err = nil;
  dc->lib = [dev newLibraryWithSource:fx_msl_source options:nil error:&err];
  if (dc->lib) {
    dc->quad_vs = [dc->lib newFunctionWithName:@"wmtr_quad_vs"];
    dc->quad_fs = [dc->lib newFunctionWithName:@"wmtr_quad_fs"];
    dc->cur_vs = [dc->lib newFunctionWithName:@"wmtr_cursor_vs"];
    dc->cur_fs = [dc->lib newFunctionWithName:@"wmtr_cursor_fs"];
  } else {
    NSLog(@"wmtr-fx: failed compiling cursor/quad shaders: %@", err);
  }
  return dc;
}

static struct fx_pso_ent *
fx_pso_for_locked(struct fx_dev_cache *dc, MTLPixelFormat pf) {
  if (!dc || !dc->lib) return NULL;
  for (uint32_t i = 0; i < dc->n_psos; i++)
    if (dc->psos[i].pf == pf) return &dc->psos[i];
  if (dc->n_psos >= 8) return NULL;
  struct fx_pso_ent *e = &dc->psos[dc->n_psos];
  e->pf = pf;

  MTLRenderPipelineDescriptor *qd = [[MTLRenderPipelineDescriptor alloc] init];
  qd.vertexFunction = dc->quad_vs;
  qd.fragmentFunction = dc->quad_fs;
  qd.colorAttachments[0].pixelFormat = pf;
  NSError *err = nil;
  e->quad_pso = [dc->dev newRenderPipelineStateWithDescriptor:qd error:&err];
  [qd release];

  MTLRenderPipelineDescriptor *cd = [[MTLRenderPipelineDescriptor alloc] init];
  cd.vertexFunction = dc->cur_vs;
  cd.fragmentFunction = dc->cur_fs;
  cd.colorAttachments[0].pixelFormat = pf;
  cd.colorAttachments[0].blendingEnabled = YES;
  cd.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
  cd.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
  cd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
  cd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
  cd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
  cd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
  e->cursor_pso = [dc->dev newRenderPipelineStateWithDescriptor:cd error:&err];
  [cd release];

  if (!e->quad_pso || !e->cursor_pso) {
    [e->quad_pso release]; e->quad_pso = nil;
    [e->cursor_pso release]; e->cursor_pso = nil;
    return NULL;
  }
  dc->n_psos++;
  return e;
}

struct cursor_draw_params {
  float rect[4];
  float vp[2];
  float edr_scale;
  uint32_t mode;
};

static uint32_t
fx_cursor_mode_for_pf(MTLPixelFormat pf) {
  switch (pf) {
  case MTLPixelFormatBGRA8Unorm_sRGB:
  case MTLPixelFormatRGBA8Unorm_sRGB: return 1u;
  case MTLPixelFormatBGR10A2Unorm:
  case MTLPixelFormatRGB10A2Unorm:    return 2u;
  case MTLPixelFormatRGBA16Float:     return 3u;
  default:                            return 0u;
  }
}

/* Map normalized top-left VMView coords into target drawable pixels and return clipped scissor rect.
 * drawable_matches_view = 1 when drawable already spans VMView backing pixels (Path B).
 * drawable_matches_view = 0 when drawable is guest aspect resized by CoreAnimation kCAGravityResizeAspect (Path A). */
static int
fx_compute_cursor_rect(uint32_t dw, uint32_t dh, int drawable_matches_view,
                       float *x0_out, float *y0_out, float *x1_out, float *y1_out, MTLScissorRect *sc_out) {
  float nx, ny, nw, nh;
  os_unfair_lock_lock(&cursor_lock);
  int vis = cursor_st.visible && !cursor_st.suppressed && cursor_st.bgra &&
            cursor_st.w > 0 && cursor_st.h > 0 && cursor_st.norm_w > 0.0f && cursor_st.norm_h > 0.0f;
  nx = cursor_st.norm_x; ny = cursor_st.norm_y; nw = cursor_st.norm_w; nh = cursor_st.norm_h;
  os_unfair_lock_unlock(&cursor_lock);
  if (!vis || !dw || !dh) return 0;

  float x0, y0, pw, ph;
  if (drawable_matches_view) {
    x0 = nx * (float)dw;
    y0 = ny * (float)dh;
    pw = nw * (float)dw;
    ph = nh * (float)dh;
  } else {
    float vw, vh;
    os_unfair_lock_lock(&fx_lock);
    vw = fx_cfg.view_w;
    vh = fx_cfg.view_h;
    os_unfair_lock_unlock(&fx_lock);
    float lx = 0.0f, ly = 0.0f, lw = 1.0f, lh = 1.0f;
    if (vw > 0.0f && vh > 0.0f) {
      float ar_g = (float)dw / (float)dh;
      float ar_v = vw / vh;
      if (ar_v > ar_g + 1e-4f) {
        lw = ar_g / ar_v;
        lx = (1.0f - lw) * 0.5f;
      } else if (ar_g > ar_v + 1e-4f) {
        lh = ar_v / ar_g;
        ly = (1.0f - lh) * 0.5f;
      }
    }
    x0 = ((nx - lx) / lw) * (float)dw;
    y0 = ((ny - ly) / lh) * (float)dh;
    pw = (nw / lw) * (float)dw;
    ph = (nh / lh) * (float)dh;
  }
  float x1 = x0 + pw, y1 = y0 + ph;
  if (x1 <= 0.0f || y1 <= 0.0f || x0 >= (float)dw || y0 >= (float)dh) return 0;

  long sx0 = lroundf(floorf(x0)), sy0 = lroundf(floorf(y0));
  long sx1 = lroundf(ceilf(x1)),  sy1 = lroundf(ceilf(y1));
  if (sx0 < 0) sx0 = 0;
  if (sy0 < 0) sy0 = 0;
  if (sx1 > (long)dw) sx1 = (long)dw;
  if (sy1 > (long)dh) sy1 = (long)dh;
  if (sx1 <= sx0 || sy1 <= sy0) return 0;

  *x0_out = x0; *y0_out = y0; *x1_out = x1; *y1_out = y1;
  if (sc_out) {
    sc_out->x = (NSUInteger)sx0;
    sc_out->y = (NSUInteger)sy0;
    sc_out->width = (NSUInteger)(sx1 - sx0);
    sc_out->height = (NSUInteger)(sy1 - sy0);
  }
  return 1;
}

static void
fx_encode_cursor(id<MTLRenderCommandEncoder> enc, id<MTLDevice> dev, MTLPixelFormat pf,
                 uint32_t tex_w, uint32_t tex_h, int drawable_matches_view, int set_cursor_scissor) {
  if (!enc || !dev || !tex_w || !tex_h) return;
  float x0, y0, x1, y1;
  MTLScissorRect sc;
  if (!fx_compute_cursor_rect(tex_w, tex_h, drawable_matches_view, &x0, &y0, &x1, &y1, &sc)) return;

  uint32_t cw = 0, ch = 0;
  uint64_t gen = 0;
  uint8_t *copy_bgra = NULL;
  os_unfair_lock_lock(&cursor_lock);
  if (cursor_st.visible && !cursor_st.suppressed && cursor_st.bgra && cursor_st.w && cursor_st.h) {
    cw = cursor_st.w; ch = cursor_st.h; gen = cursor_st.gen;
  }
  os_unfair_lock_unlock(&cursor_lock);
  if (!cw || !ch) return;

  os_unfair_lock_lock(&fx_lock);
  struct fx_dev_cache *dc = fx_dev_for_locked(dev);
  struct fx_pso_ent *pe = fx_pso_for_locked(dc, pf);
  id<MTLRenderPipelineState> cursor_pso = (pe && pe->cursor_pso) ? [pe->cursor_pso retain] : nil;
  int need_upload = (dc && cursor_pso && dc->cursor_tex_gen != gen);
  os_unfair_lock_unlock(&fx_lock);
  if (!cursor_pso) return;

  if (need_upload) {
    os_unfair_lock_lock(&cursor_lock);
    if (cursor_st.bgra && cursor_st.w == cw && cursor_st.h == ch && cursor_st.gen == gen) {
      size_t sz = (size_t)cw * ch * 4;
      copy_bgra = malloc(sz);
      if (copy_bgra) memcpy(copy_bgra, cursor_st.bgra, sz);
    }
    os_unfair_lock_unlock(&cursor_lock);
    if (copy_bgra) {
      os_unfair_lock_lock(&fx_lock);
      if (dc->cursor_tex_gen != gen) {
        if (!dc->cursor_tex || dc->cursor_tex.width != cw || dc->cursor_tex.height != ch) {
          [dc->cursor_tex release];
          MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:cw height:ch mipmapped:NO];
          td.storageMode = MTLStorageModeShared;
          td.usage = MTLTextureUsageShaderRead;
          dc->cursor_tex = [dev newTextureWithDescriptor:td];
        }
        if (dc->cursor_tex) {
          [dc->cursor_tex replaceRegion:MTLRegionMake2D(0, 0, cw, ch) mipmapLevel:0 withBytes:copy_bgra bytesPerRow:cw * 4];
          dc->cursor_tex_gen = gen;
        }
      }
      os_unfair_lock_unlock(&fx_lock);
      free(copy_bgra);
    }
  }

  os_unfair_lock_lock(&fx_lock);
  id<MTLTexture> ctex = (dc && dc->cursor_tex) ? [dc->cursor_tex retain] : nil;
  os_unfair_lock_unlock(&fx_lock);
  if (!ctex) { [cursor_pso release]; return; }

  float edr = (pf == MTLPixelFormatRGBA16Float) ? fx_get_edr_scale() : 1.0f;
  struct cursor_draw_params uni = {
      {x0, y0, x1, y1},
      {(float)tex_w, (float)tex_h},
      edr,
      fx_cursor_mode_for_pf(pf)
  };
  MTLViewport vp = {0, 0, (double)tex_w, (double)tex_h, 0.0, 1.0};
  MTLScissorRect full_sc = {0, 0, tex_w, tex_h};
  [enc setViewport:vp];
  [enc setScissorRect:(set_cursor_scissor ? sc : full_sc)];
  [enc setCullMode:MTLCullModeNone];
  [enc setTriangleFillMode:MTLTriangleFillModeFill];
  [enc setRenderPipelineState:cursor_pso];
  [enc setVertexBytes:&uni length:sizeof uni atIndex:0];
  [enc setFragmentBytes:&uni length:sizeof uni atIndex:0];
  [enc setFragmentTexture:ctex atIndex:0];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
  [ctex release];
  [cursor_pso release];
}

static void
fx_encode_cursor_scissored_pass(id<MTLCommandBuffer> cb, id<MTLTexture> dst, int drawable_matches_view) {
  if (!cb || !dst) return;
  float x0, y0, x1, y1;
  MTLScissorRect sc;
  if (!fx_compute_cursor_rect((uint32_t)dst.width, (uint32_t)dst.height, drawable_matches_view,
                              &x0, &y0, &x1, &y1, &sc))
    return;
  MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
  rpd.colorAttachments[0].texture = dst;
  rpd.colorAttachments[0].loadAction = MTLLoadActionLoad;
  rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
  if (!enc) return;
  fx_encode_cursor(enc, dst.device, dst.pixelFormat, (uint32_t)dst.width, (uint32_t)dst.height,
                   drawable_matches_view, 1);
  [enc endEncoding];
}

static void
fx_encode_quad_and_cursor(id<MTLCommandBuffer> cb, id<MTLTexture> src, id<MTLTexture> dst, int drawable_matches_view,
                          int with_cursor) {
  if (!cb || !src || !dst) return;
  os_unfair_lock_lock(&fx_lock);
  struct fx_dev_cache *dc = fx_dev_for_locked(dst.device);
  struct fx_pso_ent *pe = fx_pso_for_locked(dc, dst.pixelFormat);
  id<MTLRenderPipelineState> quad_pso = (pe && pe->quad_pso) ? [pe->quad_pso retain] : nil;
  os_unfair_lock_unlock(&fx_lock);
  if (!quad_pso) return;

  uint32_t sw = (uint32_t)src.width, sh = (uint32_t)src.height;
  uint32_t dw = (uint32_t)dst.width, dh = (uint32_t)dst.height;
  float fx = 1.0f, fy = 1.0f;
  if (sw && sh && dw && dh) {
    double ar_s = (double)sw / (double)sh;
    double ar_d = (double)dw / (double)dh;
    if (ar_d > ar_s + 1e-4) fx = (float)(ar_s / ar_d);
    else if (ar_s > ar_d + 1e-4) fy = (float)(ar_d / ar_s);
  }
  int letterbox = (fx < 1.0f || fy < 1.0f);

  MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
  rpd.colorAttachments[0].texture = dst;
  rpd.colorAttachments[0].loadAction = letterbox ? MTLLoadActionClear : MTLLoadActionDontCare;
  rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
  rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
  if (!enc) { [quad_pso release]; return; }

  float dstRect[4] = {-fx, -fy, fx, fy};
  MTLViewport vp = {0, 0, (double)dw, (double)dh, 0.0, 1.0};
  MTLScissorRect sc = {0, 0, dw, dh};
  [enc setViewport:vp];
  [enc setScissorRect:sc];
  [enc setCullMode:MTLCullModeNone];
  [enc setTriangleFillMode:MTLTriangleFillModeFill];
  [enc setRenderPipelineState:quad_pso];
  [enc setVertexBytes:dstRect length:sizeof dstRect atIndex:0];
  [enc setFragmentTexture:src atIndex:0];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
  [quad_pso release];

  if (with_cursor) fx_encode_cursor(enc, dst.device, dst.pixelFormat, dw, dh, drawable_matches_view, 0);
  [enc endEncoding];
}

/* The frame generator's stand-in for a drawable: the cursor goes over each picture it shows, not into the frame. */
static int
fx_is_stand_in(id drawable) {
  return [drawable respondsToSelector:@selector(setOverlay:)];
}

/* on the generator's queue: the cursor where it is now */
static void
fx_draw_cursor_over(id<MTLCommandBuffer> cb, id<MTLTexture> dst) {
  if (!cursor_should_draw()) return;
  os_unfair_lock_lock(&fx_lock);
  int matches_view = fx_cfg.backing_w > 0 && fx_cfg.backing_h > 0 &&
                     dst.width == fx_cfg.backing_w && dst.height == fx_cfg.backing_h;
  os_unfair_lock_unlock(&fx_lock);
  fx_encode_cursor_scissored_pass(cb, dst, matches_view);
}

/* ---------------- Drawable & Encoder Tracking (Path A + Path B) ---------------- */
struct active_drawable_ent {
  uint64_t tex;
  uint64_t layer;
  id drawable;
  uint32_t w, h;
  MTLPixelFormat pf;
  uint8_t cursor_drawn;
  uint8_t stand_in;
};
struct active_enc_ent {
  uint64_t enc;
  uint64_t tex;
  uint32_t w, h;
  MTLPixelFormat pf;
};
static struct active_drawable_ent patha_drawables[16];
static struct active_enc_ent patha_encs[32];
static _Atomic uint32_t patha_tex_count, patha_enc_count;
static _Atomic uint64_t patha_tex_bloom, patha_drv_bloom, patha_enc_bloom;

static inline uint64_t
patha_bloom_bit(uint64_t k) {
  return k ? (1ull << (((uint32_t)((k * 0x9e3779b97f4a7c15ull) >> 58)) & 63u)) : 0ull;
}

static void
patha_sync_tex_meta_locked(void) {
  uint32_t cnt = 0;
  uint64_t tb = 0, db = 0;
  for (int i = 0; i < 16; i++) {
    if (patha_drawables[i].tex) {
      cnt++;
      tb |= patha_bloom_bit(patha_drawables[i].tex);
      db |= patha_bloom_bit((uint64_t)(uintptr_t)patha_drawables[i].drawable);
    }
  }
  atomic_store_explicit(&patha_tex_bloom, tb, memory_order_release);
  atomic_store_explicit(&patha_drv_bloom, db, memory_order_release);
  atomic_store_explicit(&patha_tex_count, cnt, memory_order_release);
}

static void
patha_sync_enc_meta_locked(void) {
  uint32_t cnt = 0;
  uint64_t eb = 0;
  for (int i = 0; i < 32; i++) {
    if (patha_encs[i].enc) {
      cnt++;
      eb |= patha_bloom_bit(patha_encs[i].enc);
    }
  }
  atomic_store_explicit(&patha_enc_bloom, eb, memory_order_release);
  atomic_store_explicit(&patha_enc_count, cnt, memory_order_release);
}

static inline int
patha_has_any_hint(uint64_t obj) {
  if (!obj) return 0;
  uint64_t b = patha_bloom_bit(obj);
  if (atomic_load_explicit(&patha_enc_count, memory_order_acquire) &&
      (atomic_load_explicit(&patha_enc_bloom, memory_order_acquire) & b))
    return 1;
  if (atomic_load_explicit(&patha_tex_count, memory_order_acquire) &&
      ((atomic_load_explicit(&patha_tex_bloom, memory_order_acquire) & b) ||
       (atomic_load_explicit(&patha_drv_bloom, memory_order_acquire) & b)))
    return 1;
  return 0;
}

static void
patha_record_drawable(id drawable) {
  if (!drawable || ![drawable respondsToSelector:@selector(texture)]) return;
  id<MTLTexture> tex = [(id<CAMetalDrawable>)drawable texture];
  if (!tex || ![tex respondsToSelector:@selector(width)] ||
      ![tex respondsToSelector:@selector(height)] || ![tex respondsToSelector:@selector(pixelFormat)])
    return;
  uint64_t key = (uint64_t)(uintptr_t)tex;
  id layer = [drawable respondsToSelector:@selector(layer)] ? (id)[(id<CAMetalDrawable>)drawable layer] : nil;
  int stand_in = fx_is_stand_in(drawable);
  os_unfair_lock_lock(&cursor_lock);
  int empty = -1;
  for (int i = 0; i < 16; i++) {
    if (patha_drawables[i].tex == key) { empty = i; break; }
    if (!patha_drawables[i].tex && empty < 0) empty = i;
  }
  int slot = empty >= 0 ? empty : (int)((key >> 4) % 16);
  patha_drawables[slot] = (struct active_drawable_ent){
      key, (uint64_t)(uintptr_t)layer, drawable,
      (uint32_t)tex.width, (uint32_t)tex.height, tex.pixelFormat, 0, (uint8_t)stand_in
  };
  patha_sync_tex_meta_locked();
  os_unfair_lock_unlock(&cursor_lock);
}

static int
patha_lookup_tex(uint64_t tex_key, CAMetalLayer **layer_out, id *drawable_out) {
  if (!tex_key || !atomic_load_explicit(&patha_tex_count, memory_order_acquire) ||
      !(atomic_load_explicit(&patha_tex_bloom, memory_order_acquire) & patha_bloom_bit(tex_key)))
    return 0;
  int found = 0;
  os_unfair_lock_lock(&cursor_lock);
  for (int i = 0; i < 16; i++) {
    if (patha_drawables[i].tex == tex_key) {
      if (layer_out) *layer_out = (CAMetalLayer *)(uintptr_t)patha_drawables[i].layer;
      if (drawable_out) *drawable_out = patha_drawables[i].drawable;
      found = 1;
      break;
    }
  }
  os_unfair_lock_unlock(&cursor_lock);
  return found;
}

static void
patha_on_render_enc(id<MTLRenderCommandEncoder> enc, const struct WMTRenderPassInfo *info) {
  if (!enc || !info) return;
  if (!info->colors[0].texture || info->depth.texture || info->stencil.texture || info->visibility_buffer) return;
  if (info->colors[0].level != 0 || info->colors[0].slice != 0) return;
  for (int i = 1; i < 8; i++)
    if (info->colors[i].texture) return;
  uint64_t tkey = (uint64_t)info->colors[0].texture;
  if (!atomic_load_explicit(&patha_tex_count, memory_order_acquire) ||
      !(atomic_load_explicit(&patha_tex_bloom, memory_order_acquire) & patha_bloom_bit(tkey)))
    return;
  id<MTLTexture> t0 = (id<MTLTexture>)(uintptr_t)info->colors[0].texture;
  if (t0.sampleCount > 1) return;
  os_unfair_lock_lock(&cursor_lock);
  int is_drv = 0;
  uint32_t w = 0, h = 0; MTLPixelFormat pf = 0;
  for (int i = 0; i < 16; i++) {
    if (patha_drawables[i].tex == tkey) {
      if (patha_drawables[i].stand_in) break; /* gets its cursor after generation */
      is_drv = 1; w = patha_drawables[i].w; h = patha_drawables[i].h; pf = patha_drawables[i].pf;
      break;
    }
  }
  if (is_drv) {
    if (info->render_target_width && info->render_target_width < w) w = info->render_target_width;
    if (info->render_target_height && info->render_target_height < h) h = info->render_target_height;
    uint64_t ekey = (uint64_t)(uintptr_t)enc;
    int empty = -1;
    for (int i = 0; i < 32; i++) {
      if (patha_encs[i].enc == ekey) { empty = i; break; }
      if (!patha_encs[i].enc && empty < 0) empty = i;
    }
    int slot = empty >= 0 ? empty : (int)((ekey >> 4) % 32);
    patha_encs[slot] = (struct active_enc_ent){ekey, tkey, w, h, pf};
    patha_sync_enc_meta_locked();
  }
  os_unfair_lock_unlock(&cursor_lock);
}

static int
patha_peek_enc(uint64_t enc, struct active_enc_ent *out) {
  if (!enc || !atomic_load_explicit(&patha_enc_count, memory_order_acquire) ||
      !(atomic_load_explicit(&patha_enc_bloom, memory_order_acquire) & patha_bloom_bit(enc)))
    return 0;
  int found = 0;
  os_unfair_lock_lock(&cursor_lock);
  for (int i = 0; i < 32; i++) {
    if (patha_encs[i].enc == enc) {
      *out = patha_encs[i];
      found = 1;
      break;
    }
  }
  os_unfair_lock_unlock(&cursor_lock);
  return found;
}

static int
patha_take_enc(uint64_t enc, struct active_enc_ent *out) {
  if (!enc || !atomic_load_explicit(&patha_enc_count, memory_order_acquire) ||
      !(atomic_load_explicit(&patha_enc_bloom, memory_order_acquire) & patha_bloom_bit(enc)))
    return 0;
  int found = 0;
  os_unfair_lock_lock(&cursor_lock);
  for (int i = 0; i < 32; i++) {
    if (patha_encs[i].enc == enc) {
      *out = patha_encs[i];
      patha_encs[i].enc = 0;
      patha_sync_enc_meta_locked();
      found = 1;
      break;
    }
  }
  os_unfair_lock_unlock(&cursor_lock);
  return found;
}

static void
patha_mark_cursor_drawn(uint64_t tex_key) {
  if (!tex_key || !atomic_load_explicit(&patha_tex_count, memory_order_acquire) ||
      !(atomic_load_explicit(&patha_tex_bloom, memory_order_acquire) & patha_bloom_bit(tex_key)))
    return;
  os_unfair_lock_lock(&cursor_lock);
  for (int i = 0; i < 16; i++)
    if (patha_drawables[i].tex == tex_key) patha_drawables[i].cursor_drawn = 1;
  os_unfair_lock_unlock(&cursor_lock);
}

static int
patha_consume_present(id drawable) {
  if (!drawable || !atomic_load_explicit(&patha_tex_count, memory_order_acquire)) return 0;
  if (!(atomic_load_explicit(&patha_drv_bloom, memory_order_acquire) & patha_bloom_bit((uint64_t)(uintptr_t)drawable)))
    return 0;
  if (![drawable respondsToSelector:@selector(texture)]) return 0;
  id<MTLTexture> t = [(id<CAMetalDrawable>)drawable texture];
  if (!t) return 0;
  uint64_t tkey = (uint64_t)(uintptr_t)t;
  int drawn = 0;
  os_unfair_lock_lock(&cursor_lock);
  for (int i = 0; i < 16; i++) {
    if (patha_drawables[i].tex == tkey) {
      drawn = patha_drawables[i].cursor_drawn;
      patha_drawables[i].tex = 0;
      patha_drawables[i].drawable = nil;
      patha_sync_tex_meta_locked();
      break;
    }
  }
  os_unfair_lock_unlock(&cursor_lock);
  return drawn;
}

static void
patha_forget_obj(uint64_t obj) {
  if (!patha_has_any_hint(obj)) return;
  os_unfair_lock_lock(&cursor_lock);
  int enc_dirty = 0, tex_dirty = 0;
  for (int i = 0; i < 32; i++)
    if (patha_encs[i].enc == obj) { patha_encs[i].enc = 0; enc_dirty = 1; }
  for (int i = 0; i < 16; i++) {
    if (patha_drawables[i].tex == obj || (uint64_t)(uintptr_t)patha_drawables[i].drawable == obj) {
      patha_drawables[i].tex = 0;
      patha_drawables[i].drawable = nil;
      tex_dirty = 1;
    }
  }
  if (enc_dirty) patha_sync_enc_meta_locked();
  if (tex_dirty) patha_sync_tex_meta_locked();
  os_unfair_lock_unlock(&cursor_lock);
}

/* ---------------- Per-layer MetalFX SpatialScaler state ---------------- */
struct fx_layer_state {
  _Atomic uint32_t refs;
  CAMetalLayer *layer;
  id<MTLDevice> dev;
  uint32_t guest_w, guest_h;
  MTLPixelFormat guest_pf;
  uint32_t out_w, out_h;
  int spatial_active;
  int want_sp;
  id<MTLTexture> color_slot[3];
  _Atomic int slot_busy[3];
  id<MTLTexture> spatial_out;
  id<MTLFXSpatialScaler> scaler;
  uint32_t cur_idx;
  /* Last applied call 70 properties to suppress redundant main-queue work */
  int has_props, has_applied;
  uint64_t last_cfg_gen;
  struct WMTLayerProps last_guest_props;
  struct WMTLayerProps last_applied_props;
  int last_max_drawables;
};

static struct fx_layer_state *fx_layers[8];
static uint32_t fx_n_layers;

struct cb_fx_ent {
  uint64_t cb;
  CAMetalLayer *layer;
  id drawable;
  struct fx_layer_state *fl;
  uint32_t cur_idx;
  uint32_t drawable_matches_view;
};
static struct cb_fx_ent cb_fx_map[64];

static _Atomic uint32_t fx_active_cb_count;

static inline void
fx_sync_active_cb_count_locked(void) {
  uint32_t c = 0;
  for (int i = 0; i < 64; i++) if (cb_fx_map[i].cb) c++;
  atomic_store_explicit(&fx_active_cb_count, c, memory_order_release);
}

static struct fx_layer_state *
fx_layer_retain(struct fx_layer_state *fl) {
  if (fl) atomic_fetch_add_explicit(&fl->refs, 1, memory_order_relaxed);
  return fl;
}

static void
fx_layer_release_resources_locked(struct fx_layer_state *fl) {
  for (int i = 0; i < 3; i++) {
    [fl->color_slot[i] release]; fl->color_slot[i] = nil;
    atomic_store_explicit(&fl->slot_busy[i], 0, memory_order_relaxed);
  }
  [fl->spatial_out release]; fl->spatial_out = nil;
  [fl->scaler release]; fl->scaler = nil;
}

static void
fx_layer_release(struct fx_layer_state *fl) {
  if (!fl) return;
  if (atomic_fetch_sub_explicit(&fl->refs, 1, memory_order_acq_rel) == 1) {
    fx_layer_release_resources_locked(fl);
    [fl->dev release];
    [fl->layer release];
    free(fl);
  }
}

static struct fx_layer_state *
fx_layer_get_locked(CAMetalLayer *layer, int create) {
  if (!layer) return NULL;
  for (uint32_t i = 0; i < fx_n_layers; i++)
    if (fx_layers[i]->layer == layer) return fx_layers[i];
  if (!create || fx_n_layers >= 8) return NULL;
  struct fx_layer_state *fl = calloc(1, sizeof *fl);
  atomic_init(&fl->refs, 1u);
  fl->layer = [layer retain];
  fx_layers[fx_n_layers++] = fl;
  return fl;
}

static void
fx_layer_destroy(CAMetalLayer *layer) {
  if (!layer) return;
  for (;;) {
    struct fx_layer_state *to_drop[16];
    uint32_t n_drop = 0;
    id rel_objs[32];
    uint32_t n_rel = 0;
    int more = 0;
    os_unfair_lock_lock(&fx_lock);
    for (int j = 0; j < 64; j++) {
      if (cb_fx_map[j].cb && (cb_fx_map[j].layer == layer || (cb_fx_map[j].fl && cb_fx_map[j].fl->layer == layer))) {
        if (n_rel + 2 > 32 || n_drop + 1 > 16) { more = 1; break; }
        rel_objs[n_rel++] = cb_fx_map[j].layer;
        rel_objs[n_rel++] = cb_fx_map[j].drawable;
        to_drop[n_drop++] = cb_fx_map[j].fl;
        memset(&cb_fx_map[j], 0, sizeof cb_fx_map[j]);
      }
    }
    if (!more) {
      for (uint32_t i = 0; i < fx_n_layers; i++) {
        if (fx_layers[i]->layer == layer) {
          if (n_drop + 1 > 16) { more = 1; break; }
          to_drop[n_drop++] = fx_layers[i];
          fx_layers[i] = fx_layers[--fx_n_layers];
          break;
        }
      }
    }
    fx_sync_active_cb_count_locked();
    os_unfair_lock_unlock(&fx_lock);
    for (uint32_t i = 0; i < n_rel; i++) [rel_objs[i] release];
    for (uint32_t i = 0; i < n_drop; i++) fx_layer_release(to_drop[i]);
    if (!more && !n_rel && !n_drop) break;
  }
}

static void
fx_cleanup_if_idle(void) {
  os_unfair_lock_lock(&fx_lock);
  if (atomic_load_explicit(&fx_live_contexts, memory_order_acquire) == 0 && fx_n_layers == 0) {
    for (int j = 0; j < 64; j++) {
      if (cb_fx_map[j].cb) {
        [cb_fx_map[j].layer release];
        [cb_fx_map[j].drawable release];
        fx_layer_release(cb_fx_map[j].fl);
        memset(&cb_fx_map[j], 0, sizeof cb_fx_map[j]);
      }
    }
    for (uint32_t i = 0; i < fx_n_devs; i++) {
      for (uint32_t k = 0; k < fx_devs[i].n_psos; k++) {
        [fx_devs[i].psos[k].quad_pso release];
        [fx_devs[i].psos[k].cursor_pso release];
      }
      [fx_devs[i].cur_fs release]; [fx_devs[i].cur_vs release];
      [fx_devs[i].quad_fs release]; [fx_devs[i].quad_vs release];
      [fx_devs[i].lib release];
      [fx_devs[i].cursor_tex release];
      [fx_devs[i].dev release];
    }
    fx_n_devs = 0;
  }
  fx_sync_active_cb_count_locked();
  os_unfair_lock_unlock(&fx_lock);
}

static void
fx_cleanup_all_layers(void) {
  os_unfair_lock_lock(&fx_lock);
  for (int j = 0; j < 64; j++) {
    if (cb_fx_map[j].cb) {
      [cb_fx_map[j].layer release];
      [cb_fx_map[j].drawable release];
      fx_layer_release(cb_fx_map[j].fl);
      memset(&cb_fx_map[j], 0, sizeof cb_fx_map[j]);
    }
  }
  for (uint32_t i = 0; i < fx_n_layers; i++) {
    fx_layer_release(fx_layers[i]);
  }
  fx_n_layers = 0;
  for (uint32_t i = 0; i < fx_n_devs; i++) {
    for (uint32_t k = 0; k < fx_devs[i].n_psos; k++) {
      [fx_devs[i].psos[k].quad_pso release];
      [fx_devs[i].psos[k].cursor_pso release];
    }
    [fx_devs[i].cur_fs release]; [fx_devs[i].cur_vs release];
    [fx_devs[i].quad_fs release]; [fx_devs[i].quad_vs release];
    [fx_devs[i].lib release];
    [fx_devs[i].cursor_tex release];
    [fx_devs[i].dev release];
  }
  fx_n_devs = 0;
  fx_sync_active_cb_count_locked();
  os_unfair_lock_unlock(&fx_lock);
}

static void
fx_compute_target_locked(id<MTLDevice> dev, uint32_t gw, uint32_t gh, uint32_t *tw_out, uint32_t *th_out, int *spatial_out) {
  uint32_t bw = fx_cfg.backing_w, bh = fx_cfg.backing_h;
  uint32_t tw = gw, th = gh;
  if (gw >= 64 && gh >= 64 && bw >= 64 && bh >= 64) {
    double ar_g = (double)gw / (double)gh;
    double ar_b = (double)bw / (double)bh;
    double fw = (double)bw, fh = (double)bh;
    if (ar_b > ar_g) fw = fh * ar_g;
    else fh = fw / ar_g;
    tw = ((uint32_t)(fw + 0.5)) & ~1u;
    th = ((uint32_t)(fh + 0.5)) & ~1u;
    if (tw < 2) tw = 2;
    if (th < 2) th = 2;
  }
  int spatial_cfg = fx_cfg.spatial || fx_cfg.render_scale < 0.999f || fx_cfg.upscale_cap > 0.0f;
  float sx = gw ? (float)tw / (float)gw : 1.0f;
  float sy = gh ? (float)th / (float)gh : 1.0f;
  int under_cap = fx_cfg.upscale_cap <= 0.0f || fmaxf(sx, sy) <= fx_cfg.upscale_cap;
  /* Prevent double-upscaling if DXMT's own SpatialScaler already upscaled guest_w/h to target. */
  int can_sp = spatial_cfg && under_cap && fx_spatial_supported(dev) &&
               gw >= 64 && gh >= 64 && tw >= gw && th >= gh && (tw > gw || th > gh);
  *tw_out = can_sp ? tw : gw;
  *th_out = can_sp ? th : gh;
  *spatial_out = can_sp;
}

static void
fx_rebuild_layer_locked(struct fx_layer_state *fl, id<MTLDevice> dev, uint32_t gw, uint32_t gh, MTLPixelFormat pf,
                        uint32_t out_w, uint32_t out_h, int want_sp) {
  int same = fl->dev == dev && fl->guest_w == gw && fl->guest_h == gh && fl->guest_pf == pf &&
             fl->out_w == out_w && fl->out_h == out_h && fl->want_sp == want_sp;
  if (same && (fl->color_slot[0] || !fl->spatial_active)) return;

  fx_layer_release_resources_locked(fl);
  if (fl->dev != dev) { [fl->dev release]; fl->dev = [dev retain]; }
  fl->guest_w = gw; fl->guest_h = gh; fl->guest_pf = pf;
  fl->out_w = out_w; fl->out_h = out_h;
  fl->want_sp = want_sp;
  fl->spatial_active = 0;
  if (!dev || !want_sp || gw < 64 || gh < 64 || !fx_spatial_supported(dev) || !fx_sp_cls) return;

  id desc = [[fx_sp_cls alloc] init];
  ((void (*)(id, SEL, MTLPixelFormat))objc_msgSend)(desc, @selector(setColorTextureFormat:), pf);
  ((void (*)(id, SEL, MTLPixelFormat))objc_msgSend)(desc, @selector(setOutputTextureFormat:), pf);
  ((void (*)(id, SEL, NSUInteger))objc_msgSend)(desc, @selector(setInputWidth:), gw);
  ((void (*)(id, SEL, NSUInteger))objc_msgSend)(desc, @selector(setInputHeight:), gh);
  ((void (*)(id, SEL, NSUInteger))objc_msgSend)(desc, @selector(setOutputWidth:), out_w);
  ((void (*)(id, SEL, NSUInteger))objc_msgSend)(desc, @selector(setOutputHeight:), out_h);
  NSInteger mode = (pf == MTLPixelFormatRGBA16Float) ? 2 : 0;
  ((void (*)(id, SEL, NSInteger))objc_msgSend)(desc, @selector(setColorProcessingMode:), mode);
  id<MTLFXSpatialScaler> sp = ((id<MTLFXSpatialScaler> (*)(id, SEL, id))objc_msgSend)(desc, @selector(newSpatialScalerWithDevice:), dev);
  [desc release];
  if (!sp) return;
  fl->scaler = sp;
  fl->spatial_active = 1;

  for (int i = 0; i < 3; i++) {
    MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:gw height:gh mipmapped:NO];
    cd.storageMode = MTLStorageModePrivate;
    cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | [sp colorTextureUsage];
    fl->color_slot[i] = [dev newTextureWithDescriptor:cd];
  }
  MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:out_w height:out_h mipmapped:NO];
  sd.storageMode = MTLStorageModePrivate;
  sd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | [sp outputTextureUsage];
  fl->spatial_out = [dev newTextureWithDescriptor:sd];
}

static void
cb_fx_put_locked(uint64_t cb, CAMetalLayer *layer, id drawable, struct fx_layer_state *fl, uint32_t cur_idx,
                 uint32_t drawable_matches_view) {
  int empty = -1;
  for (int i = 0; i < 64; i++) {
    if (cb_fx_map[i].cb == cb) { empty = i; break; }
    if (!cb_fx_map[i].cb && empty < 0) empty = i;
  }
  int slot = empty >= 0 ? empty : (int)((cb >> 4) % 64);
  struct fx_layer_state *old_fl = cb_fx_map[slot].cb ? cb_fx_map[slot].fl : NULL;
  id old_layer = cb_fx_map[slot].cb ? cb_fx_map[slot].layer : nil;
  id old_drv = cb_fx_map[slot].cb ? cb_fx_map[slot].drawable : nil;
  cb_fx_map[slot] = (struct cb_fx_ent){
      cb, [layer retain], [drawable retain], fx_layer_retain(fl), cur_idx, drawable_matches_view
  };
  fx_sync_active_cb_count_locked();
  [old_layer release];
  [old_drv release];
  fx_layer_release(old_fl);
}

static int
cb_fx_peek_locked(uint64_t cb, CAMetalLayer *layer, struct cb_fx_ent *out) {
  for (int i = 0; i < 64; i++) {
    if (cb_fx_map[i].cb == cb && (!layer || cb_fx_map[i].layer == layer)) {
      *out = cb_fx_map[i];
      return 1;
    }
  }
  return 0;
}

static int
cb_fx_take_locked(uint64_t cb, struct cb_fx_ent *out) {
  for (int i = 0; i < 64; i++) {
    if (cb_fx_map[i].cb == cb) {
      *out = cb_fx_map[i];
      memset(&cb_fx_map[i], 0, sizeof cb_fx_map[i]);
      fx_sync_active_cb_count_locked();
      return 1;
    }
  }
  return 0;
}

static void
fx_drop_cb(uint64_t cb) {
  if (!cb || !atomic_load_explicit(&fx_active_cb_count, memory_order_acquire)) return;
  struct cb_fx_ent cbe = {0};
  os_unfair_lock_lock(&fx_lock);
  int had_cb = cb_fx_take_locked(cb, &cbe);
  os_unfair_lock_unlock(&fx_lock);
  if (had_cb) {
    if (cbe.fl && cbe.cur_idx < 3)
      atomic_store_explicit(&cbe.fl->slot_busy[cbe.cur_idx], 0, memory_order_release);
    [cbe.layer release];
    [cbe.drawable release];
    fx_layer_release(cbe.fl);
  }
}

#endif /* WMTR_FX_H */
