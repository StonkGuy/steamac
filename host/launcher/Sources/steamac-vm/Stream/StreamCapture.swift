import AppKit
import CKrun
import CoreMedia
import CoreVideo
import Darwin
import MachO
import Metal
import MetalKit
import QuartzCore

private typealias StreamPresentCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
private typealias StreamPresentSetter = @convention(c) (StreamPresentCallback?, UnsafeMutableRawPointer?) -> Void

/// Main-thread compositor; only the pre-present copy runs on wmtr's executor thread.
final class StreamCapture {
    private let presenter: Presenter
    private let renderer: Renderer
    private let view: VMView
    private let deliveryQueue = DispatchQueue(label: "steamac.stream.capture")
    private let hookLock = NSLock()
    private var hookLayer: CAMetalLayer?
    private var hookInterval = 1.0 / 60
    private var hookNextTime = 0.0
    private var hookLinear = false
    private var hookGeneration: UInt64 = 0
    private var gamePool: CVPixelBufferPool?
    private var gameSize = CGSize.zero
    private var setter: StreamPresentSetter?
    private var hookContext: UnsafeMutableRawPointer?
    private var hookLibrary: UnsafeMutableRawPointer?
    private var lookupImageCount: UInt32?
    private var cache: CVMetalTextureCache?
    private var gameCache: CVMetalTextureCache?
    private let gameCacheLock = NSLock()
    private let textureLoader: MTKTextureLoader
    private var pipeline: MTLRenderPipelineState?
    private var srgbPipeline: MTLRenderPipelineState?
    private var cursorPipeline: MTLRenderPipelineState?
    private var nv12Pipeline: MTLComputePipelineState?
    private var sampler: MTLSamplerState?
    private var nearest: MTLSamplerState?
    private var pool: CVPixelBufferPool?
    private var nv12Config: (fullRange: Bool, colorspace: Int)?
    private var nv12StagingTexture: MTLTexture?
    private var captureFrameCount: UInt64 = 0
    private var gameFrameCount: UInt64 = 0
    private static let cacheFlushInterval: UInt64 = 60
    private var timer: DispatchSourceTimer?
    private var deliver: ((CVPixelBuffer, CMTime) -> Void)?
    private var generation: UInt64 = 0
    private var width = 0, height = 0
    private var interval = 1.0 / 60
    private var lastTime = -Double.infinity
    private var nextTime = 0.0
    private var retryAfter = 0.0
    private var waitingForGameSince: Double?
    private var dirty = false
    private var gameFrame: (CVPixelBuffer, CVMetalTexture, MTLTexture, CAMetalLayer)?
    private var cursorImage: CGImage?
    private var cursorTexture: MTLTexture?

    private struct NV12Params {
        var luma: SIMD4<Float>
        var scaleBias: SIMD4<Float>
        var uvScaleBias: SIMD4<Float>
    }

