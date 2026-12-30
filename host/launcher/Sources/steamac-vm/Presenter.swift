import AppKit
import CFrameGeneration
import Darwin
import Foundation
import MachO
import Metal
import QuartzCore
import os

/// Optional runtime bridge to `libwmtr_host.dylib` (loaded on demand by `libkrun` with RTLD_LOCAL).
enum WmtrHostBridge {
    private static let lock = NSLock()
    private static var cachedHandle: UnsafeMutableRawPointer?
    private static var lastBacking: (widthPx: UInt32, heightPx: UInt32, scale: Float, viewW: Float, viewH: Float)?
    private static var lastFX: (spatial: Bool, upscaleCap: Double?, renderScale: Double)?
    private static var lastCursorImage: (data: Data, width: Int, height: Int, bytesPerRow: Int, generation: UInt64)?

    private typealias SetBackingFn = @convention(c) (UInt32, UInt32, Float, Float, Float) -> Void
    private typealias CursorImageFn = @convention(c) (UnsafeRawPointer?, UInt32, UInt32, UInt32, UInt64) -> Void
    private typealias CursorStateFn = @convention(c) (Int32, Int32, Float, Float, Float, Float) -> Void
    private typealias FXConfigureFn = @convention(c) (Int32, Int32, Float, Float) -> Void

    private static var lastDiscoverAttempt: CFTimeInterval = -.infinity
    private static var allResolved = false
    private static var cachedSetBacking: SetBackingFn?
    private static var cachedCursorImage: CursorImageFn?
    private static var cachedCursorState: CursorStateFn?
    private static var cachedFXConfigure: FXConfigureFn?

    private static func resolveHandleLocked(allowDyldScan: Bool) -> UnsafeMutableRawPointer? {
        if let h = cachedHandle { return h }
        var paths: [String] = []
        if let env = getenv("STEAMAC_WMTR_LIB") { paths.append(String(cString: env)) }
        paths.append("libwmtr_host.dylib")
        paths.append("@rpath/libwmtr_host.dylib")
        if allowDyldScan {
            let count = _dyld_image_count()
            for i in 0..<count {
                if let cName = _dyld_get_image_name(i) {
                    let s = String(cString: cName)
                    if s.hasSuffix("/libwmtr_host.dylib") { paths.append(s) }
                }
            }
        }
        for p in paths {
            if let h = dlopen(p, RTLD_NOLOAD | RTLD_LAZY) {
                cachedHandle = h
                return h
            }
        }
        return nil
    }

    private static func cacheSymbolsLocked(from handle: UnsafeMutableRawPointer) {
        if cachedSetBacking == nil, let s = dlsym(handle, "wmtr_view_set_backing") {
            cachedSetBacking = unsafeBitCast(s, to: SetBackingFn.self)
        }
        if cachedCursorImage == nil, let s = dlsym(handle, "wmtr_cursor_set_image") {
            cachedCursorImage = unsafeBitCast(s, to: CursorImageFn.self)
        }
        if cachedCursorState == nil, let s = dlsym(handle, "wmtr_cursor_set_state") {
            cachedCursorState = unsafeBitCast(s, to: CursorStateFn.self)
        }
        if cachedFXConfigure == nil, let s = dlsym(handle, "wmtr_fx_configure") {
            cachedFXConfigure = unsafeBitCast(s, to: FXConfigureFn.self)
        }
        allResolved = cachedSetBacking != nil && cachedCursorImage != nil && cachedCursorState != nil
            && cachedFXConfigure != nil
    }

    private static func ensureResolved(forceDiscovery: Bool = false) {
        lock.withLock {
            if allResolved { return }
            if cachedHandle != nil && !forceDiscovery { return }
            let now = CACurrentMediaTime()
            if !forceDiscovery && now - lastDiscoverAttempt < 2.0 { return }
            lastDiscoverAttempt = now
            let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)!
            cacheSymbolsLocked(from: rtldDefault)
            if !allResolved, let h = resolveHandleLocked(allowDyldScan: forceDiscovery || cachedHandle == nil) {
                cacheSymbolsLocked(from: h)
            }
        }
    }

    static var hasCursorBridge: Bool {
        ensureResolved()
        return lock.withLock { cachedCursorState != nil && cachedCursorImage != nil }
    }

    static func setViewBacking(widthPx: UInt32, heightPx: UInt32, scale: Float, viewW: Float, viewH: Float) {
        ensureResolved()
        let fn = lock.withLock { () -> SetBackingFn? in
            lastBacking = (widthPx, heightPx, scale, viewW, viewH)
            return cachedSetBacking
        }
        fn?(widthPx, heightPx, scale, viewW, viewH)
    }

    static func setCursorImage(_ bgra: Data, width: Int, height: Int, bytesPerRow: Int, generation: UInt64) {
        ensureResolved()
        let fn = lock.withLock { () -> CursorImageFn? in
            lastCursorImage = (bgra, width, height, bytesPerRow, generation)
            return cachedCursorImage
        }
        guard let fn else { return }
        bgra.withUnsafeBytes { ptr in
            fn(ptr.baseAddress, UInt32(width), UInt32(height), UInt32(bytesPerRow), generation)
        }
    }

    @discardableResult
    static func setCursorState(visible: Bool, suppressed: Bool,
                               normX: Float, normY: Float, normW: Float, normH: Float) -> Bool {
        ensureResolved()
        guard let fn = lock.withLock({ cachedCursorState }) else { return false }
        fn(visible ? 1 : 0, suppressed ? 1 : 0, normX, normY, normW, normH)
        return true
    }

    static func configureFX(spatial: Bool, upscaleCap: Double?, renderScale: Double) {
        ensureResolved()
        let fn = lock.withLock { () -> FXConfigureFn? in
            lastFX = (spatial, upscaleCap, renderScale)
            return cachedFXConfigure
        }
        fn?(spatial ? 1 : 0, 0, Float(upscaleCap ?? 0), Float(renderScale))
    }

    static func replayCached() {
        ensureResolved(forceDiscovery: true)
        let (fx, backing, cursor, fxFn, backingFn, cursorFn) = lock.withLock {
            (lastFX, lastBacking, lastCursorImage, cachedFXConfigure, cachedSetBacking, cachedCursorImage)
        }
        if let fx, let fxFn {
            fxFn(fx.spatial ? 1 : 0, 0, Float(fx.upscaleCap ?? 0), Float(fx.renderScale))
        }
        if let backing, let backingFn {
            backingFn(backing.widthPx, backing.heightPx, backing.scale, backing.viewW, backing.viewH)
        }
        if let cursor, let cursorFn {
            cursor.data.withUnsafeBytes { ptr in
                cursorFn(ptr.baseAddress, UInt32(cursor.width), UInt32(cursor.height),
                         UInt32(cursor.bytesPerRow), cursor.generation)
            }
        }
    }
}

