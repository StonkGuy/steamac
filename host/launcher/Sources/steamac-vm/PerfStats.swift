import AppKit
import Foundation
import IOKit
import QuartzCore
import Metal
import os
import Synchronization

/// `--perf-stats` / STEAMAC_PERF_STATS=1 / Settings > General: every 5 s, log how guest frames
/// travel to the screen (switchable while the VM runs, `setEnabled`).
///
///   flush   guest flushes of scanout 0 (libkrun present_frame, GPU worker thread): interval
///           distribution and libkrun's per-flush copy into our frame (alloc_frame -> present_frame)
///   shown   new frames on screen: each drawable is shown at the first display refresh after its
///           command buffer completed (displaySyncEnabled), and never at the same refresh as the
///           previous one (or, with even pacing, before its minimum on-screen time has passed).
///           The refresh grid comes from the view's CADisplayLink, so this estimate works where
///           MTLDrawable.presentedTime is 0 (macOS 15, for nearly every drawable).
///           Interval distribution, refreshes per frame (`vsyncs 2:1194 3:4` = 1194 frames held for
///           2 refreshes, 4 for 3), flush -> screen latency, flushes replaced in the mailbox before
///           the main thread took them, main-thread upload and nextDrawable waits.
///   presented  MTLDrawable.presentedTime where macOS reports it (`zero=` counts drawables without
///           one): interval between frames, wait from render completion to the screen, and phase
///           against the CADisplayLink grid (constant on a fixed refresh, spread with Adaptive-Sync).
///
/// Intervals over 25 ms (more than 1.5 frames at 60 Hz) and 50 ms are the visible stutters.
///
/// STEAMAC_PERF_FRAMES=<path> (implies the stats): one CSV line per shown frame, appended to <path>
/// (header on a new file). Lines are buffered and written about once a second by a background
/// writer, so the render threads make no syscalls per frame. Columns:
///   t_ns       shown time (vsync-grid estimate) on the mach clock (DispatchTime.uptimeNanoseconds base)
///   flush_ms   interval from the previous guest flush to this frame's flush
///   shown_ms   interval from the previous shown frame
///   copy_ms    libkrun's copy of this frame (alloc_frame -> present_frame)
///   upload_ms  main-thread texture upload of this frame
///   vsyncs     refreshes this frame was held for (0 without a display link)
/// Off (env unset): no per-frame work; the stats path itself is off unless enabled.
final class PerfStats {
    static let instance = PerfStats()
    private static let enabled = Atomic<Bool>(false)
    /// The collector while stats are on (hot paths: one relaxed atomic load when off).
    static var shared: PerfStats? { enabled.load(ordering: .relaxed) ? instance : nil }

    static let period: TimeInterval = 5

    private var lock = os_unfair_lock()
    private var flushTimes: [CFTimeInterval] = []
    private var copyMs: [Double] = []
    private var allocAt: CFTimeInterval = 0
    private var lastFlushAt: CFTimeInterval = 0
    private var shownTimes: [CFTimeInterval] = []
    private var refreshesPerFrame: [Int: Int] = [:]
    private var latencyMs: [Double] = []
    private var uploadMs: [Double] = []
    private var drawableWaitMs: [Double] = []
    private var taken = 0
    private var lastFlush: CFTimeInterval = 0
    // Per-frame values of the latest flush (GPU thread writes, main thread snapshots in frameTaken).
    private var lastFlushDeltaMs: Double = 0
    private var lastCopyMs: Double = 0
    // Per-frame export (STEAMAC_PERF_FRAMES). framesOn and frameBuf: under `lock`; the rest: frameQueue.
    private var framesOn = false
    private var frameBuf: [UInt8] = []
    private var lastFrameShown: CFTimeInterval = 0
    private var frameFile: UnsafeMutablePointer<FILE>?
    private let frameQueue = DispatchQueue(label: "es.fxgam.steamac.perf-frames", qos: .utility)
    private var frameTimer: DispatchSourceTimer?
    private var lastShown: CFTimeInterval = 0
    private var vsyncBase: CFTimeInterval = 0
    private var vsyncPeriod: CFTimeInterval = 0
    /// Renderer.minimumFrameDuration, for the on-screen estimate.
    private var minimumFrameDuration: CFTimeInterval = 0
    /// Real presentation (MTLDrawable.presentedTime) since the last report.
    private var presentedZero = 0
    private var presentedTimes: [CFTimeInterval] = []
    private var presentedIntervalMs: [Double] = []
    private var presentWaitMs: [Double] = []
    private var presentPhaseMs: [Double] = []
    private var timer: DispatchSourceTimer?
    private var displayLink: CADisplayLink?
    private let linkTarget = LinkTarget()

    private init() { linkTarget.stats = self }
    private weak var view: NSView?

    private func locked(_ body: () -> Void) {
        os_unfair_lock_lock(&lock)
        body()
        os_unfair_lock_unlock(&lock)
    }

