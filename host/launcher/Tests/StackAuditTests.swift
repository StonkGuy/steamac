// Standalone swiftc verification suite for Network (UnixSocketHTTP, ProcessWait),
// VRHost.wait, and ShaderStore (fetchRows buffer growth, ShadersModel async coalescing).
// Run via `swiftc` with stubbed external launcher types/modules.

import CKrun
import Combine
import Darwin
import Foundation

// MARK: - Minimal stubs for standalone compilation of Network.swift / ShaderStore.swift / VRHost.swift

struct OptionError: LocalizedError, CustomStringConvertible {
    let description: String
    let localized: String?
    init(_ d: String, localized: String? = nil) { description = d; self.localized = localized }
    var errorDescription: String? { localized ?? description }
}

func log(_ message: String) {
    _ = message
}

// VM.swift's libkrun call helpers; no test makes a libkrun call.
func krunHandle(_ name: String, _ call: (UnsafeMutablePointer<KrunError?>) -> UnsafeMutableRawPointer?) throws
    -> UnsafeMutableRawPointer { throw OptionError(name) }

func krunSoundSymbol<T>(_ name: String, _: T.Type) -> T? { nil }

func withKrunString<T>(_ string: String, _ body: (KrunStr) throws -> T) rethrows -> T {
    try string.withCString { try body(KrunStr(data: $0, len: string.utf8.count)) }
}

final class LauncherSettings {
    static let defaultDomain = "es.fxgam.steamac.test"
    static var domain: String { defaultDomain }
    var shaderCacheGiB: Int = 4
    let defaults = UserDefaults.standard
}

struct Options {
    enum GraphicsPath { case dxmt, moltenvk }
    enum VRCodec: String { case automatic = "auto", hevc, h264 }
    enum VRUpscaler: String { case metalfx, bilinear }
    enum VRSpacewarp: String { case headset, on, off }
    var vr = false
    var graphicsPath: GraphicsPath = .dxmt
    var vrBitrateMbps = 50
    var vrAdaptiveBitrate = true
    var vrEyeSize = ""
    var vrCodec: VRCodec = .automatic
    var vrPairOnRequest = true
    var vrRenderScale: Double = 1.0
    var vrUpscaler: VRUpscaler = .metalfx
    var vrSharpness: Double = 0
    var vrForceSRGB = false
    var vrKeyframeInterval: Double = 0
    var vrTCPOnly = false
    var vrVirtualDesktop = false
    var vrSpacewarp: VRSpacewarp = .headset
    var vrGameAppID = 0
    var vrGameName: String?
}

extension LauncherSettings {
    enum VRPreset: CaseIterable {
        case low, medium, high, ultra
        var renderScale: Double { 1 }
        var bitrateMbps: Int {
            switch self {
            case .low: return 30
            case .medium: return 40
            case .high: return 50
            case .ultra: return 80
            }
        }
    }
    static let vrDefaultGameAppID = 438100
    static let vrDefaultBitrateMbps = 50
    static let vrRenderScaleRange = 0.5...1.0
    static let vrBitrateRange = 5...200
    static let vrEyeSizes = ["1248x1344", "1440x1584"]
    static func vrEyeSizeValid(_ s: String) -> Bool { !s.isEmpty }
}

extension Options {
    static func vrArg(_ on: Bool) -> (key: String, value: String)? { on ? ("steamac.vr", "1") : nil }
    static func vrTrackerArg(vr: Bool, appID: Int) -> (key: String, value: String)? {
        (vr && appID > 0) ? ("steamac.vr_companion", "\(appID)") : nil
    }
}

enum VRControl {
    static let socketPath = "/tmp/nonexistent-vrcontrol.sock"
    static func request(_ line: String, path: String = socketPath) -> Data? { nil }
}

enum VRPanelSelfTest {
    static func text() -> Int { 0 }
    static func control(socket: String, executable: String, round: Int) -> Int { 0 }
}

// MARK: - Test helpers

private var failures = 0
private var checks = 0

private func check(_ cond: @autoclosure () -> Bool, _ name: String) {
    checks += 1
    if cond() {
        print("PASS: \(name)")
    } else {
        failures += 1
        fputs("FAIL: \(name)\n", stderr)
    }
}

private func makeTempDir(_ prefix: String) -> String {
    let dir = "/tmp/\(prefix)-\(getpid())"
    try? FileManager.default.removeItem(atPath: dir)
    try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}

private func bindUnixStreamSocket(_ path: String) -> Int32 {
    unlink(path)
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    precondition(fd >= 0)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        buf.copyBytes(from: bytes)
        buf[bytes.count] = 0
    }
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let b = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    precondition(b == 0)
    precondition(Darwin.listen(fd, 16) == 0)
    return fd
}

