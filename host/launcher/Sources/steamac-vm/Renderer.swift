import CFrameGeneration
import CKrun
import Foundation
import Metal
import MetalFX
import QuartzCore

/// Uploads guest frames into an MTLTexture (swizzled per virtio-gpu format) and draws them
/// aspect-fit into a CAMetalLayer, optionally upscaled by MetalFX (`superResolution`).
/// When a drawable's command buffer completed, read by its presented handler (perf stats).
private final class CompletionTime: @unchecked Sendable {
    var at: CFTimeInterval = 0
}

final class Renderer {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let linear: MTLSamplerState
    private let nearest: MTLSamplerState
    /// One frame texture shared by three ring slots, so an upload need not wait for the previous
    /// frame's command buffer to stop sampling before it can overwrite texels.
    private let stateLock = NSLock()
    private let drawLock = NSLock()
    private let drawQueue = DispatchQueue(label: "steamac.renderer.draw", qos: .userInteractive)
    private let pacingQueue = DispatchQueue(label: "steamac.renderer.pacing", qos: .userInteractive)
    private struct FrameSlot {
        var texture: MTLTexture
        var backingBuffer: FrameBuffer?
        /// Command buffer that samples this slot last, or nil if none has. Commands on one queue
        /// start and finish in commit order, so the newest buffer stands in for the older ones.
        var user: MTLCommandBuffer?
        /// Commit order of `user`, to pick the oldest slot when all of them are still in flight.
        var seq = 0
        var isVolatile = false
        var uploading = false
        var busy: Bool { user.map { $0.status.rawValue < MTLCommandBufferStatus.completed.rawValue } ?? false }
    }
    private var slots: [FrameSlot] = []
    private var linearCache: [ObjectIdentifier: MTLTexture] = [:]
    private var pinnedBuffer: FrameBuffer?
    private var coveredByGameLayer = false
    private var needsFullUpload = false
    var needsReuploadOnUncover: Bool { stateLock.withLock { needsFullUpload } }
    func markSkippedUpload() { stateLock.withLock { needsFullUpload = true } }
    /// Slot the draw path samples: the one `upload` wrote most recently.
    private var currentSlot = 0
    /// Monotonic per-draw counter stamped into the slot a command buffer samples.
    private var useSeq = 0
    /// The texture shown last; read by the presenter for sizing and by `fitRect`/`encode`.
    var texture: MTLTexture? {
        stateLock.withLock { slots.indices.contains(currentSlot) ? slots[currentSlot].texture : nil }
    }
    /// Self-test hook: copy the next presented drawable (requires layer.framebufferOnly = false)
    /// and hand back BGRA bytes + size on a Metal completion thread.
    var captureNextDraw: (([UInt8], Int, Int) -> Void)? {
        get { stateLock.withLock { _captureNextDraw } }
        set { stateLock.withLock { _captureNextDraw = newValue } }
    }
    private var _captureNextDraw: (([UInt8], Int, Int) -> Void)?
    /// Called once, on the main queue, after a drawable has actually reached the screen.
    var onFirstOnScreen: (() -> Void)? {
        get { stateLock.withLock { _onFirstOnScreen } }
        set { stateLock.withLock { _onFirstOnScreen = newValue } }
    }
    private var _onFirstOnScreen: (() -> Void)?
    private var textureGeneration = -1
    /// The game whose frames on the scanout layer the generator doubles, set by VMView; nil = off.
    private var _generationGame: Int?
    var generationGame: Int? {
        get { stateLock.withLock { _generationGame } }
        set {
            stateLock.withLock {
                if _generationGame != newValue { deferredDraw = nil }
                _generationGame = newValue
            }
        }
    }
    var generatingFrames: Bool { generationGame != nil }
    /// Minimum time each new drawable stays on screen (`present(_:afterMinimumDuration:)`), set by
    /// VMView from the guest refresh rate and its screen (`minimumFrameDuration(...)`); 0 = the
    /// next refresh. The guest clock is not phase-locked to the Mac's, so a frame flushed near a
    /// refresh boundary was shown one refresh early or late: a 60 Hz guest on a 120 Hz display
    /// held frames for one, two or three refreshes. Now it holds every frame for two.
    private var _minimumFrameDuration: CFTimeInterval = 0
    var minimumFrameDuration: CFTimeInterval {
        get { stateLock.withLock { _minimumFrameDuration } }
        set {
            stateLock.withLock { _minimumFrameDuration = newValue }
            PerfStats.instance.setMinimumFrameDuration(newValue)
        }
    }
    /// Main thread: drawables presented with a minimum duration and not yet on screen. While one
    /// waits, a new frame is drawn once it is shown instead of blocking the main thread (input)
    /// in nextDrawable: the drawable on screen, the one the compositor is still releasing and a
    /// waiting one already take the layer's three. The texture then holds the newest frame.
    private var queuedPresents = 0
    private var lastQueuedPresent: CFTimeInterval = 0
    private var deferredDraw: (layer: CAMetalLayer, stamp: PerfStats.FrameStamp?)?
    /// A presented handler can be missed (a window going off screen): after this long the count
    /// is ignored, and a timer draws a deferred frame even if the guest sends no new one.
    private static let presentedHandlerTimeout: CFTimeInterval = 0.1
    private var deferredDrawTimerArmed = false