    init(presenter: Presenter, renderer: Renderer, view: VMView) {
        self.presenter = presenter
        self.renderer = renderer
        self.view = view
        self.textureLoader = MTKTextureLoader(device: renderer.device)
        CVMetalTextureCacheCreate(nil, nil, renderer.device, nil, &cache)
        CVMetalTextureCacheCreate(nil, nil, renderer.device, nil, &gameCache)
        do {
            let library = try renderer.device.makeLibrary(source: Self.shader, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "captureVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "captureFragment")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try renderer.device.makeRenderPipelineState(descriptor: descriptor)
            descriptor.fragmentFunction = library.makeFunction(name: "captureSRGBFragment")
            srgbPipeline = try renderer.device.makeRenderPipelineState(descriptor: descriptor)
            descriptor.fragmentFunction = library.makeFunction(name: "cursorFragment")
            let color = descriptor.colorAttachments[0]!
            color.isBlendingEnabled = true
            color.sourceRGBBlendFactor = .one
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.sourceAlphaBlendFactor = .one
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            cursorPipeline = try renderer.device.makeRenderPipelineState(descriptor: descriptor)
            if let nv12Function = library.makeFunction(name: "bgraToNV12") {
                nv12Pipeline = try renderer.device.makeComputePipelineState(function: nv12Function)
            }
            let sd = MTLSamplerDescriptor()
            sd.minFilter = .linear; sd.magFilter = .linear
            sd.sAddressMode = .clampToEdge; sd.tAddressMode = .clampToEdge
            sampler = renderer.device.makeSamplerState(descriptor: sd)
            sd.minFilter = .nearest; sd.magFilter = .nearest
            nearest = renderer.device.makeSamplerState(descriptor: sd)
        } catch { log("stream: capture Metal pipeline: \(error)") }
    }

    /// Aspect-fit BGRA or NV12 IOSurfaces; changed frames are rate-limited, idle pictures repeat each second.
    /// Delivery runs off main and the consumer may retain the buffer through encoding.
    func start(width: Int, height: Int, fps: Int, nv12: (fullRange: Bool, colorspace: Int)? = nil,
               deliver: @escaping (CVPixelBuffer, CMTime) -> Void) {
        stop()
        guard width > 0, height > 0, fps > 0, cache != nil, pipeline != nil else {
            log("stream: cannot allocate capture pool \(width)x\(height)")
            return
        }
        var activeNV12: (fullRange: Bool, colorspace: Int)?
        var selectedPool: CVPixelBufferPool?
        var staging: MTLTexture?
        if let nv12, nv12Pipeline != nil {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            td.usage = [.renderTarget, .shaderRead]
            td.storageMode = .private
            let nv12Format = nv12.fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            if let tex = renderer.device.makeTexture(descriptor: td),
               let nv12Pool = Self.makePool(width: width, height: height, pixelFormat: nv12Format) {
                activeNV12 = nv12
                selectedPool = nv12Pool
                staging = tex
            }
        }
        if selectedPool == nil {
            selectedPool = Self.makePool(width: width, height: height)
        }
        guard let pool = selectedPool else {
            log("stream: cannot allocate capture pool \(width)x\(height)")
            return
        }
        self.width = width; self.height = height
        interval = 1 / Double(fps)
        self.pool = pool
        self.nv12Config = activeNV12
        self.nv12StagingTexture = staging
        self.captureFrameCount = 0
        self.deliver = deliver
        lastTime = -.infinity
        nextTime = CACurrentMediaTime()
        retryAfter = 0
        waitingForGameSince = nil
        dirty = true
        view.streamCaptureActive = true
        presenter.onStreamFrame = { [weak self] in self?.changed() }
        view.onStreamChange = { [weak self] in self?.changed() }
        hookLock.lock()
        hookGeneration = generation
        hookInterval = interval
        hookNextTime = nextTime
        hookLock.unlock()
        installHook()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
        tick()
    }

    func refresh() { changed() }

    func stop() {
        timer?.cancel(); timer = nil
        setter?(nil, nil)
        setter = nil
        if let context = hookContext {
            Unmanaged<StreamCapture>.fromOpaque(context).release()
            hookContext = nil
        }
        if let library = hookLibrary { dlclose(library); hookLibrary = nil }
        lookupImageCount = nil
        hookLock.lock()
        generation &+= 1
        hookGeneration = generation
        hookLayer = nil
        gamePool = nil
        gameSize = .zero
        waitingForGameSince = nil
        hookLock.unlock()
        presenter.onStreamFrame = nil
        view.onStreamChange = nil
        view.streamCaptureActive = false
        pool = nil
        nv12Config = nil
        nv12StagingTexture = nil
        captureFrameCount = 0
        deliver = nil
        gameFrame = nil
        cursorImage = nil
        cursorTexture = nil
        if let cache { CVMetalTextureCacheFlush(cache, 0) }
        gameCacheLock.lock()
        gameFrameCount = 0
        if let gameCache { CVMetalTextureCacheFlush(gameCache, 0) }
        gameCacheLock.unlock()
    }

    private func changed() {
        guard deliver != nil else { return }
        dirty = true
        tick()
    }

    private func installHook() {
        guard setter == nil else { return }
        let count = _dyld_image_count()
        guard lookupImageCount != count else { return }
        lookupImageCount = count
        var symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "wmtr_stream_capture_set")
        // libkrun uses RTLD_LOCAL. NOLOAD obtains its existing image without enabling DXMT.
        func loadedSymbol(_ path: String) -> UnsafeMutableRawPointer? {
            guard let library = dlopen(path, RTLD_NOW | RTLD_NOLOAD) else { return nil }
            guard let symbol = dlsym(library, "wmtr_stream_capture_set") else {
                dlclose(library)
                return nil
            }
            hookLibrary = library
            return symbol
        }
        if symbol == nil, let path = getenv("STEAMAC_WMTR_LIB") {
            symbol = loadedSymbol(String(cString: path))
        }
        if symbol == nil {
            for i in 0..<count {
                guard let name = _dyld_get_image_name(i) else { continue }
                let path = String(cString: name)
                if path.hasSuffix("/libwmtr_host.dylib") || path == "libwmtr_host.dylib" {
                    symbol = loadedSymbol(path)
                    if symbol != nil { break }
                }
            }
        }
        guard let symbol else { return }
        setter = unsafeBitCast(symbol, to: StreamPresentSetter.self)
        let context = Unmanaged.passRetained(self).toOpaque()
        hookContext = context
        setter?({ context, buffer, drawable in
            guard let context, let buffer, let drawable else { return }
            let capture = Unmanaged<StreamCapture>.fromOpaque(context).takeUnretainedValue()
            let cb = Unmanaged<AnyObject>.fromOpaque(buffer).takeUnretainedValue()
            let dr = Unmanaged<AnyObject>.fromOpaque(drawable).takeUnretainedValue()
            if let cb = cb as? MTLCommandBuffer, let dr = dr as? CAMetalDrawable {
                capture.copyGame(commandBuffer: cb, drawable: dr)
            }
        }, context)
    }