/// Off-main display path: takes frames from scanout 0 on a `.userInteractive` queue, uploads
/// them to the renderer, and presents the scanout layer (skipping redraws while D2D-covered).
final class Presenter: DisplaySink {
    let display: DisplayBackend
    let renderer: Renderer
    private let renderQueue = DispatchQueue(label: "steamac.presenter.render", qos: .userInteractive)
    private weak var _view: VMView?
    var view: VMView? {
        get { lock.withLock { _view } }
        set {
            let previous = lock.withLock { () -> VMView? in
                let old = _view
                _view = newValue
                return old
            }
            if previous !== newValue {
                previous?.onUncoverScanout = nil
                newValue?.onUncoverScanout = { [weak self] force in
                    self?.reuploadLastPresented(force: force)
                }
            }
        }
    }
    var onScanoutResize: ((Int, Int) -> Void)?
    private let lock = OSAllocatedUnfairLock()
    private var pending = false
    private var _framesShown: UInt64 = 0
    var framesShown: UInt64 { lock.withLock { _framesShown } }
    /// Main thread, one-shot: runs after the next guest frame is on screen.
    private var _onNextFrame: (() -> Void)?
    var onNextFrame: (() -> Void)? {
        get { lock.withLock { _onNextFrame } }
        set { lock.withLock { _onNextFrame = newValue } }
    }
    /// Streaming observes uploads without replacing the window's one-shot frame callback.
    private var _onStreamFrame: (() -> Void)?
    var onStreamFrame: (() -> Void)? {
        get { lock.withLock { _onStreamFrame } }
        set { lock.withLock { _onStreamFrame = newValue } }
    }

    init(display: DisplayBackend, renderer: Renderer) {
        self.display = display
        self.renderer = renderer
    }

    var scanout: Scanout { display.scanouts[0] }

    // DisplaySink (GPU thread)
    func scanoutConfigured(_ s: Scanout, changed: Bool) {
        guard s.id == 0, changed, let g = s.geometry else { return }
        DispatchQueue.main.async { [weak self] in
            if let view = self?.view, view.renderer.generatingFrames { fx_framegen_invalidate(view.metalLayer) }
            self?.onScanoutResize?(g.width, g.height)
        }
    }

    /// A guest mode switch is disable_scanout (x2) followed by configure_scanout 10-80 ms later:
    /// keep showing the last frame (scaled) through it, and only blank if the scanout stays off.
    func scanoutDisabled(_ s: Scanout) {
        guard s.id == 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !self.scanout.enabled else { return }
            self.renderer.dropTexture()
            self.view?.redraw()
            self.onStreamFrame?()
        }
    }

    func framePresented(_ s: Scanout) {
        guard s.id == 0 else { return }
        let schedule = lock.withLock { () -> Bool in
            let s = !pending
            pending = true
            return s
        }
        if schedule {
            renderQueue.async { [weak self] in self?.consume() }
        }
    }

    /// Runs on `renderQueue` (or main thread if invoked directly by tests).
    func consume() {
        let (targetView, streamCb, hasNextCb) = lock.withLock { () -> (VMView?, (() -> Void)?, Bool) in
            pending = false
            return (_view, _onStreamFrame, _onNextFrame != nil)
        }

        guard let f = scanout.take() else { return }
        let skip = (targetView?.shouldSkipScanoutDraw ?? false) && streamCb == nil && !hasNextCb
        if skip {
            renderer.markSkippedUpload()
            scanout.release(f)
            lock.withLock { _framesShown &+= 1 }
            return
        }
        let perf = PerfStats.shared
        var stamp = perf?.frameTaken() ?? PerfStats.FrameStamp()
        let t0 = perf != nil ? CACurrentMediaTime() : 0
        renderer.upload(f)
        if let perf {
            let ms = (CACurrentMediaTime() - t0) * 1000
            perf.uploaded(ms: ms)
            stamp.uploadMs = ms
        }
        scanout.release(f)

        let nextCb = lock.withLock { () -> (() -> Void)? in
            _framesShown &+= 1
            let cb = _onNextFrame
            _onNextFrame = nil
            return cb
        }

        if let targetView, !targetView.shouldSkipScanoutDraw {
            renderer.draw(to: targetView.metalLayer, stamp: stamp)
        }
        if Thread.isMainThread {
            streamCb?()
            nextCb?()
        } else if streamCb != nil || nextCb != nil {
            DispatchQueue.main.async {
                streamCb?()
                nextCb?()
            }
        }
    }

    func reuploadLastPresented(force: Bool = false) {
        renderQueue.async { [weak self] in
            guard let self else { return }
            let (targetView, streamCb) = self.lock.withLock { (self._view, self._onStreamFrame) }
            if (targetView?.shouldSkipScanoutDraw ?? false) && streamCb == nil { return }
            let needUpload = force || self.renderer.needsReuploadOnUncover
            var uploaded = false
            if needUpload, let f = self.scanout.take() ?? self.scanout.takeLastPresented() {
                self.renderer.upload(f)
                self.scanout.release(f)
                uploaded = true
            }
            if let targetView, !targetView.shouldSkipScanoutDraw {
                self.renderer.draw(to: targetView.metalLayer)
            }
            if uploaded, let streamCb {
                if Thread.isMainThread {
                    streamCb()
                } else {
                    DispatchQueue.main.async { streamCb() }
                }
            }
        }
    }
}

private final class ScanoutLayerView: NSView {
    nonisolated let metalLayer = CAMetalLayer()
    override func makeBackingLayer() -> CALayer { metalLayer }
    override var isOpaque: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        metalLayer.backgroundColor = NSColor.black.cgColor
        metalLayer.isOpaque = true
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        autoresizingMask = [.width, .height]
    }

    required init?(coder: NSCoder) { fatalError() }
}