    /// The whole display refreshes that fit in one guest frame (`refreshInterval`: the screen's
    /// shortest, `NSScreen.minimumRefreshInterval`), less 0.5 ms so a display a little slower
    /// than its nominal rate still shows the frame at that refresh, not the next. Never longer
    /// than a guest frame, so it cannot slow the guest down: 60 Hz on 120 or 240 Hz holds every
    /// frame for 2 or 4 refreshes, on 144 Hz for 2 or 3 as the ratio requires (never 1); 0 when
    /// not even two refreshes fit (60 Hz on a 60 or 100 Hz display: nothing to even out).
    /// `STEAMAC_EVEN_PACING=0` restores presenting at the next refresh.
    static func minimumFrameDuration(guestRefresh: Int, refreshInterval: CFTimeInterval,
                                     environment: [String: String]) -> CFTimeInterval {
        let slack: CFTimeInterval = 0.0005
        guard environment["STEAMAC_EVEN_PACING"] != "0", guestRefresh > 0, refreshInterval > slack else { return 0 }
        let refreshes = ((1 / CFTimeInterval(guestRefresh) + slack) / refreshInterval).rounded(.down)
        return refreshes >= 2 ? refreshes * refreshInterval - slack : 0
    }
    static let layerFormat: MTLPixelFormat = .bgra8Unorm
    /// Ring size: enough that two frames in flight leave a slot to write while a third draws.
    private static let slotCount = 3