    /// Per-frame values carried from the guest flush to the screen with the frame.
    struct FrameStamp {
        var flushedAt: CFTimeInterval = 0
        var flushMs: Double = 0
        var copyMs: Double = 0
        var uploadMs: Double = 0
    }

    /// Main thread: start / stop collecting and reporting.
    static func setEnabled(_ on: Bool) {
        guard enabled.load(ordering: .relaxed) != on else { return }
        instance.locked {
            instance.flushTimes.removeAll(); instance.copyMs.removeAll(); instance.shownTimes.removeAll()
            instance.refreshesPerFrame.removeAll(); instance.latencyMs.removeAll(); instance.uploadMs.removeAll()
            instance.drawableWaitMs.removeAll(); instance.taken = 0; instance.allocAt = 0
            instance.lastFlush = 0; instance.lastShown = 0
            instance.lastFlushAt = 0; instance.lastFlushDeltaMs = 0; instance.lastCopyMs = 0
            instance.presentedZero = 0; instance.presentedTimes.removeAll()
            instance.presentedIntervalMs.removeAll(); instance.presentWaitMs.removeAll()
            instance.presentPhaseMs.removeAll(); instance.frameBuf.removeAll(); instance.lastFrameShown = 0
        }
        enabled.store(on, ordering: .relaxed)
        if on { instance.start() } else { instance.stop() }
    }