    private static func makePool(width: Int, height: Int, pixelFormat: OSType = kCVPixelFormatType_32BGRA) -> CVPixelBufferPool? {
        let attributes: [String: Any] = [
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 3] as CFDictionary,
                                attributes as CFDictionary, &pool)
        return pool
    }

    private func allocateMain(_ pool: CVPixelBufferPool) -> (CVPixelBuffer, CVMetalTexture, MTLTexture)? {
        var buffer: CVPixelBuffer?
        let limit = [kCVPixelBufferPoolAllocationThresholdKey as String: 6] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &buffer) == kCVReturnSuccess,
              let buffer, let cache else { return nil }
        captureFrameCount &+= 1
        if captureFrameCount % Self.cacheFlushInterval == 0 {
            CVMetalTextureCacheFlush(cache, 0)
        }
        var image: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .bgra8Unorm,
                                                       CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0,
                                                       &image) == kCVReturnSuccess,
              let image, let texture = CVMetalTextureGetTexture(image) else { return nil }
        return (buffer, image, texture)
    }

    private func allocateMainNV12(_ pool: CVPixelBufferPool) -> (CVPixelBuffer, CVMetalTexture, MTLTexture, CVMetalTexture, MTLTexture)? {
        var buffer: CVPixelBuffer?
        let limit = [kCVPixelBufferPoolAllocationThresholdKey as String: 6] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &buffer) == kCVReturnSuccess,
              let buffer, let cache else { return nil }
        captureFrameCount &+= 1
        if captureFrameCount % Self.cacheFlushInterval == 0 {
            CVMetalTextureCacheFlush(cache, 0)
        }
        var imageY: CVMetalTexture?
        var imageUV: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .r8Unorm,
                                                       CVPixelBufferGetWidthOfPlane(buffer, 0),
                                                       CVPixelBufferGetHeightOfPlane(buffer, 0), 0,
                                                       &imageY) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .rg8Unorm,
                                                       CVPixelBufferGetWidthOfPlane(buffer, 1),
                                                       CVPixelBufferGetHeightOfPlane(buffer, 1), 1,
                                                       &imageUV) == kCVReturnSuccess,
              let imageY, let yTex = CVMetalTextureGetTexture(imageY),
              let imageUV, let uvTex = CVMetalTextureGetTexture(imageUV) else { return nil }
        return (buffer, imageY, yTex, imageUV, uvTex)
    }

    private func allocateGame(_ pool: CVPixelBufferPool) -> (CVPixelBuffer, CVMetalTexture, MTLTexture)? {
        var buffer: CVPixelBuffer?
        let limit = [kCVPixelBufferPoolAllocationThresholdKey as String: 6] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &buffer) == kCVReturnSuccess,
              let buffer, let gameCache else { return nil }
        gameCacheLock.lock()
        gameFrameCount &+= 1
        if gameFrameCount % Self.cacheFlushInterval == 0 {
            CVMetalTextureCacheFlush(gameCache, 0)
        }
        var image: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(nil, gameCache, buffer, nil, .bgra8Unorm,
                                                               CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0,
                                                               &image)
        gameCacheLock.unlock()
        guard status == kCVReturnSuccess, let image, let texture = CVMetalTextureGetTexture(image) else { return nil }
        return (buffer, image, texture)
    }

    /// The drawable must be sampled before present, on the game's command buffer, not from main.
    private func copyGame(commandBuffer cb: MTLCommandBuffer, drawable: CAMetalDrawable) {
        let tex = drawable.texture
        guard !tex.isFramebufferOnly, tex.device.registryID == renderer.device.registryID else { return }
        let now = CACurrentMediaTime()
        let size = CGSize(width: tex.width, height: tex.height)

        hookLock.lock()
        guard let layer = hookLayer, drawable.layer === layer,
              now >= hookNextTime - hookInterval / 4 else {
            hookLock.unlock()
            return
        }
        let linear = hookLinear
        let interval = hookInterval
        let session = hookGeneration
        var pool = gameSize == size ? gamePool : nil
        hookLock.unlock()

        if pool == nil {
            guard let created = Self.makePool(width: tex.width, height: tex.height) else { return }
            hookLock.lock()
            if hookGeneration == session {
                if gameSize != size || gamePool == nil {
                    gamePool = created
                    gameSize = size
                }
                pool = gamePool
            }
            hookLock.unlock()
        }
        guard let pool,
              let (buffer, image, target) = allocateGame(pool),
              encode(target: target, cb: cb, pictures: [(tex, CGRect(origin: .zero, size: size), false)],
                     linear: linear) else { return }
        hookLock.lock()
        if hookGeneration == session {
            hookNextTime = max(hookNextTime + interval, now)
        }
        hookLock.unlock()
        cb.addCompletedHandler { [weak self] command in
            guard command.status == .completed else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == session, self.deliver != nil,
                      self.view.activeGameLayer === layer else { return }
                self.gameFrame = (buffer, image, target, layer)
                self.waitingForGameSince = nil
                self.changed()
            }
        }
    }

    private func scheduleTick() {
        var due = dirty ? nextTime : lastTime + max(1, interval)
        if let waitingForGameSince { due = max(due, max(lastTime, waitingForGameSince) + 1) }
        due = max(due, retryAfter)
        timer?.schedule(deadline: .now() + max(0.001, min(0.1, due - CACurrentMediaTime())),
                        leeway: .milliseconds(1))
    }

    private func tick() {
        guard let deliver, let pool else { return }
        defer { scheduleTick() }
        let layer = view.activeGameLayer
        let now = CACurrentMediaTime()
        if layer != nil { installHook() } // wmtr is loaded lazily, before its first layer.
        hookLock.lock()
        if hookLayer !== layer {
            hookLayer = layer
            hookNextTime = now
            waitingForGameSince = layer == nil ? nil : now
            gameFrame = nil
            dirty = true
        }
        let colorSpace = layer?.colorspace?.name
        hookLinear = colorSpace == CGColorSpace.linearSRGB || colorSpace == CGColorSpace.extendedLinearSRGB
            || colorSpace == CGColorSpace.genericRGBLinear
        hookLock.unlock()
        guard now >= retryAfter, now >= nextTime - interval / 4, dirty || now - lastTime >= 1 else { return }
        if let waitingForGameSince, now - max(lastTime, waitingForGameSince) < 1 { return }

        enum AllocatedFrame {
            case bgra(CVPixelBuffer, CVMetalTexture, MTLTexture)
            case nv12(CVPixelBuffer, CVMetalTexture, MTLTexture, CVMetalTexture, MTLTexture, MTLTexture, (fullRange: Bool, colorspace: Int))
            var buffer: CVPixelBuffer {
                switch self {
                case .bgra(let b, _, _): return b
                case .nv12(let b, _, _, _, _, _, _): return b
                }
            }
        }
        let allocated: AllocatedFrame
        if let nv12Config, let staging = nv12StagingTexture, nv12Pipeline != nil {
            guard let (buffer, imageY, yTex, imageUV, uvTex) = allocateMainNV12(pool) else {
                retryAfter = now + interval
                return
            }
            let primaries = nv12Config.colorspace == 2 ? kCVImageBufferColorPrimaries_ITU_R_2020 :
                (nv12Config.colorspace == 0 ? kCVImageBufferColorPrimaries_SMPTE_C : kCVImageBufferColorPrimaries_ITU_R_709_2)
            let matrix = nv12Config.colorspace == 2 ? kCVImageBufferYCbCrMatrix_ITU_R_2020 :
                (nv12Config.colorspace == 0 ? kCVImageBufferYCbCrMatrix_ITU_R_601_4 : kCVImageBufferYCbCrMatrix_ITU_R_709_2)
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, primaries, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
            allocated = .nv12(buffer, imageY, yTex, imageUV, uvTex, staging, nv12Config)
        } else {
            guard let (buffer, image, target) = allocateMain(pool) else {
                retryAfter = now + interval
                return
            }
            allocated = .bgra(buffer, image, target)
        }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let parent = view.metalLayer.bounds
        let canvas = bounds
        var pictures: [(MTLTexture, CGRect, Bool)] = []
        func mapped(_ rect: CGRect) -> CGRect {
            guard parent.width > 0, parent.height > 0 else { return canvas }
            let y = view.metalLayer.isGeometryFlipped ? rect.minY - parent.minY : parent.maxY - rect.maxY
            return CGRect(x: canvas.minX + (rect.minX - parent.minX) * canvas.width / parent.width,
                          y: canvas.minY + y * canvas.height / parent.height,
                          width: rect.width * canvas.width / parent.width, height: rect.height * canvas.height / parent.height)
        }
        var retainedGame: CVPixelBuffer?
        var retainedGameImage: CVMetalTexture?
        if let layer, let gameFrame, gameFrame.3 === layer {
            let size = CGSize(width: gameFrame.2.width, height: gameFrame.2.height)
            let shown = mapped(layer.convert(Renderer.fit(content: size, in: layer.bounds), to: view.metalLayer))
            let gameBounds = mapped(layer.convert(layer.bounds, to: view.metalLayer))
            let streamShown = Renderer.fit(content: size, in: gameBounds)
            pictures.append((gameFrame.2, streamShown, false))
            retainedGame = gameFrame.0
            retainedGameImage = gameFrame.1
            if let (glyph, frame) = view.streamCursor {
                if cursorImage !== glyph {
                    cursorImage = glyph
                    cursorTexture = try? textureLoader.newTexture(cgImage: glyph, options: [.SRGB: false])
                }
                if let cursorTexture, shown.width > 0, shown.height > 0 {
                    let old = mapped(frame)
                    let rect = CGRect(x: streamShown.minX + (old.minX - shown.minX) * streamShown.width / shown.width,
                                      y: streamShown.minY + (old.minY - shown.minY) * streamShown.height / shown.height,
                                      width: old.width * streamShown.width / shown.width,
                                      height: old.height * streamShown.height / shown.height)
                    pictures.append((cursorTexture, rect, true))
                }
            }
        }
        let session = generation
        let pts = CMTime(seconds: now, preferredTimescale: 1_000_000)
        dirty = false
        lastTime = now
        nextTime = max(nextTime + interval, now)
        renderer.submitCapture { cb, texture in
            var framePictures = pictures
            if let texture {
                framePictures.insert((texture, Renderer.fit(content: CGSize(width: texture.width, height: texture.height), in: canvas), false), at: 0)
            }
            let buffer = allocated.buffer
            switch allocated {
            case .bgra(_, let image, let target):
                guard encode(target: target, cb: cb, pictures: framePictures) else { dirty = true; return false }
                cb.addCompletedHandler { [weak self, image, retainedGame, retainedGameImage] command in
                    _ = image; _ = retainedGame; _ = retainedGameImage
                    guard command.status == .completed else { return }
                    self?.deliveryQueue.async { [weak self] in
                        guard let self else { return }
                        self.hookLock.lock()
                        let current = self.hookGeneration == session
                        self.hookLock.unlock()
                        if current { deliver(buffer, pts) }
                    }
                }
                return true
            case .nv12(_, let imageY, let yTex, let imageUV, let uvTex, let staging, let cfg):
                guard encode(target: staging, cb: cb, pictures: framePictures),
                      encodeNV12(source: staging, yTarget: yTex, uvTarget: uvTex, cb: cb,
                                 fullRange: cfg.fullRange, colorspace: cfg.colorspace) else { dirty = true; return false }
                cb.addCompletedHandler { [weak self, imageY, imageUV, retainedGame, retainedGameImage] command in
                    _ = imageY; _ = imageUV; _ = retainedGame; _ = retainedGameImage
                    guard command.status == .completed else { return }
                    self?.deliveryQueue.async { [weak self] in
                        guard let self else { return }
                        self.hookLock.lock()
                        let current = self.hookGeneration == session
                        self.hookLock.unlock()
                        if current { deliver(buffer, pts) }
                    }
                }
                return true
            }
        }
    }

    @discardableResult
    private func encodeNV12(source: MTLTexture, yTarget: MTLTexture, uvTarget: MTLTexture,
                            cb: MTLCommandBuffer, fullRange: Bool, colorspace: Int) -> Bool {
        guard let nv12Pipeline, let encoder = cb.makeComputeCommandEncoder() else { return false }
        let (kr, kg, kb): (Float, Float, Float)
        switch colorspace {
        case 0: (kr, kg, kb) = (0.299, 0.587, 0.114)
        case 2: (kr, kg, kb) = (0.2627, 0.6780, 0.0593)
        default: (kr, kg, kb) = (0.2126, 0.7152, 0.0722)
        }
        let invCb = 0.5 / (1.0 - kb)
        let invCr = 0.5 / (1.0 - kr)
        let yScale: Float = fullRange ? 1.0 : (219.0 / 255.0)
        let yBias: Float = fullRange ? 0.0 : (16.0 / 255.0)
        let uvScale: Float = fullRange ? 1.0 : (224.0 / 255.0)
        let uvBias: Float = 128.0 / 255.0
        var params = NV12Params(luma: SIMD4<Float>(kr, kg, kb, 0),
                                scaleBias: SIMD4<Float>(invCb, invCr, yScale, yBias),
                                uvScaleBias: SIMD4<Float>(uvScale, uvBias, 0, 0))
        encoder.setComputePipelineState(nv12Pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(yTarget, index: 1)
        encoder.setTexture(uvTarget, index: 2)
        encoder.setBytes(&params, length: MemoryLayout<NV12Params>.size, index: 0)
        let gridW = (yTarget.width + 1) / 2
        let gridH = (yTarget.height + 1) / 2
        let tgW = max(1, min(16, nv12Pipeline.threadExecutionWidth))
        let tgH = max(1, min(16, nv12Pipeline.maxTotalThreadsPerThreadgroup / tgW))
        encoder.dispatchThreadgroups(MTLSize(width: (gridW + tgW - 1) / tgW, height: (gridH + tgH - 1) / tgH, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1))
        encoder.endEncoding()
        return true
    }

    @discardableResult
    private func encode(target: MTLTexture, cb: MTLCommandBuffer, pictures: [(MTLTexture, CGRect, Bool)],
                        linear: Bool = false) -> Bool {
        guard let pipeline, let srgbPipeline, let cursorPipeline, let sampler, let nearest else { return false }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        guard let encoder = cb.makeRenderCommandEncoder(descriptor: pass) else { return false }
        for (texture, rect, cursor) in pictures where rect.width > 0 && rect.height > 0 {
            let srgb = linear || texture.pixelFormat == .bgra8Unorm_srgb || texture.pixelFormat == .rgba8Unorm_srgb
                || texture.pixelFormat == .rgba16Float || texture.pixelFormat == .rgba32Float
                || texture.pixelFormat == .rg11b10Float || texture.pixelFormat == .rgb9e5Float
            encoder.setRenderPipelineState(cursor ? cursorPipeline : srgb ? srgbPipeline : pipeline)
            // Vertex positions permit clipped cursors without a negative Metal viewport.
            var geometry = SIMD4<Float>(Float(rect.minX / Double(target.width) * 2 - 1),
                                        Float(1 - rect.maxY / Double(target.height) * 2),
                                        Float(rect.width / Double(target.width) * 2),
                                        Float(rect.height / Double(target.height) * 2))
            encoder.setVertexBytes(&geometry, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
            encoder.setFragmentTexture(texture, index: 0)
            let scale = rect.width / Double(texture.width)
            let integral = scale >= 1 && abs(scale - scale.rounded()) < 0.001
                && abs(rect.height / Double(texture.height) - scale) < 0.001
            encoder.setFragmentSamplerState(cursor || integral ? nearest : sampler, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()
        return true
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct CaptureVertex { float4 position [[position]]; float2 uv; };
    vertex CaptureVertex captureVertex(uint id [[vertex_id]], constant float4 &rect [[buffer(0)]]) {
        const float2 p[4] = {float2(0,0), float2(1,0), float2(0,1), float2(1,1)};
        CaptureVertex v;
        v.position = float4(rect.xy + p[id] * rect.zw, 0, 1);
        v.uv = float2(p[id].x, 1 - p[id].y);
        return v;
    }
    fragment float4 captureFragment(CaptureVertex v [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {
        return float4(t.sample(s, v.uv).rgb, 1.0);
    }
    // Float/linear drawables and sRGB texture samples need transfer encoding for the SDR BGRA buffer.
    fragment float4 captureSRGBFragment(CaptureVertex v [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {
        float3 c = t.sample(s, v.uv).rgb;
        return float4(select(12.92 * c, 1.055 * pow(c, float3(1.0 / 2.4)) - 0.055, c > 0.0031308), 1.0);
    }
    fragment float4 cursorFragment(CaptureVertex v [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {
        return t.sample(s, v.uv);
    }
    struct NV12Params {
        float4 luma;
        float4 scaleBias;
        float4 uvScaleBias;
    };
    kernel void bgraToNV12(texture2d<half, access::read> src [[texture(0)]],
                           texture2d<half, access::write> yDst [[texture(1)]],
                           texture2d<half, access::write> uvDst [[texture(2)]],
                           constant NV12Params &p [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
        uint w = yDst.get_width();
        uint h = yDst.get_height();
        uint2 p00 = gid * 2;
        if (p00.x >= w || p00.y >= h) return;
        uint2 p10 = uint2(min(p00.x + 1, w - 1), p00.y);
        uint2 p01 = uint2(p00.x, min(p00.y + 1, h - 1));
        uint2 p11 = uint2(p10.x, p01.y);
        half3 c00 = src.read(p00).rgb;
        half3 c10 = src.read(p10).rgb;
        half3 c01 = src.read(p01).rgb;
        half3 c11 = src.read(p11).rgb;
        half3 l = half3(p.luma.xyz);
        half ys = half(p.scaleBias.z);
        half yb = half(p.scaleBias.w);
        yDst.write(half4(clamp(dot(c00, l) * ys + yb, half(0), half(1)), 0, 0, 1), p00);
        if (p00.x + 1 < w) {
            yDst.write(half4(clamp(dot(c10, l) * ys + yb, half(0), half(1)), 0, 0, 1), p10);
        }
        if (p00.y + 1 < h) {
            yDst.write(half4(clamp(dot(c01, l) * ys + yb, half(0), half(1)), 0, 0, 1), p01);
            if (p00.x + 1 < w) {
                yDst.write(half4(clamp(dot(c11, l) * ys + yb, half(0), half(1)), 0, 0, 1), p11);
            }
        }
        if (gid.x < uvDst.get_width() && gid.y < uvDst.get_height()) {
            half3 avg = (c00 + c10 + c01 + c11) * half(0.25);
            half yAvg = dot(avg, l);
            half cb = (avg.b - yAvg) * half(p.scaleBias.x);
            half cr = (avg.r - yAvg) * half(p.scaleBias.y);
            half2 uv = clamp(half2(cb, cr) * half(p.uvScaleBias.x) + half(p.uvScaleBias.y), half(0), half(1));
            uvDst.write(half4(uv, 0, 1), gid);
        }
    }
    """

    static func selfCheck() -> [String] {
        guard Thread.isMainThread else { return ["capture self-check requires main thread"] }
        let renderer = Renderer()
        let display = DisplayBackend()
        let presenter = Presenter(display: display, renderer: renderer)
        let view = VMView(frame: CGRect(x: 0, y: 0, width: 8, height: 8), renderer: renderer,
                          contentPixelSize: CGSize(width: 4, height: 2))
        let capture = StreamCapture(presenter: presenter, renderer: renderer, view: view)
        let scanout = presenter.scanout
        _ = scanout.configure(width: 4, height: 2, format: UInt32(KRUN_DISPLAY_FORMAT_X8R8G8B8_UNORM))
        guard let (id, pointer, _) = scanout.alloc() else { return ["capture synthetic scanout allocation"] }
        let bytes = pointer.assumingMemoryBound(to: UInt8.self)
        for y in 0..<2 {
            for x in 0..<4 {
                let p = (y * 4 + x) * 4
                bytes[p] = 0
                bytes[p + 1] = (x < 2) == (y == 0) ? 255 : 0
                bytes[p + 2] = x < 2 ? 0 : 255
                bytes[p + 3] = y == 0 ? 0 : 255
            }
        }
        _ = scanout.present(frameId: id, rect: nil)
        presenter.consume()
        let lock = NSLock()
        var failures: [String] = []
        var timestamps: [Double] = []
        capture.start(width: 8, height: 8, fps: 10) { buffer, pts in
            lock.lock()
            defer { lock.unlock() }
            timestamps.append(CMTimeGetSeconds(pts))
            guard CVPixelBufferGetWidth(buffer) == 8, CVPixelBufferGetHeight(buffer) == 8,
                  CVPixelBufferGetIOSurface(buffer) != nil else { failures.append("capture size/IOSurface"); return }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let data = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for (x, y, expected) in [(1, 0, [0, 0, 0, 255]), (1, 3, [0, 0, 255, 255]),
                                      (6, 3, [0, 255, 0, 255]), (1, 5, [255, 0, 0, 255]),
                                      (6, 5, [255, 255, 255, 255]), (1, 7, [0, 0, 0, 255])] {
                let p = y * stride + x * 4
                let got = (0..<4).map { Int(data[p + $0]) }
                if got != expected { failures.append("capture (\(x),\(y)) BGRA \(got) != \(expected)") }
            }
        }
        let end = CACurrentMediaTime() + 0.45
        while CACurrentMediaTime() < end {
            capture.refresh()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005))
        }
        capture.stop()
        capture.deliveryQueue.sync {}
        lock.lock()
        if timestamps.count < 3 { failures.append("capture pacing delivered only \(timestamps.count) frames") }
        // Deadlines are phase-locked and accept a quarter frame early, and the first frame may land
        // anywhere in its period: over the run, at most half a frame more than fps × span.
        if let first = timestamps.first, let last = timestamps.last,
           Double(timestamps.count - 1) > (last - first) * 10 + 0.5 + 0.01 {
            failures.append("capture pacing exceeded 10 fps beyond the quarter-frame tolerance")
        }
        // 0.075 s is the earliest accepted gap; the frame time is stamped a moment after the
        // deadline check, so allow 1 ms of stamping jitter.
        for (a, b) in zip(timestamps, timestamps.dropFirst()) where b - a < 0.074 {
            failures.append("capture pacing interval \(b - a) < 0.074")
        }
        lock.unlock()

        // Verify optional Metal NV12 compute output across video and full range Rec.709.
        let nv12Checks: [(Bool, [(Int, Int, Int, Int, Int)])] = [
            (false, [(1, 0, 16, 128, 128), (1, 3, 63, 102, 240), (6, 3, 173, 42, 26),
                     (1, 5, 32, 240, 118), (6, 5, 235, 128, 128), (1, 7, 16, 128, 128)]),
            (true, [(1, 0, 0, 128, 128), (1, 3, 54, 99, 255), (6, 3, 182, 30, 12),
                    (1, 5, 18, 255, 116), (6, 5, 255, 128, 128), (1, 7, 0, 128, 128)])
        ]
        for (fullRange, points) in nv12Checks {
            var delivered: CVPixelBuffer?
            capture.start(width: 8, height: 8, fps: 60, nv12: (fullRange: fullRange, colorspace: 1)) { buffer, _ in
                lock.lock()
                if delivered == nil { delivered = buffer }
                lock.unlock()
            }
            let waitEnd = CACurrentMediaTime() + 0.25
            while CACurrentMediaTime() < waitEnd {
                lock.lock()
                let done = delivered != nil
                lock.unlock()
                if done { break }
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005))
            }
            capture.stop()
            capture.deliveryQueue.sync {}
            lock.lock()
            let buffer = delivered
            lock.unlock()
            guard let buffer else {
                failures.append("capture NV12 fullRange=\(fullRange) delivered no frame")
                continue
            }
            let expectedFormat = fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            if CVPixelBufferGetPixelFormatType(buffer) != expectedFormat || CVPixelBufferGetIOSurface(buffer) == nil {
                failures.append("capture NV12 fullRange=\(fullRange) wrong format or missing IOSurface")
                continue
            }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            for (x, y, ey, ecb, ecr) in points {
                let gy = Int(yBase[y * yStride + x])
                let uvOff = (y / 2) * uvStride + (x / 2) * 2
                let gcb = Int(uvBase[uvOff])
                let gcr = Int(uvBase[uvOff + 1])
                if abs(gy - ey) > 2 || abs(gcb - ecb) > 2 || abs(gcr - ecr) > 2 {
                    failures.append("capture NV12(\(fullRange)) (\(x),\(y)) got (\(gy),\(gcb),\(gcr)) != (\(ey),\(ecb),\(ecr))")
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        }

        // Verify off-main copyGame + dedicated gameCache + 60-frame periodic cache flush.
        if let queue = renderer.device.makeCommandQueue(),
           let testPool = Self.makePool(width: 8, height: 8) {
            let gameLayer = CAMetalLayer()
            gameLayer.device = renderer.device
            gameLayer.pixelFormat = .bgra8Unorm
            gameLayer.framebufferOnly = false
            gameLayer.drawableSize = CGSize(width: 8, height: 8)
            gameLayer.isHidden = false
            view.metalLayer.addSublayer(gameLayer)
            defer { gameLayer.removeFromSuperlayer() }
            capture.start(width: 8, height: 8, fps: 120) { _, _ in }
            let bgDone = DispatchSemaphore(value: 0)
            var bgFailed: String?
            DispatchQueue.global(qos: .userInitiated).async {
                let deadline = CACurrentMediaTime() + 0.5
                for i in 0..<65 {
                    if capture.allocateGame(testPool) == nil {
                        bgFailed = "capture gameCache allocation failed at frame \(i)"
                        break
                    }
                }
                if CACurrentMediaTime() < deadline,
                   let cb = queue.makeCommandBuffer(),
                   let drawable = gameLayer.nextDrawable() {
                    capture.hookLock.lock()
                    capture.hookNextTime = 0
                    capture.hookLock.unlock()
                    capture.copyGame(commandBuffer: cb, drawable: drawable)
                    cb.commit()
                    cb.waitUntilCompleted()
                }
                bgDone.signal()
            }
            while bgDone.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.002))
            }
            if let bgFailed { failures.append(bgFailed) }
            capture.stop()
            capture.deliveryQueue.sync {}
        }
        return failures
    }
}