    /// MetalFX spatial upscaling of the guest frame to its on-screen pixel size whenever that is
    /// larger (Settings > Display, "MetalFX super resolution"); otherwise the plain linear/nearest draw.
    var superResolution: Bool {
        get { stateLock.withLock { _superResolution } }
        set { stateLock.withLock { _superResolution = newValue; if !newValue { releaseScaler() } } }
    }
    private var _superResolution = false
    /// Lower-game-resolution mode (Settings > Display > "Upscale lower game resolutions"): set by the
    /// window while the guest shows the game's own size. nil = off (no cost, the code path above is
    /// unchanged). Set: MetalFX runs for upscales up to this factor per axis (even without
    /// `superResolution`); larger ones use the bilinear draw (no MetalFX, crisp integer nearest off).
    var upscaleCap: Double? {
        get { stateLock.withLock { _upscaleCap } }
        set { stateLock.withLock { _upscaleCap = newValue } }
    }
    private var _upscaleCap: Double? = nil
    /// The MetalFX spatial scaler runs on this Mac's GPU (every Apple silicon Mac).
    static let superResolutionSupported: Bool =
        MTLCreateSystemDefaultDevice().map { MTLFXSpatialScalerDescriptor.supportsDevice($0) } ?? false
    static let frameGenerationSupported: Bool = {
        guard #available(macOS 26, *), let device = MTLCreateSystemDefaultDevice() else { return false }
        return MTLFXFrameInterpolatorDescriptor.supportsDevice(device)
    }()
    /// Scaler + its output texture for the current input format/size -> output size.
    private var scaler: MTLFXSpatialScaler?
    private var upscaled: MTLTexture?
    /// Set after a scaler could not be made (logged once); super resolution then stays off.
    private var scalerFailed = false

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct VOut { float4 pos [[position]]; float2 uv; };
    vertex VOut vmain(uint vid [[vertex_id]]) {
        const float2 p[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
        const float2 t[4] = { float2(0, 1), float2(1, 1), float2(0, 0), float2(1, 0) };
        VOut o;
        o.pos = float4(p[vid], 0, 1);
        o.uv = t[vid];
        return o;
    }
    fragment float4 fmain(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        return float4(tex.sample(s, in.uv).rgb, 1.0);
    }
    """

    init() {
        guard let device = MTLCreateSystemDefaultDevice() else { fatal("no Metal device") }
        self.device = device
        queue = device.makeCommandQueue()!
        do {
            let lib = try device.makeLibrary(source: Renderer.shaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "vmain")
            desc.fragmentFunction = lib.makeFunction(name: "fmain")
            desc.colorAttachments[0].pixelFormat = Renderer.layerFormat
            pipeline = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            fatal("Metal pipeline: \(error)")
        }
        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear; sd.magFilter = .linear
        sd.sAddressMode = .clampToEdge; sd.tAddressMode = .clampToEdge
        linear = device.makeSamplerState(descriptor: sd)!
        sd.minFilter = .nearest; sd.magFilter = .nearest
        nearest = device.makeSamplerState(descriptor: sd)!
    }

    deinit {
        pinnedBuffer?.unpin()
    }

    private func setPinnedBufferLocked(_ b: FrameBuffer?) {
        guard pinnedBuffer !== b else { return }
        pinnedBuffer?.unpin()
        b?.pin()
        pinnedBuffer = b
    }

    /// Texture pixel format + swizzle presenting the frame bytes as RGB.
    static func textureLayout(for format: UInt32) -> (MTLPixelFormat, MTLTextureSwizzleChannels) {
        switch Int32(format) {
        case KRUN_RESOURCE_FORMAT_B_G_R_A, KRUN_RESOURCE_FORMAT_B_G_R_X:
            return (.bgra8Unorm, MTLTextureSwizzleChannels(red: .red, green: .green, blue: .blue, alpha: .one))
        case KRUN_RESOURCE_FORMAT_A_R_G_B, KRUN_RESOURCE_FORMAT_X_R_G_B:
            // bytes A R G B -> rgba8 channels r=A g=R b=G a=B
            return (.rgba8Unorm, MTLTextureSwizzleChannels(red: .green, green: .blue, blue: .alpha, alpha: .one))
        case KRUN_RESOURCE_FORMAT_X_B_G_R, KRUN_RESOURCE_FORMAT_A_B_G_R:
            // bytes X B G R -> r=X g=B b=G a=R
            return (.rgba8Unorm, MTLTextureSwizzleChannels(red: .alpha, green: .blue, blue: .green, alpha: .one))
        default: // R8G8B8A8 / R8G8B8X8
            return (.rgba8Unorm, MTLTextureSwizzleChannels(red: .red, green: .green, blue: .blue, alpha: .one))
        }
    }

    /// Upload the damaged part of `frame` (zero-copy linear MTLBuffer when alignment holds, else
    /// tile-swizzled replace into a free ring slot).
    func upload(_ frame: TakenFrame) {
        let b = frame.buffer
        let (pf, swizzle) = Renderer.textureLayout(for: b.format)
        let key = ObjectIdentifier(b)

        stateLock.lock()
        if textureGeneration != frame.generation {
            linearCache.removeAll()
        }
        var linearTex = linearCache[key]
        if linearTex == nil, let ltex = b.makeLinearTexture(device: device, pixelFormat: pf, swizzle: swizzle) {
            linearCache[key] = ltex
            linearTex = ltex
        }
        if let linearTex {
            if let reused = slots.first(where: { $0.backingBuffer === b && $0.busy })?.user {
                stateLock.unlock()
                reused.waitUntilCompleted()
                stateLock.lock()
            }
            if slots.isEmpty || textureGeneration != frame.generation
                || slots[0].texture.width != b.width || slots[0].texture.height != b.height
                || slots[0].backingBuffer == nil {
                setPinnedBufferLocked(b)
                slots = (0..<Renderer.slotCount).map { _ in
                    FrameSlot(texture: linearTex, backingBuffer: b)
                }
                currentSlot = 0
                textureGeneration = frame.generation
            }
            var chosen = currentSlot
            if slots[chosen].busy {
                if let free = slots.indices.first(where: { !slots[$0].busy }) {
                    chosen = free
                } else {
                    chosen = slots.indices.min { slots[$0].seq < slots[$1].seq } ?? chosen
                    let cbWait = slots[chosen].user
                    stateLock.unlock()
                    cbWait?.waitUntilCompleted()
                    stateLock.lock()
                }
                guard slots.indices.contains(chosen), textureGeneration == frame.generation else {
                    stateLock.unlock()
                    return
                }
                currentSlot = chosen
            }
            if slots[chosen].backingBuffer !== b {
                slots[chosen].backingBuffer = b
            }
            setPinnedBufferLocked(b)
            slots[chosen].texture = linearTex
            slots[chosen].user = nil
            needsFullUpload = false
            stateLock.unlock()
            return
        }

        var full = frame.damage == nil || needsFullUpload
        let curTex = slots.indices.contains(currentSlot) ? slots[currentSlot].texture : nil
        var purged = false
        if let _ = curTex, slots.indices.contains(currentSlot), slots[currentSlot].isVolatile {
            slots[currentSlot].isVolatile = false
            purged = slots[currentSlot].texture.setPurgeableState(.nonVolatile) == .empty
        }
        if curTex == nil || purged || textureGeneration != frame.generation
            || curTex!.width != b.width || curTex!.height != b.height
            || slots[0].backingBuffer != nil {
            setPinnedBufferLocked(nil)
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pf, width: b.width, height: b.height, mipmapped: false)
            td.usage = .shaderRead
            td.storageMode = .shared
            td.swizzle = swizzle
            slots = (0..<Renderer.slotCount).compactMap { _ in
                device.makeTexture(descriptor: td).map { FrameSlot(texture: $0) }
            }
            currentSlot = 0
            textureGeneration = frame.generation
            full = true
        }
        guard !slots.isEmpty else { stateLock.unlock(); return }
        var chosen = currentSlot
        if slots[chosen].busy {
            if let free = slots.indices.first(where: { !slots[$0].busy }) {
                // A free slot's texels are not the frame the damage rect was measured against.
                chosen = free
            } else {
                // Every slot is in flight: wait for the oldest command buffer, as before.
                chosen = slots.indices.min { slots[$0].seq < slots[$1].seq } ?? chosen
                let cbWait = slots[chosen].user
                stateLock.unlock()
                cbWait?.waitUntilCompleted()
                stateLock.lock()
            }
            guard slots.indices.contains(chosen), textureGeneration == frame.generation else {
                stateLock.unlock()
                return
            }
            full = true
            currentSlot = chosen
        }
        if slots[chosen].isVolatile {
            slots[chosen].isVolatile = false
            if slots[chosen].texture.setPurgeableState(.nonVolatile) == .empty {
                full = true
            }
        }
        let rect: DamageRect
        if full {
            rect = DamageRect(x0: 0, y0: 0, x1: b.width, y1: b.height)
        } else if let r = frame.damage!.clamped(width: b.width, height: b.height) {
            rect = r
        } else {
            stateLock.unlock()
            return
        }
        slots[chosen].user = nil
        needsFullUpload = false
        slots[chosen].uploading = true
        let uploadGen = textureGeneration
        let targetTex = slots[chosen].texture
        stateLock.unlock()
        defer {
            stateLock.withLock {
                guard textureGeneration == uploadGen,
                      slots.indices.contains(chosen),
                      slots[chosen].texture === targetTex else { return }
                slots[chosen].uploading = false
                if coveredByGameLayer && slots[chosen].backingBuffer == nil
                    && !slots[chosen].busy && !slots[chosen].isVolatile {
                    _ = slots[chosen].texture.setPurgeableState(.volatile)
                    slots[chosen].isVolatile = true
                }
            }
        }
        let srcPtr = b.ptr.advanced(by: rect.y0 * b.stride + rect.x0 * 4)
        targetTex.replace(region: MTLRegionMake2D(rect.x0, rect.y0, rect.x1 - rect.x0, rect.y1 - rect.y0),
                          mipmapLevel: 0, withBytes: srcPtr, bytesPerRow: b.stride)
    }

    /// Use the window queue so the next upload waits for every reader of the shared scanout: the
    /// capture samples `texture` (the current slot), which stays in use until `cb` completes.
    func submitCapture(_ encode: (MTLCommandBuffer, MTLTexture?) -> Bool) {
        guard let cb = queue.makeCommandBuffer() else { return }
        stateLock.withLock {
            let idx = slots.indices.contains(currentSlot) ? currentSlot : -1
            var tex = idx >= 0 ? slots[idx].texture : nil
            if idx >= 0, slots[idx].isVolatile {
                slots[idx].isVolatile = false
                if slots[idx].texture.setPurgeableState(.nonVolatile) == .empty {
                    tex = nil
                    needsFullUpload = true
                }
            }
            guard encode(cb, tex) else { return }
            if idx >= 0, tex != nil {
                slots[idx].user = cb
                slots[idx].backingBuffer?.markGPUUse(cb)
                useSeq += 1
                slots[idx].seq = useSeq
            }
            cb.commit()
        }
    }

    func enqueueDraw(to layer: CAMetalLayer, stamp: PerfStats.FrameStamp? = nil) {
        drawQueue.async { [weak self] in
            self?.draw(to: layer, stamp: stamp)
        }
    }

    func dropTexture() {
        stateLock.withLock {
            setPinnedBufferLocked(nil)
            slots = []
            linearCache.removeAll()
            currentSlot = 0
            textureGeneration = -1
            needsFullUpload = false
            releaseScaler()
        }
    }

    /// Aspect-fit rect of the texture inside a target of `size` (pixels).
    func fitRect(in size: CGSize) -> CGRect {
        guard let t = texture, size.width > 0, size.height > 0 else { return .zero }
        return Renderer.fit(content: CGSize(width: t.width, height: t.height), in: CGRect(origin: .zero, size: size))
    }

    static func fit(content: CGSize, in bounds: CGRect) -> CGRect {
        guard content.width > 0, content.height > 0 else { return bounds }
        let s = min(bounds.width / content.width, bounds.height / content.height)
        let w = content.width * s, h = content.height * s
        return CGRect(x: bounds.minX + (bounds.width - w) / 2, y: bounds.minY + (bounds.height - h) / 2, width: w, height: h)
    }

    @discardableResult
    func setCoveredByGameLayer(_ covered: Bool) -> Bool {
        stateLock.withLock {
            guard covered != coveredByGameLayer else { return false }
            coveredByGameLayer = covered
            if covered {
                releaseScaler()
                for i in slots.indices where slots[i].backingBuffer == nil && !slots[i].busy && !slots[i].uploading && !slots[i].isVolatile {
                    _ = slots[i].texture.setPurgeableState(.volatile)
                    slots[i].isVolatile = true
                }
                return false
            }
            var purged = false
            if slots.indices.contains(currentSlot), slots[currentSlot].isVolatile {
                slots[currentSlot].isVolatile = false
                if slots[currentSlot].texture.setPurgeableState(.nonVolatile) == .empty {
                    purged = true
                    needsFullUpload = true
                }
            }
            return needsFullUpload || purged
        }
    }

    private func releaseScaler() {
        scaler = nil
        upscaled = nil
    }

    /// A scaler (and output texture) from `texture` to `width` x `height`, reused while those match.
    private func scaler(for texture: MTLTexture, width: Int, height: Int) -> (MTLFXSpatialScaler, MTLTexture)? {
        if let s = scaler, let out = upscaled, s.inputWidth == texture.width, s.inputHeight == texture.height,
           s.colorTextureFormat == texture.pixelFormat, s.outputWidth == width, s.outputHeight == height {
            return (s, out)
        }
        releaseScaler()
        guard !scalerFailed else { return nil }
        let sd = MTLFXSpatialScalerDescriptor()
        sd.inputWidth = texture.width
        sd.inputHeight = texture.height
        sd.outputWidth = width
        sd.outputHeight = height
        sd.colorTextureFormat = texture.pixelFormat
        sd.outputTextureFormat = Renderer.layerFormat
        sd.colorProcessingMode = .perceptual   // guest scanouts hold sRGB-encoded 8-bit values
        guard Renderer.superResolutionSupported, let s = sd.makeSpatialScaler(device: device) else {
            log("display: MetalFX spatial scaler unavailable on \(device.name); drawing without super resolution")
            scalerFailed = true
            return nil
        }
        guard texture.usage.contains(s.colorTextureUsage) else {
            log("display: MetalFX needs input usage \(s.colorTextureUsage.rawValue), the frame texture has "
                + "\(texture.usage.rawValue); drawing without super resolution")
            scalerFailed = true
            return nil
        }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.layerFormat, width: width, height: height, mipmapped: false)
        td.usage = s.outputTextureUsage.union(.shaderRead)
        td.storageMode = .private
        guard let out = device.makeTexture(descriptor: td) else { return nil }
        s.outputTexture = out
        s.inputContentWidth = texture.width
        s.inputContentHeight = texture.height
        scaler = s
        upscaled = out
        log("display: MetalFX super resolution \(texture.width)x\(texture.height) -> \(width)x\(height)")
        return (s, out)
    }

    private func markCurrentSlotUsedLocked(by cb: MTLCommandBuffer) {
        guard slots.indices.contains(currentSlot) else { return }
        slots[currentSlot].user = cb
        slots[currentSlot].backingBuffer?.markGPUUse(cb)
        useSeq += 1
        slots[currentSlot].seq = useSeq
    }

    private func encodeLocked(into target: MTLTexture, commandBuffer cb: MTLCommandBuffer) {
        // Caller holds stateLock.
        var srcTexture = slots.indices.contains(currentSlot) ? slots[currentSlot].texture : nil
        if slots.indices.contains(currentSlot), slots[currentSlot].isVolatile {
            slots[currentSlot].isVolatile = false
            if slots[currentSlot].texture.setPurgeableState(.nonVolatile) == .empty {
                srcTexture = nil
                needsFullUpload = true
            }
        }
        var source = srcTexture, vp = MTLViewport(), nearestSampling = false
        if let srcTexture {
            let fit = Renderer.fit(content: CGSize(width: srcTexture.width, height: srcTexture.height),
                                   in: CGRect(origin: .zero, size: CGSize(width: target.width, height: target.height)))
            vp = MTLViewport(originX: Double(fit.minX.rounded()), originY: Double(fit.minY.rounded()),
                             width: Double(fit.width.rounded()), height: Double(fit.height.rounded()), znear: 0, zfar: 1)
            let sx = vp.width / Double(srcTexture.width), sy = vp.height / Double(srcTexture.height)
            nearestSampling = _upscaleCap == nil && sx >= 1 && abs(sx - sx.rounded()) < 0.001 && abs(sy - sx) < 0.001
            let metalFXAllowed = _upscaleCap.map { max(sx, sy) <= $0 } ?? _superResolution
            if metalFXAllowed, sx > 1, sy > 1,
               case let (s, out)? = scaler(for: srcTexture, width: Int(vp.width), height: Int(vp.height)) {
                s.colorTexture = srcTexture   // a new frame texture of the same size reuses the scaler
                s.encode(commandBuffer: cb)
                source = out
                nearestSampling = true
            }
        }
        let fullCover = source != nil
            && Int(vp.originX) == 0 && Int(vp.originY) == 0
            && Int(vp.width) == target.width && Int(vp.height) == target.height
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        rp.colorAttachments[0].loadAction = fullCover ? .dontCare : .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        if let source {
            enc.setViewport(vp)
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentTexture(source, index: 0)
            enc.setFragmentSamplerState(nearestSampling ? nearest : linear, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        enc.endEncoding()
    }

    /// Caller holds stateLock. Keep the newest guest frame's stamp, also over a plain redraw.
    private func deferDrawLocked(to layer: CAMetalLayer, stamp: PerfStats.FrameStamp?, by delay: CFTimeInterval) {
        let held = deferredDraw?.stamp
        let newest = stamp.map { new in held.map { new.flushedAt >= $0.flushedAt ? new : $0 } ?? new } ?? held
        deferredDraw = (layer, newest)
        guard !deferredDrawTimerArmed else { return }
        deferredDrawTimerArmed = true
        pacingQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.stateLock.withLock { self.deferredDrawTimerArmed = false }
            self.drawDeferred()
        }
    }

    private func drawDeferred() {
        let pending = stateLock.withLock { () -> (layer: CAMetalLayer, stamp: PerfStats.FrameStamp?)? in
            let d = deferredDraw
            deferredDraw = nil
            return d
        }
        if let pending { draw(to: pending.layer, stamp: pending.stamp, again: true) }
    }

    /// Only a new guest frame has a `stamp` (its times are zero if perf stats are off).
    func draw(to layer: CAMetalLayer, stamp: PerfStats.FrameStamp? = nil, again: Bool = false) {
        drawLock.lock()
        defer { drawLock.unlock() }

        let generating = generatingFrames
        if generating, stamp != nil, !again { fx_framegen_scanout_arrived(layer) }
        let minDur = minimumFrameDuration
        let paced = minDur > 0

        stateLock.lock()
        if paced, queuedPresents >= 2 {
            let waited = CACurrentMediaTime() - lastQueuedPresent
            if waited < Self.presentedHandlerTimeout {
                deferDrawLocked(to: layer, stamp: stamp, by: Self.presentedHandlerTimeout - waited)
                stateLock.unlock()
                return
            }
            queuedPresents = 0
        }
        if generating, stamp != nil {
            // gamescope also repaints for the pointer and overlays: keep to the rate that leaves room for
            // generated frames, always with the newest picture.
            let delay = fx_framegen_scanout_delay(layer)
            if delay > 0 {
                deferDrawLocked(to: layer, stamp: stamp, by: delay)
                stateLock.unlock()
                return
            }
        }
        deferredDraw = nil
        let wantFirstOnScreen = _onFirstOnScreen != nil
        // Resizes, screenshots and the initial HUD attachment need a native present.
        let generate = generating && stamp != nil && _captureNextDraw == nil && !wantFirstOnScreen
            && slots.indices.contains(currentSlot)
        stateLock.unlock()

        let perf = (stamp?.flushedAt ?? 0) > 0 ? PerfStats.shared : nil
        let t0 = perf != nil ? CACurrentMediaTime() : 0
        guard layer.drawableSize.width >= 1, layer.drawableSize.height >= 1,
              let cb = queue.makeCommandBuffer() else { return }
        if generate {
            let completed = perf.map { _ in CompletionTime() }
            let presented: ((Double) -> Void)? = completed.map { timing in
                { at in perf?.presented(at: at, completedAt: timing.at) }
            }
            // Held until the commit: an upload must see this buffer as the reader of its slot.
            stateLock.lock()
            let result = fx_framegen_scanout(layer, cb, minDur, { target in
                self.encodeLocked(into: target, commandBuffer: cb)
                self.markCurrentSlotUsedLocked(by: cb)
                if let perf, let completed, let stamp {
                    cb.addCompletedHandler { _ in
                        completed.at = CACurrentMediaTime()
                        perf.rendered(stamp)
                    }
                }
            }, presented)
            if result == .taken { cb.commit() }
            if result == .busy { deferDrawLocked(to: layer, stamp: stamp, by: 0.004) }
            stateLock.unlock()
            if result == .taken || result == .busy { return }
        } else if generating {
            fx_framegen_invalidate(layer)
        }
        if paced {
            stateLock.withLock {
                queuedPresents += 1
                lastQueuedPresent = CACurrentMediaTime()
            }
        }
        guard let drawable = layer.nextDrawable() else {
            if paced { stateLock.withLock { queuedPresents = max(0, queuedPresents - 1) } }
            return
        }
        if wantFirstOnScreen {
            drawable.addPresentedHandler { [weak self] d in
                guard d.presentedTime > 0 else { return }   // dropped, or the window is not on screen yet
                DispatchQueue.main.async {
                    guard let self, let f = self.onFirstOnScreen else { return }
                    self.onFirstOnScreen = nil
                    f()
                }
            }
        }
        if let perf {
            perf.waitedForDrawable(ms: (CACurrentMediaTime() - t0) * 1000)
            let completed = CompletionTime()
            cb.addCompletedHandler { _ in
                completed.at = CACurrentMediaTime()
                if let stamp { perf.rendered(stamp) }
            }
            drawable.addPresentedHandler { d in perf.presented(at: d.presentedTime, completedAt: completed.at) }
        }

        stateLock.lock()
        let capture = !drawable.texture.isFramebufferOnly ? _captureNextDraw : nil
        if capture != nil { _captureNextDraw = nil }
        encodeLocked(into: drawable.texture, commandBuffer: cb)
        markCurrentSlotUsedLocked(by: cb)
        if let capture {
            let t = drawable.texture
            let w = t.width, h = t.height
            if let buf = device.makeBuffer(length: w * h * 4, options: .storageModeShared),
               let blit = cb.makeBlitCommandEncoder() {
                blit.copy(from: t, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: w, height: h, depth: 1), to: buf, destinationOffset: 0,
                          destinationBytesPerRow: w * 4, destinationBytesPerImage: w * h * 4)
                blit.endEncoding()
                cb.addCompletedHandler { _ in
                    capture(Array(UnsafeBufferPointer(start: buf.contents().assumingMemoryBound(to: UInt8.self), count: w * h * 4)), w, h)
                }
            }
        }
        if paced {
            drawable.addPresentedHandler { [weak self] _ in
                guard let self else { return }
                self.pacingQueue.async {
                    self.stateLock.withLock { self.queuedPresents = max(0, self.queuedPresents - 1) }
                    self.drawDeferred()
                }
            }
            cb.present(drawable, afterMinimumDuration: minDur)
        } else {
            cb.present(drawable)
        }
        cb.commit()
        stateLock.unlock()
    }

    /// Render exactly like `draw(to:)` into an offscreen BGRA texture and read it back
    /// (used by the display self-test to verify swizzles/scaling without screen capture).
    func renderOffscreen(width: Int, height: Int) -> [UInt8] {
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.layerFormat, width: width, height: height, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]
        td.storageMode = .shared
        let target = device.makeTexture(descriptor: td)!
        let cb = queue.makeCommandBuffer()!
        stateLock.withLock {
            encodeLocked(into: target, commandBuffer: cb)
        }
        cb.commit()
        cb.waitUntilCompleted()
        var out = [UInt8](repeating: 0, count: width * height * 4)
        out.withUnsafeMutableBytes { p in
            target.getBytes(p.baseAddress!, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return out
    }
}