private final class GameLayerHostView: NSView {
    let gameLayer: CAMetalLayer
    override func makeBackingLayer() -> CALayer { gameLayer }
    override var isOpaque: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(frame: NSRect, layer: CAMetalLayer) {
        self.gameLayer = layer
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        autoresizingMask = [.width, .height]
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// Layer-backed container hosting the guest scanout child view and optional promoted D2D game layer view.
final class VMView: NSView {
    let renderer: Renderer
    nonisolated private let scanoutView: ScanoutLayerView
    nonisolated var metalLayer: CAMetalLayer { scanoutView.metalLayer }
    /// Transparent image layer above remoted game layers (DXMT), carrying only the X cursor
    /// when not promoted into D2D Metal cursor mode.
    private let cursorLayer = CALayer()
    var cursorSize = LauncherSettings.CursorSize.standard
    var onStreamChange: (() -> Void)?
    var onUncoverScanout: ((Bool) -> Void)?
    private var streamLayerPolicies: [CAMetalLayer: Bool] = [:]
    private(set) var attachedGameLayers: [CAMetalLayer] = []
    private(set) var promotedGameLayer: CAMetalLayer?
    private var gameHostView: GameLayerHostView?
    var isScanoutHidden: Bool { scanoutView.isHidden }
    var isGameLayerHostedByView: Bool {
        guard let g = promotedGameLayer, let host = gameHostView else { return false }
        return g.delegate === host
    }
    func isHostContentSubview(_ subview: NSView) -> Bool {
        subview === scanoutView || subview === gameHostView
    }
    private let skipScanoutLock = OSAllocatedUnfairLock(initialState: false)
    nonisolated var shouldSkipScanoutDraw: Bool {
        skipScanoutLock.withLock { $0 }
    }
    private func refreshSkipScanoutDraw() {
        let covered = promotedGameLayer != nil
            || (gameLayersVisible && !streamCaptureActive && activeGameLayer != nil)
        let skip = (covered || vrPreviewPaused) && !streamCaptureActive
        let wasSkipping = skipScanoutLock.withLock { state -> Bool in
            let old = state
            state = skip
            return old
        }
        let needsReupload = renderer.setCoveredByGameLayer(skip)
        if !skip && (wasSkipping || needsReupload) {
            if let onUncoverScanout {
                onUncoverScanout(needsReupload)
            } else {
                redraw()
            }
        }
    }

    @objc dynamic var vrPreviewPaused = false {
        didSet {
            guard oldValue != vrPreviewPaused else { return }
            Self.applyGameLayers(visible: gameLayersVisible && !vrPreviewPaused, layers: allGameLayers, parent: metalLayer)
            updateGameLayerPromotion()
            updateStreamLayers()
            Self.applyHUD(metalHUD, gameVisible: gameLayersVisible && !vrPreviewPaused, main: metalLayer,
                          gameLayers: allGameLayers, mainAttached: hudAttached)
            refreshSkipScanoutDraw()
            controller?.refreshHostCursor()
            updateCursorLayer()
        }
    }

    /// All game CAMetalLayers currently associated with this view (promoted, attached, or sublayer).
    var allGameLayers: [CAMetalLayer] {
        var out: [CAMetalLayer] = []
        var seen: Set<ObjectIdentifier> = []
        for l in attachedGameLayers where seen.insert(ObjectIdentifier(l)).inserted { out.append(l) }
        for case let l as CAMetalLayer in metalLayer.sublayers ?? []
            where seen.insert(ObjectIdentifier(l)).inserted {
            out.append(l)
        }
        if let p = promotedGameLayer, seen.insert(ObjectIdentifier(p)).inserted { out.append(p) }
        return out
    }

    @objc dynamic var streamCaptureActive = false {
        didSet {
            updateStreamLayers()
            updateGameLayerPromotion()
            refreshSkipScanoutDraw()
        }
    }

    var inFullScreenTransition = false {
        didSet {
            if oldValue != inFullScreenTransition { updateGameLayerPromotion() }
        }
    }

    var frameGenerationGame: Int? { didSet { updateFrameGeneration() } }
    private weak var generatingLayer: CAMetalLayer?

    /// The scanout layer is framebuffer-only (direct-to-display) except while the generator copies into it.
    private var clearedFramebufferOnly = false

    // Vulkan and Neptune/GPTK present through Gamescope. A visible DXMT overlay
    // replaces that picture: never interpolate the underlying desktop too.
    var frameGenerationTarget: CAMetalLayer? {
        guard gameLayersVisible, frameGenerationGame != nil, !vrPreviewPaused, !streamCaptureActive else { return nil }
        return activeGameLayer ?? metalLayer
    }

    @objc private func updateFrameGeneration() {
        let target = window?.occlusionState.contains(.visible) == true ? frameGenerationTarget : nil
        if let old = generatingLayer, old !== target { fx_framegen_configure(old, nil, 0) }
        if let target, let game = frameGenerationGame {
            fx_framegen_configure(target, window, game)
            generatingLayer = fx_framegen_for_layer(target) != nil ? target : nil
        } else {
            generatingLayer = nil
        }
        let generatesScanout = generatingLayer === metalLayer
        if generatesScanout, metalLayer.framebufferOnly {
            metalLayer.framebufferOnly = false
            clearedFramebufferOnly = true
        } else if !generatesScanout, clearedFramebufferOnly {
            metalLayer.framebufferOnly = true
            clearedFramebufferOnly = false
        }
        renderer.generationGame = generatesScanout ? frameGenerationGame : nil
        // The generator times the frames. A synced layer queues them as well: on a busy GPU nextDrawable then took
        // 15 ms, a third of the game's frames were lost and the rest came 105 ms late instead of 30. DXMT turns sync
        // off on its layers itself.
        let synced = generatingLayer !== metalLayer
        if metalLayer.displaySyncEnabled != synced { metalLayer.displaySyncEnabled = synced }
        updateGuestFrameLimit()
        if generatingLayer == nil {
            frameGenerationTimer?.invalidate()
            frameGenerationTimer = nil
            FrameGenerationMonitor.shared.stopped()
        } else if frameGenerationTimer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                guard let self, let layer = self.generatingLayer else { return }
                FrameGenerationMonitor.shared.update(fx_framegen_status(layer))
            }
            RunLoop.main.add(timer, forMode: .common)
            frameGenerationTimer = timer
        }
    }
    private var frameGenerationTimer: Timer?

    /// A game drawn by gamescope is held to the generator's rate in the guest, where it also stops rendering the
    /// rest. DXMT games wait in the generator. Only for a virtual display faster than that rate.
    var onGuestFrameLimit: ((Int) -> Void)?
    private(set) var guestFrameLimit = 0
    private func updateGuestFrameLimit() {
        let cap = Int(fx_framegen_cap(Double(window?.screen?.maximumFramesPerSecond ?? 0)))
        let limit = renderer.generatingFrames && guestRefreshRate > cap + 2 ? cap : 0
        guard limit != guestFrameLimit else { return }
        guestFrameLimit = limit
        onGuestFrameLimit?(limit)
    }