private func sendAll(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var off = 0
        while off < raw.count {
            let n = Darwin.send(fd, base + off, raw.count - off, 0)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            off += n
        }
    }
}

private func spawnChild(_ args: [String]) -> pid_t {
    var cArgs = args.map { strdup($0) } + [nil]
    defer { for p in cArgs { free(p) } }
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, args[0], nil, nil, &cArgs, nil)
    precondition(rc == 0)
    return pid
}

// MARK: - Tests

func testUnixSocketHTTP() {
    let dir = makeTempDir("stack-audit-http")
    defer { try? FileManager.default.removeItem(atPath: dir) }

    // 1. ENOENT on missing socket and sun_path >= 104 rejection
    do {
        _ = try UnixSocketHTTP.request(socket: dir + "/missing.sock", method: "GET", path: "/all", timeout: 1)
        check(false, "UnixSocketHTTP ENOENT should throw")
    } catch {
        check("\(error)".contains("No such file") || "\(error)".contains("errno 2"), "UnixSocketHTTP ENOENT error: \(error)")
    }
    let exactLimitPath = "/" + String(repeating: "a", count: 103) // 104 bytes == sizeof(sun_path), lacks NUL room
    do {
        _ = try UnixSocketHTTP.request(socket: exactLimitPath, method: "GET", path: "/all", timeout: 1)
        check(false, "UnixSocketHTTP sun_path >= 104 should throw")
    } catch {
        check("\(error)".contains("socket path too long"), "UnixSocketHTTP rejects sun_path length >= 104: \(error)")
    }
    let diagMissing = Gvproxy.forwardingDiagnostics(runDir: dir)
    check(diagMissing.contains("gvproxy forward API unavailable:"), "Gvproxy.forwardingDiagnostics missing socket")

    // 2. Round-trip POST + GET + non-2xx + split chunked + timeout on real AF_UNIX server
    let sock = dir + "/api.sock"
    let listener = bindUnixStreamSocket(sock)
    defer { close(listener) }

    let serverQueue = DispatchQueue(label: "test.unix-http-server")
    let acceptedDone = DispatchSemaphore(value: 0)
    final class Flag: @unchecked Sendable { var done = false }
    let serverFlag = Flag()

    serverQueue.async {
        while !serverFlag.done {
            let client = Darwin.accept(listener, nil, nil)
            if client < 0 { break }
            var one: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var reqBuf = Data()
            var tmp = [UInt8](repeating: 0, count: 4096)
            // Read request headers + body if Content-Length
            while true {
                let n = Darwin.recv(client, &tmp, tmp.count, 0)
                if n <= 0 { break }
                reqBuf.append(tmp, count: n)
                if let hdrEnd = reqBuf.range(of: Data("\r\n\r\n".utf8)) {
                    let hdr = String(decoding: reqBuf[..<hdrEnd.lowerBound], as: UTF8.self)
                    var cl = 0
                    for line in hdr.components(separatedBy: "\r\n") {
                        if line.lowercased().hasPrefix("content-length:") {
                            cl = Int(line.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) ?? 0
                        }
                    }
                    if reqBuf.count >= hdrEnd.upperBound + cl { break }
                }
            }
            let reqStr = String(decoding: reqBuf, as: UTF8.self)
            if reqStr.hasPrefix("POST /services/forwarder/expose ") {
                let body = #"{"ok":true}"#
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
                sendAll(client, Data(resp.utf8))
                close(client)
            } else if reqStr.hasPrefix("POST /services/forwarder/unexpose ") {
                let body = "port not forwarded"
                let resp = "HTTP/1.1 400 Bad Request\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
                sendAll(client, Data(resp.utf8))
                close(client)
            } else if reqStr.hasPrefix("GET /services/forwarder/all ") {
                let parts = [
                    "HTTP/1.1 200 OK\r\nTrans",
                    "fer-Encoding: chunked\r\n\r\n",
                    "7\r\n{\"forwa",
                    "\r\n5\r\nrds\":\r",
                    "\nf;ext=1\r\n[\"udp:27031\"",
                    "]}\n\r\n0\r\n\r\n",
                ]
                for p in parts {
                    sendAll(client, Data(p.utf8))
                    usleep(5_000)
                }
                close(client)
            } else if reqStr.hasPrefix("GET /chunk-overflow ") {
                let resp = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\ntest\r\n7fffffffffffffff\r\n"
                sendAll(client, Data(resp.utf8))
                close(client)
            } else if reqStr.hasPrefix("GET /eof-oversize ") {
                let payload = String(repeating: "x", count: 256)
                let resp = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" + payload
                sendAll(client, Data(resp.utf8))
                close(client)
            } else if reqStr.hasPrefix("GET /slow ") {
                usleep(400_000)
                close(client)
                acceptedDone.signal()
            } else {
                close(client)
            }
        }
    }

    // Round-trip 200 OK via Gvproxy.forward
    let proxy = Gvproxy(runDir: dir)
    do {
        try proxy.forward(protocol: "udp", local: "0.0.0.0:27031", remote: "192.168.127.2:27031")
        check(true, "UnixSocketHTTP round-trip via Gvproxy.forward")
    } catch {
        check(false, "UnixSocketHTTP round-trip failed: \(error)")
    }

    // Split chunked Transfer-Encoding + header split across recv()
    do {
        let resp = try UnixSocketHTTP.request(socket: sock, method: "GET", path: "/services/forwarder/all", timeout: 2)
        let text = String(decoding: resp.body, as: UTF8.self)
        check(resp.status == 200 && text == "{\"forwards\":[\"udp:27031\"]}\n", "UnixSocketHTTP split chunked body: \(text.debugDescription)")
    } catch {
        check(false, "UnixSocketHTTP split chunked failed: \(error)")
    }

    let diagOk = Gvproxy.forwardingDiagnostics(runDir: dir)
    check(diagOk.contains("status: 200") && diagOk.contains("udp:27031"), "Gvproxy.forwardingDiagnostics uses UnixSocketHTTP")

    // Non-2xx error body
    do {
        let resp = try UnixSocketHTTP.request(socket: sock, method: "POST", path: "/services/forwarder/unexpose", body: Data("{}".utf8), timeout: 2)
        check(resp.status == 400 && String(decoding: resp.body, as: UTF8.self) == "port not forwarded", "UnixSocketHTTP non-2xx preserves body")
    } catch {
        check(false, "UnixSocketHTTP non-2xx request threw unexpectedly: \(error)")
    }
    do {
        try proxy.forward(protocol: "udp", local: "0.0.0.0:27031", remote: nil)
        check(false, "Gvproxy.forward non-2xx should throw")
    } catch {
        check("\(error)".contains("port not forwarded"), "Gvproxy.forward throws non-2xx error body: \(error)")
    }

    // Oversized hex chunk length after initial non-empty chunk must throw without integer-overflow trap
    do {
        _ = try UnixSocketHTTP.request(socket: sock, method: "GET", path: "/chunk-overflow", timeout: 2)
        check(false, "UnixSocketHTTP chunk-overflow should throw")
    } catch {
        check("\(error)".contains("exceeded"), "UnixSocketHTTP chunked overflow threw cleanly: \(error)")
    }

    // EOF-delimited body exceeding maxResponseBytes must throw rather than silently truncate
    do {
        _ = try UnixSocketHTTP.request(socket: sock, method: "GET", path: "/eof-oversize", timeout: 2, maxResponseBytes: 64)
        check(false, "UnixSocketHTTP eof-oversize should throw")
    } catch {
        check("\(error)".contains("exceeded"), "UnixSocketHTTP EOF oversize threw cleanly: \(error)")
    }

    // Non-finite timeouts must clamp safely instead of trapping
    check(ProcessWait.waitForExit(pid: 999_999_999, timeout: .nan), "ProcessWait handles NaN timeout safely")
    check(ProcessWait.waitForExit(pid: 999_999_999, timeout: .infinity), "ProcessWait handles infinity timeout safely")

    // SO_RCVTIMEO timeout
    let t0 = DispatchTime.now().uptimeNanoseconds
    do {
        _ = try UnixSocketHTTP.request(socket: sock, method: "GET", path: "/slow", timeout: 0.12)
        check(false, "UnixSocketHTTP timeout should throw")
    } catch {
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        check("\(error)".contains("timed out") && elapsedMs < 350.0, "UnixSocketHTTP SO_RCVTIMEO timed out in \(Int(elapsedMs))ms: \(error)")
    }
    _ = acceptedDone.wait(timeout: .now() + 1)
    serverFlag.done = true
}