    private func start() {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + PerfStats.period, repeating: PerfStats.period)
        t.setEventHandler { [weak self] in self?.report() }
        t.resume()
        timer = t
        if let view { attach(view: view) }
        startFrames()
        perfLog("perf: stats every \(Int(PerfStats.period)) s (intervals in ms; >25/>50 = intervals longer than that)")
    }

    private func stop() {
        timer?.cancel()
        timer = nil
        displayLink?.invalidate()
        displayLink = nil
        stopFrames()
        perfLog("perf: stats off")
    }

    /// Main thread: STEAMAC_PERF_FRAMES=<path> opens the per-frame CSV and starts its 1 s writer.
    private func startFrames() {
        guard let path = ProcessInfo.processInfo.environment["STEAMAC_PERF_FRAMES"], !path.isEmpty else { return }
        let opened: Bool = frameQueue.sync {
            guard let f = fopen(path, "a") else { return false }
            fseek(f, 0, SEEK_END)
            if ftell(f) == 0 { fputs("t_ns,flush_ms,shown_ms,copy_ms,upload_ms,vsyncs\n", f) }
            frameFile = f
            return true
        }
        guard opened else { perfLog("perf: STEAMAC_PERF_FRAMES: cannot open \(path)"); return }
        let t = DispatchSource.makeTimerSource(queue: frameQueue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.writeFrames() }
        t.resume()
        frameTimer = t
        locked { lastFrameShown = 0; framesOn = true }
        perfLog("perf: per-frame export to \(path)")
    }

    /// Main thread: stop accepting frames, write what is buffered, close the file asynchronously.
    private func stopFrames() {
        guard let t = frameTimer else { return }
        locked { framesOn = false }
        frameTimer = nil
        t.cancel()
        frameQueue.async { [self] in
            writeFrames()
            if let f = frameFile { fclose(f); frameFile = nil }
        }
    }

    /// frameQueue: drain the line buffer into the file.
    private func writeFrames() {
        var out: [UInt8] = []
        locked { swap(&out, &frameBuf) }
        guard !out.isEmpty, let f = frameFile else { return }
        out.withUnsafeBufferPointer { _ = fwrite($0.baseAddress, 1, $0.count, f) }
        fflush(f)
    }

    /// Main thread: calibrate refresh phase/period for the display showing `view` (while stats are on).
    func attach(view: NSView) {
        self.view = view
        displayLink?.invalidate()
        displayLink = nil
        guard PerfStats.shared != nil else { return }
        let link = view.displayLink(target: linkTarget, selector: #selector(LinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private final class LinkTarget: NSObject {
        weak var stats: PerfStats?
        @objc func tick(_ link: CADisplayLink) {
            guard let stats, link.duration > 0 else { return }
            let (t, d) = (link.timestamp, link.duration)
            stats.locked { stats.vsyncBase = t; stats.vsyncPeriod = d }
            if stats.displayLink === link {
                stats.displayLink = nil
            }
            link.invalidate()
        }
    }

    // GPU worker thread (libkrun display callbacks).
    func frameAllocated() {
        let now = CACurrentMediaTime()
        locked { allocAt = now }
    }

    func framePresented() {
        let now = CACurrentMediaTime()
        locked {
            flushTimes.append(now)
            let copy = allocAt > 0 ? (now - allocAt) * 1000 : 0
            if allocAt > 0 { copyMs.append(copy) }
            lastCopyMs = copy
            allocAt = 0
            if lastFlushAt > 0 { lastFlushDeltaMs = (now - lastFlushAt) * 1000 }
            lastFlushAt = now
        }
    }

    // Main thread.
    /// The flush the presenter just took (the latest one), with its per-frame values.
    func frameTaken() -> FrameStamp {
        var s = FrameStamp()
        locked {
            taken += 1
            s.flushedAt = lastFlushAt; s.flushMs = lastFlushDeltaMs; s.copyMs = lastCopyMs
        }
        return s
    }

    func setMinimumFrameDuration(_ d: CFTimeInterval) { locked { minimumFrameDuration = d } }

    /// Metal presented handler: `at` = MTLDrawable.presentedTime (0 = not reported or dropped).
    func presented(at: CFTimeInterval, completedAt: CFTimeInterval) {
        locked {
            guard at > 0 else { presentedZero += 1; return }
            if completedAt > 0 { presentWaitMs.append((at - completedAt) * 1000) }
            if let last = presentedTimes.last { presentedIntervalMs.append((at - last) * 1000) }
            presentedTimes.append(at)
            if presentedTimes.count > 2 { presentedTimes.removeFirst(presentedTimes.count - 2) }
            if vsyncPeriod > 0 {
                var phase = (at - vsyncBase).truncatingRemainder(dividingBy: vsyncPeriod)
                if phase < 0 { phase += vsyncPeriod }
                presentPhaseMs.append(phase * 1000)
            }
        }
    }
    func uploaded(ms: Double) { locked { uploadMs.append(ms) } }
    func waitedForDrawable(ms: Double) { locked { drawableWaitMs.append(ms) } }

    // Metal completion thread: the drawable's command buffer completed.
    func rendered(_ stamp: FrameStamp) {
        let now = CACurrentMediaTime()
        var csvRow: (tNs: UInt64, shownMs: Double, refreshes: Int)?
        locked {
            var shown = now
            var refreshes = 0
            if vsyncPeriod > 0 {
                shown = vsyncBase + (((now - vsyncBase) / vsyncPeriod).rounded(.up)) * vsyncPeriod
                let prev = shownTimes.last ?? lastShown
                if prev > 0 {
                    // One new drawable per refresh at most: a second one waits for the next.
                    if shown < prev + vsyncPeriod / 2 { shown = prev + vsyncPeriod }
                    // Presented with a minimum duration: not before the previous one has been on
                    // screen that long, at the first refresh after it.
                    if minimumFrameDuration > 0, shown < prev + minimumFrameDuration {
                        let steps = ((prev + minimumFrameDuration - vsyncBase) / vsyncPeriod).rounded(.up)
                        shown = vsyncBase + steps * vsyncPeriod
                    }
                    refreshes = Int(((shown - prev) / vsyncPeriod).rounded())
                    refreshesPerFrame[refreshes, default: 0] += 1
                }
            }
            if framesOn {
                let shownMs = lastFrameShown > 0 ? (shown - lastFrameShown) * 1000 : 0
                lastFrameShown = shown
                csvRow = (UInt64(max(0, shown) * 1e9), shownMs, refreshes)
            }
            shownTimes.append(shown)
            if stamp.flushedAt > 0 { latencyMs.append((shown - stamp.flushedAt) * 1000) }
        }
        if let row = csvRow {
            appendFrame(tNs: row.tNs, flushMs: stamp.flushMs, shownMs: row.shownMs,
                        copyMs: stamp.copyMs, uploadMs: stamp.uploadMs, refreshes: row.refreshes)
        }
    }

    /// Formats a CSV frame line outside `lock` into a stack byte buffer (zero Foundation formatting).
    private func appendFrame(tNs: UInt64, flushMs: Double, shownMs: Double,
                             copyMs: Double, uploadMs: Double, refreshes: Int) {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 160) { buf in
            var count = 0
            @inline(__always)
            func pushByte(_ b: UInt8) {
                if count < buf.count {
                    buf[count] = b
                    count += 1
                }
            }
            @inline(__always)
            func pushUInt64(_ v: UInt64) {
                if v == 0 { pushByte(UInt8(ascii: "0")); return }
                var n = v
                let start = count
                while n > 0 && count < buf.count {
                    let q = n / 10
                    buf[count] = UInt8(n - q * 10) &+ UInt8(ascii: "0")
                    count += 1
                    n = q
                }
                var l = start, r = count - 1
                while l < r { buf.swapAt(l, r); l += 1; r -= 1 }
            }
            @inline(__always)
            func pushFixed3(_ value: Double) {
                guard value.isFinite else { pushByte(UInt8(ascii: "0")); return }
                var scaled = (value * 1000.0).rounded()
                if scaled < 0 {
                    pushByte(UInt8(ascii: "-"))
                    scaled = -scaled
                }
                let clamped = min(scaled, Double(UInt64.max).nextDown)
                let millis = UInt64(clamped)
                let whole = millis / 1000
                let frac = millis % 1000
                pushUInt64(whole)
                pushByte(UInt8(ascii: "."))
                pushByte(UInt8(frac / 100) &+ UInt8(ascii: "0"))
                pushByte(UInt8((frac / 10) % 10) &+ UInt8(ascii: "0"))
                pushByte(UInt8(frac % 10) &+ UInt8(ascii: "0"))
            }
            @inline(__always)
            func pushInt(_ v: Int) {
                if v < 0 {
                    pushByte(UInt8(ascii: "-"))
                    pushUInt64(UInt64(truncatingIfNeeded: 0 &- v))
                } else {
                    pushUInt64(UInt64(v))
                }
            }
            pushUInt64(tNs); pushByte(UInt8(ascii: ","))
            pushFixed3(flushMs); pushByte(UInt8(ascii: ","))
            pushFixed3(shownMs); pushByte(UInt8(ascii: ","))
            pushFixed3(copyMs); pushByte(UInt8(ascii: ","))
            pushFixed3(uploadMs); pushByte(UInt8(ascii: ","))
            pushInt(refreshes); pushByte(UInt8(ascii: "\n"))
            let bytes = UnsafeBufferPointer(start: buf.baseAddress, count: count)
            locked {
                guard framesOn else { return }
                frameBuf.append(contentsOf: bytes)
            }
        }
    }

    private func report() {
        var flushes: [CFTimeInterval] = [], shown: [CFTimeInterval] = []
        var copy: [Double] = [], lat: [Double] = [], up: [Double] = [], wait: [Double] = []
        var hist: [Int: Int] = [:]
        var took = 0, prevFlush: CFTimeInterval = 0, prevShown: CFTimeInterval = 0, refresh: CFTimeInterval = 0
        locked {
            swap(&flushes, &flushTimes); swap(&shown, &shownTimes)
            swap(&copy, &copyMs); swap(&lat, &latencyMs); swap(&up, &uploadMs); swap(&wait, &drawableWaitMs)
            swap(&hist, &refreshesPerFrame)
            took = taken; taken = 0
            prevFlush = lastFlush; prevShown = lastShown
            if let l = flushes.last { lastFlush = l }
            if let l = shown.last { lastShown = l }
            refresh = vsyncPeriod
        }
        // Intervals continue across reports (the first one starts at the previous report's last frame).
        func intervals(_ ts: [CFTimeInterval], from prev: CFTimeInterval) -> [Double] {
            var out: [Double] = []
            var p = prev
            for t in ts {
                if p > 0 { out.append((t - p) * 1000) }
                p = t
            }
            return out
        }
        let fi = intervals(flushes, from: prevFlush), si = intervals(shown, from: prevShown)
        let vsyncs = hist.keys.sorted().map { "\($0):\(hist[$0]!)" }.joined(separator: " ")
        var line = "perf: flush n=\(flushes.count) \(PerfStats.dist(fi))"
        line += " copy avg/max=\(PerfStats.avgMax(copy))"
        line += " | shown n=\(shown.count) \(PerfStats.dist(si))"
        line += " vsyncs(\(refresh > 0 ? String(format: "%.0f Hz", 1 / refresh) : "?")) \(vsyncs.isEmpty ? "-" : vsyncs)"
        line += " lat p50/p99=\(PerfStats.f(PerfStats.pct(lat, 50)))/\(PerfStats.f(PerfStats.pct(lat, 99)))"
        line += " replaced=\(max(0, flushes.count - took))"
        line += " upload avg/max=\(PerfStats.avgMax(up)) drawable-wait max=\(PerfStats.f(wait.max() ?? 0))"
        line += " | \(HostTelemetry.current().formatted)"
        perfLog(line)
        // Real presentation: wait = completion -> on screen, phase = position in the CADisplayLink
        // refresh grid. A fixed refresh spreads waits over a refresh and keeps one phase; a
        // variable refresh following the frames keeps waits short and lets the phase drift.
        var pZero = 0, pInt: [Double] = [], pWait: [Double] = [], pPhase: [Double] = []
        locked {
            swap(&pZero, &presentedZero); swap(&pInt, &presentedIntervalMs)
            swap(&pWait, &presentWaitMs); swap(&pPhase, &presentPhaseMs)
        }
        if !pInt.isEmpty || pZero > 0 {
            func p3(_ v: [Double]) -> String {
                "\(PerfStats.f(PerfStats.pct(v, 5)))/\(PerfStats.f(PerfStats.pct(v, 50)))/\(PerfStats.f(PerfStats.pct(v, 95)))"
            }
            perfLog("perf: presented n=\(pInt.count) zero=\(pZero) interval p5/p50/p95=\(p3(pInt))"
                + " wait p5/p50/p95=\(p3(pWait)) phase p5/p50/p95=\(p3(pPhase))"
                + " (refresh \(refresh > 0 ? String(format: "%.2f ms", refresh * 1000) : "?"))")
        }
    }

    private static func f(_ v: Double) -> String { String(format: "%.1f", v) }

    private static func pct(_ v: [Double], _ p: Double) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s[min(s.count - 1, Int((Double(s.count - 1) * p / 100).rounded()))]
    }

    private static func dist(_ v: [Double]) -> String {
        // +0.5 ms: shown intervals are whole refreshes (3 x 8.33 ms must count as > 25).
        let over25 = v.filter { $0 > 24.5 }.count, over50 = v.filter { $0 > 49.5 }.count
        return "p50/p95/p99/max=\(f(pct(v, 50)))/\(f(pct(v, 95)))/\(f(pct(v, 99)))/\(f(v.max() ?? 0)) >25=\(over25) >50=\(over50)"
    }

    private static func avgMax(_ v: [Double]) -> String {
        guard !v.isEmpty else { return "0.0/0.0" }
        return "\(f(v.reduce(0, +) / Double(v.count)))/\(f(v.max()!))"
    }

    /// GPU utilization read passively from IOKit `IOAccelerator` `PerformanceStatistics`.
    struct GPUUtilization: Equatable {
        var devicePct: Int?
        var rendererPct: Int?
        var tilerPct: Int?

        private static var serviceLock = os_unfair_lock()
        private static var cachedService: io_service_t = 0

        private static func readStats(from service: io_service_t) -> GPUUtilization? {
            guard service != 0,
                  let cfProps = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString,
                                                              kCFAllocatorDefault, 0)?.takeRetainedValue(),
                  let stats = cfProps as? [String: Any] else { return nil }
            return parse(performanceStatistics: stats)
        }

        private static func resolveService() -> io_service_t {
            if let registryID = MTLCreateSystemDefaultDevice()?.registryID {
                let direct = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(registryID))
                if direct != 0 {
                    if readStats(from: direct) != nil { return direct }
                    IOObjectRelease(direct)
                }
            }
            var iter: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == KERN_SUCCESS else {
                return 0
            }
            defer { IOObjectRelease(iter) }
            while true {
                let service = IOIteratorNext(iter)
                guard service != 0 else { break }
                if readStats(from: service) != nil { return service }
                IOObjectRelease(service)
            }
            return 0
        }

        /// Reads `PerformanceStatistics` passively without waking or suspending any process.
        static func sample() -> GPUUtilization? {
            os_unfair_lock_lock(&serviceLock)
            let service = cachedService
            if service != 0 { IOObjectRetain(service) }
            os_unfair_lock_unlock(&serviceLock)
            if service != 0 {
                defer { IOObjectRelease(service) }
                if let parsed = readStats(from: service) { return parsed }
                os_unfair_lock_lock(&serviceLock)
                if cachedService == service {
                    IOObjectRelease(cachedService)
                    cachedService = 0
                }
                os_unfair_lock_unlock(&serviceLock)
            }
            let fresh = resolveService()
            guard fresh != 0 else { return nil }
            let parsed = readStats(from: fresh)
            os_unfair_lock_lock(&serviceLock)
            if cachedService == 0 {
                cachedService = fresh
            } else {
                IOObjectRelease(fresh)
            }
            os_unfair_lock_unlock(&serviceLock)
            return parsed
        }

        static func parse(performanceStatistics stats: [String: Any]) -> GPUUtilization? {
            func pct(_ key: String) -> Int? {
                guard let raw = stats[key] else { return nil }
                let obj = raw as AnyObject
                guard CFGetTypeID(obj) != CFBooleanGetTypeID(), let n = raw as? NSNumber else { return nil }
                if CFNumberIsFloatType(n as CFNumber) {
                    let d = n.doubleValue
                    guard d.isFinite, d.rounded() == d, d >= 0, d <= 100 else { return nil }
                    return Int(d)
                }
                let v = n.intValue
                return (0...100).contains(v) ? v : nil
            }
            let u = GPUUtilization(devicePct: pct("Device Utilization %"),
                                   rendererPct: pct("Renderer Utilization %"),
                                   tilerPct: pct("Tiler Utilization %"))
            return (u.devicePct != nil || u.rendererPct != nil || u.tilerPct != nil) ? u : nil
        }
    }

    /// Host GPU utilization and thermal state emitted on the 5 s `perf:` (and `memory:` when enabled) heartbeats.
    struct HostTelemetry: Equatable {
        var gpu: GPUUtilization?
        var thermal: String

        static func current(gpuSample: () -> GPUUtilization? = GPUUtilization.sample,
                            thermalState: () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }) -> HostTelemetry {
            HostTelemetry(gpu: gpuSample(), thermal: thermalLabel(thermalState()))
        }

        static func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
            switch state {
            case .nominal: return "nominal"
            case .fair: return "fair"
            case .serious: return "serious"
            case .critical: return "critical"
            @unknown default: return "unknown(\(state.rawValue))"
            }
        }

        var formatted: String {
            let d = gpu?.devicePct.map(String.init) ?? "?"
            let r = gpu?.rendererPct.map(String.init) ?? "?"
            let t = gpu?.tilerPct.map(String.init) ?? "?"
            return "gpu dev/ren/til=\(d)/\(r)/\(t)% thermal=\(thermal)"
        }

        static func parse(formatted line: String) -> HostTelemetry? {
            let tokens = line.split(whereSeparator: \.isWhitespace)
            guard let gpuIdx = tokens.firstIndex(where: { $0.hasPrefix("dev/ren/til=") }),
                  gpuIdx > 0, tokens[gpuIdx - 1] == "gpu",
                  let thermalTok = tokens.first(where: { $0.hasPrefix("thermal=") }) else { return nil }
            let rawGpu = tokens[gpuIdx].dropFirst("dev/ren/til=".count)
            guard rawGpu.hasSuffix("%") else { return nil }
            let parts = rawGpu.dropLast().split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 3 else { return nil }
            var parsedPcts: [Int?] = []
            for p in parts {
                if p == "?" {
                    parsedPcts.append(nil)
                } else if let n = Int(p), (0...100).contains(n) {
                    parsedPcts.append(n)
                } else {
                    return nil
                }
            }
            let gpu = GPUUtilization(devicePct: parsedPcts[0], rendererPct: parsedPcts[1], tilerPct: parsedPcts[2])
            let thermal = String(thermalTok.dropFirst("thermal=".count))
            guard !thermal.isEmpty else { return nil }
            let hasGpu = gpu.devicePct != nil || gpu.rendererPct != nil || gpu.tilerPct != nil
            return HostTelemetry(gpu: hasGpu ? gpu : nil, thermal: thermal)
        }
    }

    static func selfCheck() -> [String] {
        var failures: [String] = []
        if GPUUtilization.parse(performanceStatistics: [:]) != nil
            || GPUUtilization.parse(performanceStatistics: ["Device Utilization %": "bad"]) != nil
            || GPUUtilization.parse(performanceStatistics: ["Device Utilization %": true, "Renderer Utilization %": NSNumber(value: true)]) != nil
            || GPUUtilization.parse(performanceStatistics: ["Device Utilization %": 101, "Tiler Utilization %": -1]) != nil
            || GPUUtilization.parse(performanceStatistics: ["Device Utilization %": Double.nan]) != nil
            || GPUUtilization.parse(performanceStatistics: ["Device Utilization %": Double.infinity]) != nil
            || GPUUtilization.parse(performanceStatistics: ["Device Utilization %": 42.5]) != nil {
            failures.append("perf GPU stats parser accepted missing, boolean, out-of-range or non-numeric utilization")
        }
        let fullStats: [String: Any] = [
            "Device Utilization %": NSNumber(value: 67),
            "Renderer Utilization %": NSNumber(value: 54),
            "Tiler Utilization %": NSNumber(value: 19),
        ]
        if GPUUtilization.parse(performanceStatistics: fullStats) != GPUUtilization(devicePct: 67, rendererPct: 54, tilerPct: 19) {
            failures.append("perf GPU stats parser lost PerformanceStatistics percentages")
        }
        let partialStats: [String: Any] = [
            "Device Utilization %": 42,
            "Renderer Utilization %": 31,
        ]
        if GPUUtilization.parse(performanceStatistics: partialStats) != GPUUtilization(devicePct: 42, rendererPct: 31, tilerPct: nil) {
            failures.append("perf GPU stats parser failed on partial PerformanceStatistics")
        }
        let expectedThermal: [(ProcessInfo.ThermalState, String)] = [
            (.nominal, "nominal"), (.fair, "fair"), (.serious, "serious"), (.critical, "critical")
        ]
        for (state, label) in expectedThermal where HostTelemetry.thermalLabel(state) != label {
            failures.append("perf thermal label mismatch for \(label)")
        }
        let samples: [HostTelemetry] = [
            HostTelemetry(gpu: GPUUtilization(devicePct: 67, rendererPct: 54, tilerPct: 19), thermal: "fair"),
            HostTelemetry(gpu: GPUUtilization(devicePct: 42, rendererPct: 31, tilerPct: nil), thermal: "nominal"),
            HostTelemetry(gpu: nil, thermal: "serious"),
        ]
        for sample in samples {
            let line = "perf: flush n=60 p50/p95/p99/max=16.7/16.7/16.8/17.0 >25=0 >50=0 | \(sample.formatted)"
            if HostTelemetry.parse(formatted: line) != sample {
                failures.append("perf host telemetry round-trip mismatch for \(sample.formatted)")
            }
        }
        if HostTelemetry.parse(formatted: "gpu dev/ren/til=45/bad/12% thermal=nominal") != nil
            || HostTelemetry.parse(formatted: "gpu dev/ren/til=45/12/10 thermal=nominal") != nil
            || HostTelemetry.parse(formatted: "gpu dev/ren/til=45/12/10%") != nil
            || HostTelemetry.parse(formatted: "dev/ren/til=45/12/10% thermal=nominal") != nil
            || HostTelemetry.parse(formatted: "other dev/ren/til=45/12/10% thermal=nominal") != nil
            || HostTelemetry.parse(formatted: "gpu dev/ren/til=101/12/10% thermal=nominal") != nil
            || HostTelemetry.parse(formatted: "gpu dev/ren/til=45/-1/10% thermal=nominal") != nil {
            failures.append("perf host telemetry parser accepted malformed line")
        }
        let savedPerfFrames = getenv("STEAMAC_PERF_FRAMES").map { String(cString: $0) }
        let wasPerfEnabled = PerfStats.shared != nil
        unsetenv("STEAMAC_PERF_FRAMES")
        defer {
            PerfStats.setEnabled(wasPerfEnabled)
            if let savedPerfFrames { setenv("STEAMAC_PERF_FRAMES", savedPerfFrames, 1) }
            else { unsetenv("STEAMAC_PERF_FRAMES") }
        }
        PerfStats.setEnabled(false)
        if PerfStats.shared != nil { failures.append("perf stats remained active after disable") }
        let memDiag = VMMemoryDiagnostics()
        memDiag.sample()
        let memOff = memDiag.history()
        if memOff.contains("gpu dev/ren/til=") || memOff.contains("thermal=") {
            failures.append("memory heartbeat emitted GPU/thermal telemetry while disabled")
        }
        PerfStats.setEnabled(true)
        if PerfStats.shared == nil { failures.append("perf stats inactive after enable") }
        memDiag.sample()
        let memOnLast = memDiag.history().split(separator: "\n").dropFirst().first.map(String.init) ?? ""
        if HostTelemetry.parse(formatted: memOnLast) == nil {
            failures.append("memory heartbeat missing GPU/thermal telemetry while enabled: \(memOnLast)")
        }
        PerfStats.setEnabled(false)
        if PerfStats.shared != nil { failures.append("perf stats failed to disable") }
        let live = HostTelemetry.current()
        if live.thermal.isEmpty { failures.append("perf live thermal state empty") }
        if let g = live.gpu {
            for pct in [g.devicePct, g.rendererPct, g.tilerPct].compactMap({ $0 }) where pct < 0 || pct > 100 {
                failures.append("perf live GPU utilization out of range: \(pct)%")
            }
        }
        return failures
    }
}