    private func updateStreamLayers() {
        let current = allGameLayers
        if streamCaptureActive {
            let liveSet = Set(current.map(ObjectIdentifier.init))
            for (layer, policy) in streamLayerPolicies where !liveSet.contains(ObjectIdentifier(layer)) {
                layer.framebufferOnly = policy
                streamLayerPolicies.removeValue(forKey: layer)
            }
            for game in current {
                if streamLayerPolicies[game] == nil { streamLayerPolicies[game] = game.framebufferOnly }
                game.framebufferOnly = false
            }
        } else {
            for (layer, policy) in streamLayerPolicies { layer.framebufferOnly = policy }
            streamLayerPolicies.removeAll()
        }
    }

    /// DXMT can set its own framebuffer policy after a layer was attached during capture.
    @objc func streamLayerChanged(_ layer: CAMetalLayer, framebufferOnly requested: NSNumber?) {
        guard allGameLayers.contains(where: { $0 === layer }) else { return }
        if let requested {
            if streamCaptureActive { streamLayerPolicies[layer] = requested.boolValue }
            layer.framebufferOnly = streamCaptureActive ? false : requested.boolValue
        }
        onStreamChange?()
    }

    var streamCursor: (CGImage, CGRect)? {
        guard cursorTracking, guestCursorVisible, !cursorSuppressed,
              let glyph = guestCursorGlyph, !lastCursorFrame.isEmpty else { return nil }
        return (glyph.image, lastCursorFrame)
    }
    static let cursorLayerName = "steamac.cursor-overlay"
    private struct CursorGlyph {
        let image: CGImage
        let xhot: Int
        let yhot: Int
    }
    /// The focused game's cursor, forwarded by the progress agent (`cursor`, `cursor-image`,
    /// `cursor-pos`). Position and size are in the focused game's X window pixels.
    private var guestCursorVisible = false
    private var guestCursorPosition: (x: Int, y: Int)?
    private var guestCursorWindow: (width: Int, height: Int)?
    private var guestCursorGlyph: CursorGlyph?
    private var cursorImageGeneration: UInt64 = 0
    private var cursorSuppressed = false
    private var lastCursorFrame: CGRect = .zero
    private var lastMetalCursorVisible = false
    /// X cursor bitmaps are small; cap guest input before multiplying dimensions.
    private static let maxCursorDimension = 256
    /// Re-applied by wmtr on attach, first present and release through gameLayersVisible's KVC setter.
    var onCursorTrackingChange: ((Bool) -> Void)?
    private(set) var cursorTracking = false
    var cursorOverlayVisible: Bool { !cursorLayer.isHidden }
    var cursorOverlayDiagnostic: String {
        guard let glyph = guestCursorGlyph, let window = guestCursorWindow else {
            return "tracking=\(cursorTracking) image=none frame-pt=\(lastCursorFrame)"
        }
        let pixels = Self.cursorFrame(position: .zero,
                                      window: CGSize(width: window.width, height: window.height),
                                      image: CGSize(width: glyph.image.width, height: glyph.image.height),
                                      hotspot: CGPoint(x: glyph.xhot, y: glyph.yhot),
                                      shown: CGRect(x: 0, y: 0, width: window.width, height: window.height),
                                      parent: .zero, flipped: true, cursorSize: cursorSize)
        return "tracking=\(cursorTracking) image=\(glyph.image.width)x\(glyph.image.height)"
            + " hotspot=\(glyph.xhot),\(glyph.yhot) window=\(window.width)x\(window.height)"
            + " size-game-px=\(pixels.size) frame-pt=\(lastCursorFrame) metal-cursor=\(promotedGameLayer != nil)"
    }

    func setCursorSuppressed(_ suppressed: Bool) {
        guard cursorSuppressed != suppressed else { return }
        cursorSuppressed = suppressed
        updateCursorLayer()
    }

    func guestCursorVisibility(_ visible: Bool) {
        guestCursorVisible = visible
        updateCursorLayer()
    }