func testProcessWait() {
    // 1. Already-exited and reaped PID -> ESRCH returns immediately without waiting for timeout
    let fastPid = spawnChild(["/usr/bin/true"])
    var st: Int32 = 0
    _ = waitpid(fastPid, &st, 0)
    let t0 = DispatchTime.now().uptimeNanoseconds
    let exitedESRCH = ProcessWait.waitForExit(pid: fastPid, timeout: 2.0)
    let elapsedESRCH = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
    check(exitedESRCH && elapsedESRCH < 100.0, "ProcessWait already-exited ESRCH returned in \(Int(elapsedESRCH))ms")

    // 2. Zombie PID (exited, not yet reaped) -> ESRCH/waitpid fallback reaps cleanly
    let zombiePid = spawnChild(["/usr/bin/true"])
    usleep(80_000)
    let tZombie = DispatchTime.now().uptimeNanoseconds
    let zombieStatus = ProcessWait.waitAndReap(pid: zombiePid, timeout: 2.0)
    let elapsedZombie = Double(DispatchTime.now().uptimeNanoseconds - tZombie) / 1_000_000.0
    check(zombieStatus == 0 && elapsedZombie < 100.0, "ProcessWait zombie reaped immediately in \(Int(elapsedZombie))ms")

    // 3. Short sleep -> wakes promptly via kqueue NOTE_EXIT before timeout
    let shortPid = spawnChild(["/bin/sleep", "0.08"])
    let tShort = DispatchTime.now().uptimeNanoseconds
    let shortStatus = ProcessWait.waitAndReap(pid: shortPid, timeout: 2.0)
    let elapsedShort = Double(DispatchTime.now().uptimeNanoseconds - tShort) / 1_000_000.0
    check(shortStatus == 0 && elapsedShort < 500.0, "ProcessWait short sleep woke in \(Int(elapsedShort))ms")

    // 4. Timeout -> returns false / nil when child outlives timeout
    let longPid = spawnChild(["/bin/sleep", "2"])
    let tTimeout = DispatchTime.now().uptimeNanoseconds
    let timedOut = !ProcessWait.waitForExit(pid: longPid, timeout: 0.1)
    let elapsedTimeout = Double(DispatchTime.now().uptimeNanoseconds - tTimeout) / 1_000_000.0
    check(timedOut && elapsedTimeout >= 80.0 && elapsedTimeout < 400.0, "ProcessWait timeout fired in \(Int(elapsedTimeout))ms")
    check(ProcessWait.waitAndReap(pid: longPid, timeout: 0.05) == nil, "ProcessWait.waitAndReap returns nil on timeout")
    kill(longPid, SIGKILL)
    _ = waitpid(longPid, &st, 0)
}