/// Perf lines carry an ISO8601 wall-clock prefix (local offset) ahead of "[steamac-vm] perf:", so
/// they align with guest samples. The "] perf: " marker stays intact for the support report filter.
func perfLog(_ message: String) {
    let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current,
                                            formatOptions: [.withInternetDateTime, .withFractionalSeconds])
    LogOutput.write("\(stamp) [steamac-vm] \(message)\n")
    CrashReporting.logged(message)
}

/// Independent of the performance-statistics setting and of the main queue.
/// Logical Vulkan/shm/Metal totals overlap; none may be added to phys_footprint.
/// Keeping the categories together distinguishes live application allocations,
/// deferred shm reclamation and driver/private growth in the next hang report.
final class VMMemoryDiagnostics: @unchecked Sendable {
    static let shared = VMMemoryDiagnostics()
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var samples: [String] = []
    private var cachedHistory = ""
    private var cachedMallocSummary = "malloc-in-use=0 malloc-allocated=0"
    private var guest: (at: TimeInterval, counters: String)?
    private let device = MTLCreateSystemDefaultDevice()
    private let regionDiagnostics = MemoryRegionDiagnostics()
    private var instrumentation = MetalInstrumentation()
    private typealias VulkanStats = @convention(c) (UnsafeMutablePointer<UInt64>) -> Void
    private let vulkanStats: VulkanStats? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "virgl_steamac_memory_stats") else { return nil }
        return unsafeBitCast(symbol, to: VulkanStats.self)
    }()

    fileprivate init() { samples.reserveCapacity(12) }

    /// Only known numeric fields from fx.progress may enter crash diagnostics.
    func guestMemory(_ line: String) {
        let fields = line.split(separator: " ")
        let keys = ["free", "available", "cached", "anon", "swap", "swap-total", "stall"]
        guard fields.count == keys.count + 1 else { return }
        var counters = ""
        for (field, key) in zip(fields.dropFirst(), keys) {
            let pair = field.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, pair[0] == key, let value = UInt64(pair[1]) else { return }
            counters += " guest-\(key)=\(value)"
        }
        lock.withLock { guest = (CACurrentMediaTime(), counters) }
    }

    static func readVMInfo(_ info: inout task_vm_info_data_t) -> kern_return_t {
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        return withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
    }

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: 10)
        timer.setEventHandler { [weak self] in self?.sample() }
        self.timer = timer
        timer.resume()
    }

    func history(refreshMalloc: Bool = false) -> String {
        if refreshMalloc {
            var malloc = malloc_statistics_t()
            malloc_zone_statistics(nil, &malloc)
            let mallocSummary = "malloc-in-use=\(malloc.size_in_use >> 20) malloc-allocated=\(malloc.size_allocated >> 20)"
            lock.lock(); defer { lock.unlock() }
            cachedMallocSummary = mallocSummary
            let text = Self.formatHistory(mallocSummary: mallocSummary, samples: samples)
            cachedHistory = text
            return text
        }
        lock.lock()
        let cached = cachedHistory
        let empty = cached.isEmpty
        let summary = cachedMallocSummary
        let body = samples
        lock.unlock()
        if !empty { return cached }
        return Self.formatHistory(mallocSummary: summary, samples: body)
    }

    private static func formatHistory(mallocSummary: String, samples: [String]) -> String {
        // The combined GPU report has a hard size cap. Preserve the sample
        // nearest the failure, not the one from two minutes before it.
        "VM memory snapshots (newest first; MiB; overlapping categories, not additive; \(mallocSummary)):\n"
            + samples.reversed().joined(separator: "\n")
    }

    fileprivate func sample() {
        if let changed = instrumentation.sample() {
            log("Metal instrumentation loaded: \(changed.tag); dyld images: \(changed.images.isEmpty ? "none" : changed.images.joined(separator: ","))")
            CrashReporting.metalInstrumentationChanged(changed.tag)
        }
        let host = CrashReporting.HostMemory.current()
        var info = task_vm_info_data_t()
        let result = Self.readVMInfo(&info)
        var line = "t=\(Int(ProcessInfo.processInfo.systemUptime))"
        if result == KERN_SUCCESS {
            line += " footprint=\(info.phys_footprint >> 20) resident=\(info.resident_size >> 20)"
                + " internal=\(info.internal >> 20) compressed=\(info.compressed >> 20)"
                + " external=\(info.external >> 20) reusable=\(info.reusable >> 20)"
                + " device=\(info.device >> 20) graphics=\(info.ledger_tag_graphics_footprint >> 20)"
                + " graphics-compressed=\(info.ledger_tag_graphics_footprint_compressed >> 20)"
                + " vm-regions=\(info.region_count)"
            line += " footprint-peak=\(info.ledger_phys_footprint_peak >> 20)"
        } else {
            line += " task-info-error=\(result)"
        }
        if let counts = ShaderCompileMonitor.driverActivity(includeBackground: true) {
            line += " kk-pending=\(counts.pending) kk-compiled=\(counts.done)"
        }
        if let pool = ShaderCompileMonitor.compileMemory() { line += " " + pool }
        if let guest = lock.withLock({ guest }), CACurrentMediaTime() - guest.at < 20 {
            line += guest.counters
        }
        if let peak = ShaderCompileMonitor.commandStoragePeak() {
            line += " kk-command-peak=\(peak >> 20)"
        }
        if let device {
            line += " metal-allocated=\(device.currentAllocatedSize >> 20)"
                + " metal-recommended=\(device.recommendedMaxWorkingSetSize >> 20)"
        }
        if let vulkanStats {
            var values = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
            withUnsafeMutableBytes(of: &values) { vulkanStats($0.bindMemory(to: UInt64.self).baseAddress!) }
            line += " vkr-live=\(values.0 >> 20) vkr-count=\(values.1)"
                + " shm-mapped=\(values.2 >> 20) shm-deferred=\(values.3 >> 20)"
        } else {
            line += " vkr-stats=unavailable"
        }
        line += " host-pressure=\(host.pressure) host-available-pct=\(host.availablePercent.map(String.init) ?? "?")"
            + " host-swap-used=\(host.swapUsed.map { String($0 >> 20) } ?? "?")"
            + " host-swap-total=\(host.swapTotal.map { String($0 >> 20) } ?? "?")"
        if PerfStats.shared != nil {
            line += " " + PerfStats.HostTelemetry.current().formatted
        }
        var mallocSummary: String?
        if host.pressure != "normal" || PerfStats.shared != nil {
            var malloc = malloc_statistics_t()
            malloc_zone_statistics(nil, &malloc)
            mallocSummary = "malloc-in-use=\(malloc.size_in_use >> 20) malloc-allocated=\(malloc.size_allocated >> 20)"
        }
        // Capture the quick counters together before walking thousands of mappings.
        if result == KERN_SUCCESS,
           let regions = regionDiagnostics.sample(footprint: info.phys_footprint, hostPressure: host.pressure,
                                                   regionCount: Int(info.region_count)) {
            line += " " + regions
        }
        lock.lock()
        if samples.count == 12 { samples.removeFirst() }
        samples.append(line)
        if let mallocSummary {
            cachedMallocSummary = mallocSummary
        }
        cachedHistory = Self.formatHistory(mallocSummary: cachedMallocSummary, samples: samples)
        lock.unlock()
        log("memory: " + line + " (MiB; overlapping categories)")
    }
}