    func guestCursorImage(width: Int, height: Int, xhot: Int, yhot: Int, bgra: Data) {
        guard width > 0, height > 0, width <= Self.maxCursorDimension, height <= Self.maxCursorDimension else { return }
        let (area, areaOverflow) = width.multipliedReportingOverflow(by: height)
        let (bytes, bytesOverflow) = area.multipliedReportingOverflow(by: 4)
        guard !areaOverflow, !bytesOverflow, bytes == bgra.count,
              let provider = CGDataProvider(data: bgra as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo.byteOrder32Little.union(
                                      CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)),
                                  provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent) else { return }
        cursorImageGeneration &+= 1
        WmtrHostBridge.setCursorImage(bgra, width: width, height: height, bytesPerRow: width * 4,
                                      generation: cursorImageGeneration)
        guestCursorGlyph = CursorGlyph(image: image, xhot: max(0, min(xhot, width - 1)),
                                       yhot: max(0, min(yhot, height - 1)))
        updateCursorLayer()
    }

    func guestCursorPosition(x: Int, y: Int, windowWidth: Int, windowHeight: Int) {
        guestCursorPosition = (x, y)
        guestCursorWindow = (windowWidth, windowHeight)
        updateCursorLayer()
    }
    /// Fallback geometry for pointer mapping before the first frame.
    var contentPixelSize: CGSize
    weak var controller: WindowController?
    private var displayDiagnosticTimer: Timer?

    init(frame: NSRect, renderer: Renderer, contentPixelSize: CGSize) {
        self.renderer = renderer
        self.contentPixelSize = contentPixelSize
        self.scanoutView = ScanoutLayerView(frame: NSRect(origin: .zero, size: frame.size))
        super.init(frame: frame)
        let initialScale = NSScreen.main?.backingScaleFactor ?? 2
        let ml = scanoutView.metalLayer
        ml.device = renderer.device
        ml.pixelFormat = Renderer.layerFormat
        ml.framebufferOnly = true
        ml.isOpaque = true
        ml.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        ml.contentsScale = initialScale
        ml.maximumDrawableCount = 3
        ml.displaySyncEnabled = true
        ml.allowsNextDrawableTimeout = true
        ml.backgroundColor = NSColor.black.cgColor
        if frame.size.width > 0 && frame.size.height > 0 {
            ml.drawableSize = CGSize(width: (frame.size.width * initialScale).rounded(),
                                     height: (frame.size.height * initialScale).rounded())
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.isOpaque = false
        cursorLayer.backgroundColor = NSColor.clear.cgColor
        cursorLayer.name = Self.cursorLayerName
        cursorLayer.zPosition = 1000   // above the remoted game CAMetalLayers when unpromoted
        cursorLayer.isHidden = true
        cursorLayer.contentsGravity = .resize
        cursorLayer.magnificationFilter = .nearest
        cursorLayer.minificationFilter = .nearest
        cursorLayer.contentsScale = initialScale
        ml.addSublayer(cursorLayer)
        CATransaction.commit()
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.backgroundColor = nil
        layer?.contents = nil
        addSubview(scanoutView, positioned: .below, relativeTo: nil)
        renderer.onFirstOnScreen = { [weak self] in
            guard let self, MetalHUD.loaded else { return }
            self.hudAttached = true
            self.metalLayer.developerHUDProperties = ["mode": "default"]
            Self.applyHUD(self.metalHUD, gameVisible: self.gameLayersVisible, main: self.metalLayer,
                          gameLayers: self.allGameLayers, mainAttached: true)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        displayDiagnosticTimer?.invalidate()
        frameGenerationTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    func updateDisplayDiagnosticTimer() {
        displayDiagnosticTimer?.invalidate()
        displayDiagnosticTimer = nil
        guard window != nil, PerfStats.shared != nil else { return }
        let timer = Timer(timeInterval: PerfStats.period, repeats: true) { [weak self] _ in
            guard PerfStats.shared != nil else {
                self?.displayDiagnosticTimer?.invalidate()
                self?.displayDiagnosticTimer = nil
                return
            }
            self?.logDisplayConfiguration(reason: "perf sample")
        }
        RunLoop.main.add(timer, forMode: .common)
        displayDiagnosticTimer = timer
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        displayDiagnosticTimer?.invalidate()
        displayDiagnosticTimer = nil
        let nc = NotificationCenter.default
        nc.removeObserver(self)
        updateFrameGeneration()
        guard let window else { return }
        nc.addObserver(self, selector: #selector(updateFrameGeneration),
                       name: NSWindow.didChangeOcclusionStateNotification, object: window)
        nc.addObserver(self, selector: #selector(displayConfigurationChanged(_:)),
                       name: NSWindow.didChangeScreenNotification, object: window)
        nc.addObserver(self, selector: #selector(displayConfigurationChanged(_:)),
                       name: NSApplication.didChangeScreenParametersNotification, object: nil)
        syncBackingMetricsToHost()
        updateDrawableSize()
        logDisplayConfiguration(reason: "window attached")
        updateFramePacing()
        updateGameLayerPromotion()
        updateDisplayDiagnosticTimer()
    }

    @objc private func displayConfigurationChanged(_ notification: Notification) {
        syncBackingMetricsToHost()
        updateDrawableSize()
        logDisplayConfiguration(reason: notification.name.rawValue)
        updateFramePacing()
    }

    /// The guest's virtual refresh rate (EDID), for Renderer.minimumFrameDuration.
    var guestRefreshRate = 0 { didSet { updateFramePacing() } }
    private var framePacingLogged = false

    /// Recomputed when the window changes screens or a screen's mode changes: whole refreshes
    /// of this screen per guest frame.
    private func updateFramePacing() {
        updateGuestFrameLimit()
        guard guestRefreshRate > 0, let screen = window?.screen else { return }
        let d = Renderer.minimumFrameDuration(guestRefresh: guestRefreshRate,
                                              refreshInterval: screen.minimumRefreshInterval,
                                              environment: ProcessInfo.processInfo.environment)
        guard d != renderer.minimumFrameDuration || !framePacingLogged else { return }
        framePacingLogged = true
        renderer.minimumFrameDuration = d
        let range = String(format: "%.3f/%.3f ms", screen.minimumRefreshInterval * 1000,
                           screen.maximumRefreshInterval * 1000)
        log(d > 0
            ? String(format: "display pacing: guest frames stay on screen at least %.2f ms (guest %d Hz, host refresh %@)",
                     d * 1000, guestRefreshRate, range)
            : "display pacing: guest frames shown at the next refresh (guest \(guestRefreshRate) Hz, host refresh \(range))")
    }

    private func logDisplayConfiguration(reason: String) {
        guard let window, let screen = window.screen,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return }
        let id = CGDirectDisplayID(number.uint32Value)
        let mode = CGDisplayCopyDisplayMode(id)
        let hostMode = mode.map {
            "\($0.pixelWidth)x\($0.pixelHeight)@\(String(format: "%.3f", $0.refreshRate)) Hz"
        } ?? "unavailable"
        func policy(_ layer: CAMetalLayer) -> String {
            "\(ObjectIdentifier(layer)) \(Int(layer.drawableSize.width))x\(Int(layer.drawableSize.height))"
                + " hidden=\(layer.isHidden) sync=\(layer.displaySyncEnabled)"
                + " drawables=\(layer.maximumDrawableCount) timeout=\(layer.allowsNextDrawableTimeout)"
        }
        let games = allGameLayers
        log("display pacing: \(reason); host \"\(screen.localizedName)\" id=\(id) builtin=\(CGDisplayIsBuiltin(id) != 0)"
            + " mode=\(hostMode) max-fps=\(screen.maximumFramesPerSecond)"
            + " refresh-ms min/max/granularity="
            + String(format: "%.3f/%.3f/%.3f", screen.minimumRefreshInterval * 1000,
                     screen.maximumRefreshInterval * 1000, screen.displayUpdateGranularity * 1000)
            + " backing-scale=\(window.backingScaleFactor) fullscreen=\(window.styleMask.contains(.fullScreen))"
            + " promoted=\(promotedGameLayer != nil) scanout-hidden=\(scanoutView.isHidden)"
            + " guest-layer={\(policy(metalLayer))} game-visible=\(gameLayersVisible)"
            + " game-layers=[\(games.map { policy($0) }.joined(separator: "; "))]"
            + "; scanout perf shown is estimated, not DXMT game presentation timing")
    }

    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        scanoutView.frame = bounds
        gameHostView?.frame = bounds
        syncBackingMetricsToHost()
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncBackingMetricsToHost()
        updateDrawableSize()
        logDisplayConfiguration(reason: "backing properties changed")
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        scanoutView.frame = bounds
        gameHostView?.frame = bounds
        syncBackingMetricsToHost()
        updateDrawableSize()
    }

    func syncBackingMetricsToHost() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let backing = convertToBacking(bounds.size)
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        WmtrHostBridge.setViewBacking(
            widthPx: UInt32(max(1, Int(backing.width.rounded()))),
            heightPx: UInt32(max(1, Int(backing.height.rounded()))),
            scale: Float(scale),
            viewW: Float(bounds.width),
            viewH: Float(bounds.height)
        )
    }

    // Mouse events go to the controller (window.acceptsMouseMovedEvents delivers mouseMoved here).
    override func mouseMoved(with e: NSEvent) { controller?.pointerMoved(e) }
    override func mouseDragged(with e: NSEvent) { controller?.pointerMoved(e) }
    override func rightMouseDragged(with e: NSEvent) { controller?.pointerMoved(e) }
    override func otherMouseDragged(with e: NSEvent) { controller?.pointerMoved(e) }
    override func mouseDown(with e: NSEvent) { controller?.pointerButton(e, down: true) }
    override func mouseUp(with e: NSEvent) { controller?.pointerButton(e, down: false) }
    override func rightMouseDown(with e: NSEvent) { controller?.pointerButton(e, down: true) }
    override func rightMouseUp(with e: NSEvent) { controller?.pointerButton(e, down: false) }
    override func otherMouseDown(with e: NSEvent) { controller?.pointerButton(e, down: true) }
    override func otherMouseUp(with e: NSEvent) { controller?.pointerButton(e, down: false) }
    override func scrollWheel(with e: NSEvent) { controller?.scroll(e) }

    // Leaving the view shows the Mac cursor again (it is hidden over the picture, see
    // WindowController.updateHostCursor): no mouseMoved arrives once the pointer is elsewhere.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if trackingAreas.isEmpty {
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                           owner: self))
        }
    }
    override func mouseExited(with e: NSEvent) { controller?.pointerExited() }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.contentsScale = scale
        cursorLayer.contentsScale = scale
        for game in allGameLayers {
            if game === promotedGameLayer {
                if game.contentsScale != scale { game.contentsScale = scale }
            } else {
                Self.alignGameLayer(game, scale: scale, bounds: metalLayer.bounds)
            }
        }
        CATransaction.commit()
        let backing = convertToBacking(bounds.size)
        let size = CGSize(width: backing.width.rounded(), height: backing.height.rounded())
        if size != metalLayer.drawableSize && size.width > 0 && size.height > 0 {
            metalLayer.drawableSize = size
            redraw()
        }
        updateCursorLayer()
    }

    /// The topmost remoted game layer (DXMT): it would cover the guest's cursor.
    var activeGameLayer: CAMetalLayer? {
        promotedGameLayer ?? allGameLayers.last { !$0.isHidden }
    }

    /// Attach a remoted DXMT game layer (called on main thread by `wmtr_present_create_view`).
    @objc func attachGameLayer(_ layer: CAMetalLayer) {
        if !attachedGameLayers.contains(where: { $0 === layer }) {
            attachedGameLayers.append(layer)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contentsGravity = .resizeAspect
        layer.isOpaque = true
        if (layer.backgroundColor?.alpha ?? 0) < 1 { layer.backgroundColor = NSColor.black.cgColor }
        Self.alignGameLayer(layer, scale: metalLayer.contentsScale, bounds: metalLayer.bounds)
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer.isHidden = !(gameLayersVisible && !vrPreviewPaused)
        if layer.superlayer !== metalLayer && promotedGameLayer !== layer {
            metalLayer.addSublayer(layer)
        }
        CATransaction.commit()
        WmtrHostBridge.replayCached()
        syncTrackingAndPolicies()
    }

    /// Detach a single remoted DXMT game layer (called on main thread by `wmtr_present_release_view`).
    @objc func removeGameLayer(_ layer: CAMetalLayer) {
        attachedGameLayers.removeAll { $0 === layer }
        if let savedPolicy = streamLayerPolicies.removeValue(forKey: layer) {
            layer.framebufferOnly = savedPolicy
        }
        if promotedGameLayer === layer { demoteGameLayer() }
        if layer.superlayer != nil { layer.removeFromSuperlayer() }
        syncTrackingAndPolicies()
    }

    /// Detach all remoted DXMT game layers.
    @objc func removeGameLayers() {
        demoteGameLayer()
        let copy = attachedGameLayers
        attachedGameLayers.removeAll()
        for l in copy {
            if let saved = streamLayerPolicies.removeValue(forKey: l) { l.framebufferOnly = saved }
            if l.superlayer != nil { l.removeFromSuperlayer() }
        }
        syncTrackingAndPolicies()
    }

    private func syncTrackingAndPolicies() {
        updateStreamLayers()
        updateGameLayerPromotion()
        Self.applyHUD(metalHUD, gameVisible: gameLayersVisible && !vrPreviewPaused, main: metalLayer,
                      gameLayers: allGameLayers, mainAttached: hudAttached)
        let tracking = gameLayersVisible && !vrPreviewPaused && activeGameLayer != nil
        if cursorTracking != tracking {
            cursorTracking = tracking
            guestCursorVisible = false
            guestCursorPosition = nil
            guestCursorGlyph = nil
            onCursorTrackingChange?(tracking)
        }
        refreshSkipScanoutDraw()
        controller?.refreshHostCursor()
        updateCursorLayer()
        onStreamChange?()
    }

    /// Promote a single fullscreen game CAMetalLayer into a dedicated `GameLayerHostView` (layer-backed)
    /// and hide `ScanoutLayerView`, eliminating composited layers above/below it for WindowServer D2D.
    func updateGameLayerPromotion() {
        let games = allGameLayers
        let canPromote = gameLayersVisible
            && !vrPreviewPaused
            && games.count == 1
            && attachedGameLayers.count == 1
            && !streamCaptureActive
            && !inFullScreenTransition
            && (window?.styleMask.contains(.fullScreen) == true)
        if canPromote, let target = attachedGameLayers.first {
            if promotedGameLayer !== target {
                if promotedGameLayer != nil { demoteGameLayer() }
                promote(target)
            }
        } else if promotedGameLayer != nil {
            demoteGameLayer()
        }
        updateFrameGeneration()
        refreshSkipScanoutDraw()
    }

    private func promote(_ layer: CAMetalLayer) {
        let scale = window?.backingScaleFactor ?? metalLayer.contentsScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeFromSuperlayer()
        layer.isHidden = false
        layer.isOpaque = true
        if scale > 0 && layer.contentsScale != scale { layer.contentsScale = scale }
        layer.backgroundColor = NSColor.black.cgColor
        let host = GameLayerHostView(frame: bounds, layer: layer)
        addSubview(host, positioned: .above, relativeTo: scanoutView)
        scanoutView.isHidden = true
        if WmtrHostBridge.hasCursorBridge { cursorLayer.isHidden = true }
        promotedGameLayer = layer
        gameHostView = host
        CATransaction.commit()
        syncBackingMetricsToHost()
        updateCursorLayer()
    }

    private func demoteGameLayer() {
        guard let layer = promotedGameLayer, let host = gameHostView else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if cursorLayer.superlayer === layer {
            cursorLayer.isHidden = true
            cursorLayer.contents = nil
            cursorLayer.removeFromSuperlayer()
            metalLayer.addSublayer(cursorLayer)
        }
        host.removeFromSuperview()
        host.layer = nil
        host.wantsLayer = false
        layer.delegate = nil
        layer.removeFromSuperlayer()
        gameHostView = nil
        promotedGameLayer = nil
        scanoutView.isHidden = false
        if attachedGameLayers.contains(where: { $0 === layer }) {
            layer.frame = metalLayer.bounds
            layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            layer.isHidden = !(gameLayersVisible && !vrPreviewPaused)
            metalLayer.addSublayer(layer)
        }
        CATransaction.commit()
        updateCursorLayer()
    }

    /// Gamescope's GetDesiredSize scales by the output height and clamps to 36...256. getTexture
    /// first shrinks oversized images to that square (integer hotspots); paint then enlarges
    /// smaller images by desired/contentHeight. Apply that rule in game pixels before view mapping.
    /// The native-size presets instead use the X cursor bitmap and hotspot as reported.
    static func cursorFrame(position: CGPoint, window: CGSize, image: CGSize, hotspot: CGPoint,
                            shown: CGRect, parent: CGRect, flipped: Bool, cursorSize: LauncherSettings.CursorSize) -> CGRect {
        var size = image
        var hot = hotspot
        let scaleHeight = CGFloat(cursorSize.scaleHeight)
        if scaleHeight > 0 {
            let desired = min(256, max(36, 36 * floor(window.height / scaleHeight)))
            let shrink = image.width > desired || image.height > desired
            size = shrink ? CGSize(width: desired, height: desired)
                          : CGSize(width: image.width * desired / image.height, height: desired)
            hot = shrink
                ? CGPoint(x: floor(hotspot.x * desired / image.width), y: floor(hotspot.y * desired / image.height))
                : CGPoint(x: hotspot.x * desired / image.height, y: hotspot.y * desired / image.height)
        }
        let sx = shown.width / window.width, sy = shown.height / window.height
        let w = size.width * sx, h = size.height * sy
        let left = shown.minX + (position.x - hot.x) * sx
        let top = shown.minY + (position.y - hot.y) * sy
        let y = flipped ? top : parent.minY + parent.maxY - top - h
        return CGRect(x: left.rounded(), y: y.rounded(), width: w.rounded(), height: h.rounded())
    }

    private func updateCursorLayer() {
        let bridgeLive = WmtrHostBridge.hasCursorBridge
        var metalCursorMode = (promotedGameLayer != nil) && bridgeLive
        guard cursorTracking, guestCursorVisible, !cursorSuppressed,
              let position = guestCursorPosition,
              let window = guestCursorWindow, window.width > 0, window.height > 0,
              let glyph = guestCursorGlyph,
              let game = activeGameLayer,
              game.drawableSize.width > 0, game.drawableSize.height > 0 else {
            lastCursorFrame = .zero
            let hadMetalCursor = lastMetalCursorVisible
            lastMetalCursorVisible = false
            _ = WmtrHostBridge.setCursorState(visible: false, suppressed: cursorSuppressed,
                                              normX: 0, normY: 0, normW: 0, normH: 0)
            let onPromoted = promotedGameLayer != nil && cursorLayer.superlayer === promotedGameLayer
            let wasShownOrFilled = !cursorLayer.isHidden || cursorLayer.contents != nil
            if wasShownOrFilled || onPromoted {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                cursorLayer.isHidden = true
                cursorLayer.contents = nil
                if onPromoted {
                    cursorLayer.removeFromSuperlayer()
                    metalLayer.addSublayer(cursorLayer)
                }
                CATransaction.commit()
            }
            if wasShownOrFilled {
                controller?.refreshHostCursor()
                onStreamChange?()
            } else if hadMetalCursor {
                controller?.refreshHostCursor()
            }
            return
        }

        let targetParent: CALayer = promotedGameLayer ?? metalLayer
        let contentSize = CGSize(width: window.width, height: window.height)
        func softwareCursorGeometry() -> (parentBounds: CGRect, shown: CGRect, flipped: Bool) {
            let parentBounds = targetParent.bounds
            let shown = promotedGameLayer.map { Renderer.fit(content: contentSize, in: $0.bounds) }
                ?? game.convert(Renderer.fit(content: contentSize, in: game.bounds), to: metalLayer)
            return (parentBounds, shown, targetParent.isGeometryFlipped)
        }
        let initialGeometry: (parentBounds: CGRect, shown: CGRect, flipped: Bool) = metalCursorMode
            ? (bounds, Renderer.fit(content: contentSize, in: bounds), false)
            : softwareCursorGeometry()
        var frame = Self.cursorFrame(position: CGPoint(x: position.x, y: position.y),
                                     window: contentSize,
                                     image: CGSize(width: glyph.image.width, height: glyph.image.height),
                                     hotspot: CGPoint(x: glyph.xhot, y: glyph.yhot), shown: initialGeometry.shown,
                                     parent: initialGeometry.parentBounds, flipped: initialGeometry.flipped, cursorSize: cursorSize)
        lastCursorFrame = frame

        if initialGeometry.parentBounds.width > 0, initialGeometry.parentBounds.height > 0 {
            let nx = Float(frame.minX / initialGeometry.parentBounds.width)
            let ny = initialGeometry.flipped
                ? Float(frame.minY / initialGeometry.parentBounds.height)
                : Float((initialGeometry.parentBounds.height - frame.maxY) / initialGeometry.parentBounds.height)
            let nw = Float(frame.width / initialGeometry.parentBounds.width)
            let nh = Float(frame.height / initialGeometry.parentBounds.height)
            let sent = WmtrHostBridge.setCursorState(visible: metalCursorMode, suppressed: cursorSuppressed,
                                                     normX: nx, normY: ny, normW: nw, normH: nh)
            if metalCursorMode && !sent {
                metalCursorMode = false
                let fallback = softwareCursorGeometry()
                frame = Self.cursorFrame(position: CGPoint(x: position.x, y: position.y),
                                         window: contentSize,
                                         image: CGSize(width: glyph.image.width, height: glyph.image.height),
                                         hotspot: CGPoint(x: glyph.xhot, y: glyph.yhot), shown: fallback.shown,
                                         parent: fallback.parentBounds, flipped: fallback.flipped,
                                         cursorSize: cursorSize)
                lastCursorFrame = frame
            }
        }

        if metalCursorMode {
            let wasCursorVisible = !cursorLayer.isHidden
            let transition = !lastMetalCursorVisible || wasCursorVisible
            let onPromoted = promotedGameLayer != nil && cursorLayer.superlayer === promotedGameLayer
            if !cursorLayer.isHidden || onPromoted {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                cursorLayer.isHidden = true
                cursorLayer.contents = nil
                if onPromoted {
                    cursorLayer.removeFromSuperlayer()
                    metalLayer.addSublayer(cursorLayer)
                }
                CATransaction.commit()
            }
            lastMetalCursorVisible = true
            if transition { controller?.refreshHostCursor() }
            if streamCaptureActive { onStreamChange?() }
            return
        }
        lastMetalCursorVisible = false

        guard cursorLayer.isHidden || cursorLayer.superlayer !== targetParent
                || cursorLayer.frame != frame || (cursorLayer.contents as AnyObject?) !== glyph.image else { return }
        let wasHidden = cursorLayer.isHidden
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if cursorLayer.superlayer !== targetParent {
            cursorLayer.removeFromSuperlayer()
            targetParent.addSublayer(cursorLayer)
        }
        cursorLayer.frame = frame
        cursorLayer.contents = glyph.image
        cursorLayer.isHidden = false
        CATransaction.commit()
        if wasHidden { controller?.refreshHostCursor() }
        onStreamChange?()
    }

    /// `stamp`: the guest flush of a new frame (perf stats), nil for a plain redraw.
    func redraw(stamp: PerfStats.FrameStamp? = nil) {
        if !shouldSkipScanoutDraw {
            renderer.enqueueDraw(to: metalLayer, stamp: stamp)
        }
        if Thread.isMainThread { updateCursorLayer() }
    }

    @objc dynamic var gameLayersVisible = false {
        didSet {
            Self.applyGameLayers(visible: gameLayersVisible && !vrPreviewPaused, layers: allGameLayers, parent: metalLayer)
            updateGameLayerPromotion()
            updateStreamLayers()
            Self.applyHUD(metalHUD, gameVisible: gameLayersVisible && !vrPreviewPaused, main: metalLayer,
                          gameLayers: allGameLayers, mainAttached: hudAttached)
            let tracking = gameLayersVisible && !vrPreviewPaused && activeGameLayer != nil
            if cursorTracking != tracking {
                cursorTracking = tracking
                guestCursorVisible = false
                guestCursorPosition = nil
                guestCursorGlyph = nil
                onCursorTrackingChange?(tracking)
            }
            refreshSkipScanoutDraw()
            controller?.refreshHostCursor()
            updateCursorLayer()
            if oldValue != gameLayersVisible { onStreamChange?() }
        }
    }

    private static func alignGameLayer(_ layer: CAMetalLayer, scale: CGFloat, bounds: CGRect) {
        if scale > 0 && layer.contentsScale != scale { layer.contentsScale = scale }
        if !bounds.isEmpty && layer.frame != bounds { layer.frame = bounds }
    }

    static func applyGameLayers(visible: Bool, in parent: CALayer) {
        let layers = (parent.sublayers ?? []).compactMap { $0 as? CAMetalLayer }
        applyGameLayers(visible: visible, layers: layers, parent: parent)
    }

    private static func applyGameLayers(visible: Bool, layers: [CAMetalLayer], parent: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in layers {
            layer.isHidden = !visible
            if visible {
                if layer.isOpaque && layer.opacity == 1 && (layer.backgroundColor?.alpha ?? 0) < 1 {
                    layer.backgroundColor = NSColor.black.cgColor
                }
                alignGameLayer(layer, scale: parent.contentsScale, bounds: parent.bounds)
            }
        }
        CATransaction.commit()
    }

    @objc dynamic var metalHUD = false {
        didSet {
            Self.applyHUD(metalHUD, gameVisible: gameLayersVisible && !vrPreviewPaused, main: metalLayer,
                          gameLayers: allGameLayers, mainAttached: hudAttached)
        }
    }
    private var hudAttached = false

    static func applyHUD(_ on: Bool, gameVisible: Bool, main: CAMetalLayer, mainAttached: Bool,
                         injected: Bool = MetalHUD.loaded) {
        let game = (main.sublayers ?? []).compactMap { $0 as? CAMetalLayer }
        applyHUD(on, gameVisible: gameVisible, main: main, gameLayers: game,
                 mainAttached: mainAttached, injected: injected)
    }

    static func applyHUD(_ on: Bool, gameVisible: Bool, main: CAMetalLayer,
                         gameLayers: [CAMetalLayer], mainAttached: Bool,
                         injected: Bool = MetalHUD.loaded) {
        guard injected else { return }
        let onGame = on && gameVisible && !gameLayers.isEmpty
        if mainAttached { main.developerHUDProperties = ["mode": on && !onGame ? "default" : "off"] }
        for layer in gameLayers {
            layer.developerHUDProperties = ["mode": "default"]
            if !onGame { layer.developerHUDProperties = ["mode": "off"] }
        }
    }

    /// The guest picture's rect in view points (same fit as the renderer).
    var fitRect: CGRect {
        let content = renderer.texture.map { CGSize(width: $0.width, height: $0.height) } ?? contentPixelSize
        return Renderer.fit(content: content, in: bounds)
    }

    /// Event location -> unit coordinates (top-left origin), clamped to the picture.
    func unitPoint(for event: NSEvent) -> (Double, Double) {
        let p = convert(event.locationInWindow, from: nil)
        let f = fitRect
        guard f.width > 0, f.height > 0 else { return (0, 0) }
        let ux = Double((p.x - f.minX) / f.width)
        let uy = 1 - Double((p.y - f.minY) / f.height)   // AppKit views are bottom-left origin
        return (min(1, max(0, ux)), min(1, max(0, uy)))
    }
}

/// Host-side pointer input setup for the VM process.
enum PointerInput {
    static func configure() { NSEvent.isMouseCoalescingEnabled = false }
}