func testShaderStoreBufferGrowthAndCoalescing() {
    // 1. Pre-sized row buffer growth & single-call fast path
    struct RawAppRow {
        var app: UInt32
        var pad: UInt32 = 0
        var entries: UInt64
        var bytes: UInt64
    }
    var callsSmall = 0
    let small = ShaderStore.fetchRows(initialCapacity: ShaderStore.defaultAppCapacity, stride: MemoryLayout<RawAppRow>.stride, fetch: { buf, cap in
        callsSmall += 1
        if let buf, cap >= 3 {
            let p = buf.assumingMemoryBound(to: RawAppRow.self)
            p[0] = RawAppRow(app: 438100, entries: 10, bytes: 4096)
            p[1] = RawAppRow(app: 881100, entries: 5, bytes: 2048)
            p[2] = RawAppRow(app: 0, entries: 1, bytes: 512)
        }
        return 3
    }) { p in
        (Int(p.load(as: UInt32.self)), ShaderStore.Usage(entries: p.load(fromByteOffset: 8, as: UInt64.self), bytes: p.load(fromByteOffset: 16, as: UInt64.self)))
    }
    check(callsSmall == 1 && small.count == 3 && small[0].0 == 438100 && small[2].1.bytes == 512,
          "ShaderStore.fetchRows fits in pre-sized 64-row buffer with 1 FFI call (calls=\(callsSmall))")

    // Overflow: 150 rows (> 64 initial capacity) retries once with 150-row buffer
    var callsGrow = 0
    var seenCaps: [Int] = []
    let totalRows = 150
    let grown = ShaderStore.fetchRows(initialCapacity: ShaderStore.defaultAppCapacity, stride: MemoryLayout<RawAppRow>.stride, fetch: { buf, cap in
        callsGrow += 1
        seenCaps.append(cap)
        if let buf {
            let p = buf.assumingMemoryBound(to: RawAppRow.self)
            for i in 0..<min(cap, totalRows) {
                p[i] = RawAppRow(app: UInt32(1000 + i), entries: UInt64(i + 1), bytes: UInt64((i + 1) * 100))
            }
        }
        return Int64(totalRows)
    }) { p in
        (Int(p.load(as: UInt32.self)), ShaderStore.Usage(entries: p.load(fromByteOffset: 8, as: UInt64.self), bytes: p.load(fromByteOffset: 16, as: UInt64.self)))
    }
    check(callsGrow == 2 && seenCaps == [64, 150] && grown.count == 150 && grown.last?.0 == 1149,
          "ShaderStore.fetchRows grows buffer on overflow (caps=\(seenCaps), count=\(grown.count))")

    // Empty / error (-1)
    var callsEmpty = 0
    let empty: [Int] = ShaderStore.fetchRows(initialCapacity: 16, stride: 24, fetch: { _, _ in callsEmpty += 1; return -1 }) { _ in 0 }
    check(callsEmpty == 1 && empty.isEmpty, "ShaderStore.fetchRows handles error/-1 in 1 call")

    // 2. Async coalescing & off-MainActor execution in ShaderStore.ShadersModel
    final class ModelTestState: @unchecked Sendable {
        let lock = NSLock()
        var refreshCalls = 0
        var allOffMain = true
        var cleared = false
        var blockFirstRefresh = true
        let firstStarted = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let secondFinished = DispatchSemaphore(value: 0)
        let clearFinished = DispatchSemaphore(value: 0)
    }
    let state = ModelTestState()

    let backend = ShaderStore.ShadersModel.Backend(
        stats: {
            state.lock.lock()
            if Thread.isMainThread { state.allOffMain = false }
            let isCleared = state.cleared
            state.lock.unlock()
            return ShaderStore.Stats(entries: isCleared ? 0 : 7, bytes: isCleared ? 0 : 700, budget: 1 << 30, hits: 1, misses: 0, puts: 7, evicted: 0, corrupt: 0)
        },
        usageByApp: {
            state.lock.lock()
            if Thread.isMainThread { state.allOffMain = false }
            state.refreshCalls += 1
            let n = state.refreshCalls
            let shouldBlock = state.blockFirstRefresh && n == 1
            let isCleared = state.cleared
            state.lock.unlock()
            if shouldBlock {
                state.firstStarted.signal()
                _ = state.releaseFirst.wait(timeout: .now() + 2)
            } else if n == 2 {
                state.secondFinished.signal()
            }
            return isCleared ? [] : [(app: 438100, usage: ShaderStore.Usage(entries: 7, bytes: 700))]
        },
        usageByNamespace: {
            state.lock.lock()
            if Thread.isMainThread { state.allOffMain = false }
            let isCleared = state.cleared
            state.lock.unlock()
            return isCleared ? [] : [(namespace: "dxmt", usage: ShaderStore.Usage(entries: 7, bytes: 700))]
        },
        setBudget: { _ in // evicts everything
            state.lock.lock()
            if Thread.isMainThread { state.allOffMain = false }
            state.cleared = true
            state.lock.unlock()
            state.clearFinished.signal()
        }
    )

    MainActor.assumeIsolated {
        let model = ShaderStore.ShadersModel(backend: backend)
        // Fire 10 overlapping refresh() calls while #1 is blocked
        model.refresh()
        _ = state.firstStarted.wait(timeout: .now() + 2)
        for _ in 0..<9 {
            model.refresh()
        }
        state.releaseFirst.signal()
        _ = state.secondFinished.wait(timeout: .now() + 2)
        // Drain main queue so published properties update
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        state.lock.lock()
        let countAfterCoalesce = state.refreshCalls
        state.lock.unlock()
        check(countAfterCoalesce == 2 && model.stats.entries == 7 && model.apps.count == 1 && model.paths.count == 1,
              "ShadersModel coalesced 10 overlapping refresh() calls into 2 executions (count=\(countAfterCoalesce))")

        // Mutation (setBudget) supersedes an earlier in-flight refresh via generation guard
        state.lock.lock()
        state.refreshCalls = 0
        state.blockFirstRefresh = true
        state.lock.unlock()
        model.refresh()
        _ = state.firstStarted.wait(timeout: .now() + 2)
        model.setBudget(gib: 1)
        state.releaseFirst.signal()
        _ = state.clearFinished.wait(timeout: .now() + 2)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        check(model.stats.entries == 0 && model.apps.isEmpty && model.paths.isEmpty,
              "ShadersModel setBudget() updated state off-MainActor without stale overwrite")
    }
    state.lock.lock()
    check(state.allOffMain, "ShadersModel ran all backend queries/mutations off @MainActor")
    state.lock.unlock()
}

// Run all tests
@main
struct StackAuditTestRunner {
    static func main() {
        testUnixSocketHTTP()
        testProcessWait()
        testShaderStoreBufferGrowthAndCoalescing()

        print("Swift stack-audit tests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
