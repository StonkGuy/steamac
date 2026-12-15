import CKrun
import Darwin
import Foundation

/// gvproxy (containers/gvisor-tap-vsock) in vfkit unixgram mode backing virtio-net.
/// Guest MAC 5a:94:ef:e4:0c:ee is gvproxy's built-in static DHCP lease -> 192.168.127.2,
/// which is also the target of its -ssh-port forward (127.0.0.1:PORT -> guest :22).
/// Owned by the supervisor process (it outlives each VM process), restarted for every boot.
final class Gvproxy {
    static let guestMAC: [UInt8] = [0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xee]
    let runDir: String
    let vfkitSocket: String
    let apiSocket: String
    private var process: Process?
    /// Write end of the guard's lifeline pipe (closing it also stops gvproxy).
    private var lifeline: Pipe?

    init(runDir: String) {
        self.runDir = runDir
        vfkitSocket = runDir + "/net.sock"
        apiSocket = runDir + "/api.sock"
    }

    static func locate(explicit: String?) -> String? {
        if let explicit { return explicit }
        let exe = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let exeDir = exe.resolvingSymlinksInPath().deletingLastPathComponent().path
        let candidates = [
            exeDir + "/host/bin/gvproxy",
            "/opt/homebrew/opt/podman/libexec/podman/gvproxy",
            "/opt/homebrew/libexec/podman/gvproxy",
            "/opt/homebrew/bin/gvproxy",
            "/usr/local/bin/gvproxy",
        ] + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/gvproxy" }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func start(binary: String, sshPort: Int) throws {
        try? FileManager.default.removeItem(atPath: vfkitSocket)
        try? FileManager.default.removeItem(atPath: apiSocket)
        // gvproxy runs under a tiny /bin/sh guard holding the read end of a pipe whose only writer
        // is this process: if the launcher dies in any way (even SIGKILL), the guard sees EOF and
        // kills gvproxy, so its ssh port is never left bound by an orphan. SIGTERM (stop()) is
        // forwarded and waited for.
        let guardScript = """
        exec 3<&0
        "$@" </dev/null >/dev/null 2>&1 3<&- &
        p=$!
        trap 'kill $p 2>/dev/null; wait $p; exit 0' TERM INT HUP
        # (async lists get stdin from /dev/null, so the lifeline is read via fd 3)
        ( while read -r _ <&3; do :; done; kill $p 2>/dev/null ) &
        wait $p
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", guardScript, "gvproxy", binary,
            "-listen-vfkit", "unixgram://" + vfkitSocket,
            "-listen", "unix://" + apiSocket,
            "-ssh-port", String(sshPort == 0 ? -1 : sshPort),
            "-log-file", runDir + "/gvproxy.log",
            "-pid-file", runDir + "/gvproxy.pid",
        ]
        let lifeline = Pipe()
        _ = fcntl(lifeline.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        p.standardInput = lifeline
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        try? lifeline.fileHandleForReading.close()
        process = p
        self.lifeline = lifeline
        // Wait for the vfkit socket (libkrun connects to it when the net device is created).
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: vfkitSocket) {
            guard p.isRunning else {
                // The run dir is removed on exit, so surface gvproxy's own error now.
                let tail = ((try? String(contentsOfFile: runDir + "/gvproxy.log", encoding: .utf8)) ?? "")
                    .split(separator: "\n").suffix(3).joined(separator: "\n  ")
                throw OptionError("gvproxy exited (status \(p.terminationStatus))"
                    + (sshPort == 0 ? "" : " — is 127.0.0.1:\(sshPort) already in use? (--ssh-port)") + "\n  \(tail)")
            }
            guard Date() < deadline else { throw OptionError("gvproxy did not create \(vfkitSocket)") }
            usleep(20_000)
        }
        let pid = (try? String(contentsOfFile: runDir + "/gvproxy.pid", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
        log("network: gvproxy \(binary) pid \(pid), guest 192.168.127.2"
            + (sshPort == 0 ? "" : ", ssh -p \(sshPort) <user>@127.0.0.1") + ", API unix://\(apiSocket)")
    }

    /// gvproxy's HTTP control API over `AF_UNIX` (`UnixSocketHTTP`), without spawning subprocesses.
    func forward(protocol transport: String, local: String, remote: String?) throws {
        var request = ["protocol": transport, "local": local]
        if let remote { request["remote"] = remote }
        let body = try JSONSerialization.data(withJSONObject: request)
        let path = "/services/forwarder/" + (remote == nil ? "unexpose" : "expose")
        let response: UnixSocketHTTP.Response
        do {
            response = try UnixSocketHTTP.request(socket: apiSocket, method: "POST", path: path, body: body, timeout: 3)
        } catch {
            throw OptionError("gvproxy \(transport) \(local): \(error)")
        }
        guard (200..<300).contains(response.status) else {
            let detail = String(decoding: response.body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw OptionError("gvproxy \(transport) \(local): " + (detail.isEmpty ? "HTTP \(response.status)" : detail))
        }
    }

    /// Read-only, on-demand report probe: distinguish lost forwards/API from an idle Steam.
    static func forwardingDiagnostics(runDir: String) -> String {
        do {
            let response = try UnixSocketHTTP.request(
                socket: runDir + "/api.sock",
                method: "GET",
                path: "/services/forwarder/all",
                timeout: 2,
                maxResponseBytes: 64 << 10
            )
            let text = String(decoding: response.body.prefix(64 << 10), as: UTF8.self)
            return "gvproxy forward API status: \(response.status)\n" + text + "\n"
        } catch {
            return "gvproxy forward API unavailable: \(error)\n"
        }
    }

    /// The VM's end of gvproxy's vfkit socket cannot be created: the volume holding the run
    /// directory is full. An expected host condition, refused before the VM starts (STEAMAC-82:
    /// libkrun's own bind failed with ENOSPC at virtio-net activation and panicked).
    struct NoSpace: LocalizedError, CustomStringConvertible {
        let path: String
        var description: String {
            "Cannot create the VM's network socket \(path): no space left on the Mac's startup disk. Free some space on the startup disk, then start FX Steam Launcher again."
        }
        var errorDescription: String? {
            String(localized: "Cannot create the VM's network socket \(path): no space left on the Mac's startup disk. Free some space on the startup disk, then start FX Steam Launcher again.")
        }
    }

    /// libkrun's frame and receive buffer sizes for unixgram backends (devices/src/virtio/net/
    /// unixgram.rs on macOS: SO_SNDBUF is the maximum frame, MAX_BUFFER_SIZE - VNET_HDR_LEN).
    static let socketSendBuffer: Int32 = 65562 - 12
    static let socketReceiveBuffer: Int32 = 7 * 1024 * 1024

    /// Connects the VM's end before the VM starts and hands libkrun the descriptor: libkrun would
    /// otherwise bind and connect only when the guest activates virtio-net, and turn any failure
    /// there (no space for the socket, gvproxy gone) into a Rust panic (STEAMAC-82). The local
    /// socket lives next to gvproxy's, in the run directory removed on exit.
    static func attach(ctx: UInt32, socket: String) throws {
        let fd = try connect(peer: socket, local: (socket as NSString).deletingLastPathComponent + "/vm-net-\(getpid()).sock")
        var mac = Gvproxy.guestMAC
        // libkrun owns the descriptor from here (it closes it with the device).
        let r = krun_add_net_unixgram(ctx, nil, fd, &mac, STEAMAC_COMPAT_NET_FEATURES, 0)
        if r < 0 {
            close(fd)
            throw KrunError(call: "krun_add_net_unixgram", code: r)
        }
    }

    /// A unixgram socket bound at `local`, connected to gvproxy's vfkit socket `peer`, after the
    /// vfkit handshake, with libkrun's buffer sizes.
    static func connect(peer: String, local: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw OptionError("network: socket: \(String(cString: strerror(errno)))") }
        var ok = false
        defer { if !ok { close(fd) } }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        func address(_ path: String) throws -> sockaddr_un {
            var a = sockaddr_un()
            a.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            guard bytes.count < MemoryLayout.size(ofValue: a.sun_path) else { throw OptionError("network: socket path too long: \(path)") }
            withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: bytes) }
            a.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            return a
        }
        var localAddress = try address(local)
        unlink(local)
        let bound = withUnsafePointer(to: &localAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else {
            let error = errno
            if error == ENOSPC { throw NoSpace(path: local) }
            throw OptionError("network: bind \(local): \(String(cString: strerror(error)))")
        }
        var peerAddress = try address(peer)
        let connected = withUnsafePointer(to: &peerAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            let error = errno
            // gvproxy created the socket and has since exited or removed it: its log says why.
            let tail = ((try? String(contentsOfFile: (peer as NSString).deletingLastPathComponent + "/gvproxy.log", encoding: .utf8)) ?? "")
                .split(separator: "\n").suffix(5).joined(separator: "\n  ")
            throw OptionError("network: connect to gvproxy \(peer): \(String(cString: strerror(error)))"
                + (tail.isEmpty ? " (no gvproxy log)" : "; gvproxy log:\n  \(tail)"))
        }
        let magic: [UInt8] = Array("VFKT".utf8)
        guard Darwin.send(fd, magic, magic.count, 0) == magic.count else {
            throw OptionError("network: vfkit handshake with \(peer): \(String(cString: strerror(errno)))")
        }
        var send = socketSendBuffer, receive = socketReceiveBuffer
        if setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &send, socklen_t(MemoryLayout<Int32>.size)) != 0
            || setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receive, socklen_t(MemoryLayout<Int32>.size)) != 0 {
            log("network: socket buffer sizes not applied: \(String(cString: strerror(errno)))")
        }
        ok = true
        return fd
    }

    /// Stop gvproxy and wait until it is gone (its ssh port is free again afterwards).
    func stop() {
        guard let p = process else { return }
        process = nil
        defer {
            try? lifeline?.fileHandleForWriting.close()
            lifeline = nil
        }
        guard p.isRunning else { return }
        kill(p.processIdentifier, SIGTERM)   // guard forwards it to gvproxy and waits for it
        if !ProcessWait.waitForExit(pid: p.processIdentifier, timeout: 3) && p.isRunning {
            kill(p.processIdentifier, SIGKILL)
        }
        p.waitUntilExit()
    }
}

/// Pure-Swift HTTP/1.1 client over an `AF_UNIX` stream socket (replaces `/usr/bin/curl` spawns).
enum UnixSocketHTTP {
    struct Response: Equatable {
        let status: Int
        let body: Data
    }

    struct Error: LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
    }

    static func request(
        socket socketPath: String,
        method: String,
        path: String,
        body: Data? = nil,
        contentType: String = "application/json",
        timeout: TimeInterval = 3,
        maxResponseBytes: Int = 256 << 10
    ) throws -> Response {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw Error(description: "socket: \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        let finiteTimeout = timeout.isFinite ? timeout : 3.0
        let clamped = min(max(0.001, finiteTimeout), 3600.0)
        let whole = floor(clamped)
        var sec = Int(whole)
        var usec = Int32(((clamped - whole) * 1_000_000).rounded())
        if usec >= 1_000_000 {
            sec += 1
            usec -= 1_000_000
        }
        var tv = timeval(tv_sec: sec, tv_usec: usec)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            throw Error(description: "socket path too long: \(socketPath)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: pathBytes)
            buf[pathBytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        try connectSocket(fd: fd, addr: &addr, socketPath: socketPath, timeout: clamped)

        var header = "\(method) \(path) HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
        if let body {
            header += "Content-Type: \(contentType)\r\nContent-Length: \(body.count)\r\n"
        }
        header += "\r\n"
        var wire = Data(header.utf8)
        if let body { wire.append(body) }
        try writeAll(fd: fd, data: wire)

        return try readResponse(fd: fd, maxResponseBytes: maxResponseBytes)
    }

    private static func connectSocket(fd: Int32, addr: inout sockaddr_un, socketPath: String, timeout: TimeInterval) throws {
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc == 0 { return }
        let err = errno
        guard err == EINTR else {
            throw Error(description: "connect \(socketPath): \(String(cString: strerror(err))) (errno \(err))")
        }

        // An interrupted connect(2) may continue asynchronously; wait for POLLOUT and inspect SO_ERROR.
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(timeout * 1_000_000_000)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard deadlineNs > now else {
                throw Error(description: "connect \(socketPath): timed out")
            }
            let remMs = Int32(min(Int64(Int32.max), Int64((deadlineNs - now + 999_999) / 1_000_000)))
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let pr = Darwin.poll(&pfd, 1, remMs)
            if pr < 0 {
                let perr = errno
                if perr == EINTR { continue }
                throw Error(description: "connect \(socketPath): \(String(cString: strerror(perr))) (errno \(perr))")
            }
            if pr == 0 {
                throw Error(description: "connect \(socketPath): timed out")
            }
            var soErr: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) == 0 else {
                let gerr = errno
                throw Error(description: "connect \(socketPath): \(String(cString: strerror(gerr))) (errno \(gerr))")
            }
            if soErr == 0 || soErr == EISCONN { return }
            throw Error(description: "connect \(socketPath): \(String(cString: strerror(soErr))) (errno \(soErr))")
        }
    }

    private static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, base + offset, raw.count - offset, 0)
                if n < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        throw Error(description: "send timed out")
                    }
                    throw Error(description: "send: \(String(cString: strerror(err)))")
                }
                if n == 0 {
                    throw Error(description: "send: peer closed connection")
                }
                offset += n
            }
        }
    }

    private static func readMore(fd: Int32, into buffer: inout Data, maxTotalBytes: Int) throws -> Bool {
        var tmp = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.recv(fd, &tmp, tmp.count, 0)
            if n < 0 {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK {
                    throw Error(description: "recv timed out")
                }
                throw Error(description: "recv: \(String(cString: strerror(err)))")
            }
            if n == 0 { return false }
            guard buffer.count + n <= maxTotalBytes else {
                throw Error(description: "HTTP response exceeded \(maxTotalBytes) bytes")
            }
            buffer.append(tmp, count: n)
            return true
        }
    }

    private static func readResponse(fd: Int32, maxResponseBytes: Int) throws -> Response {
        let limit = max(0, maxResponseBytes)
        let maxTotal = limit + 16_384
        let crlfcrlf = Data("\r\n\r\n".utf8)
        var raw = Data()
        var headerRange: Range<Data.Index>?
        while true {
            if let found = raw.range(of: crlfcrlf) {
                headerRange = found
                break
            }
            if !(try readMore(fd: fd, into: &raw, maxTotalBytes: maxTotal)) {
                throw Error(description: "truncated HTTP response headers")
            }
        }
        let headerText = String(decoding: raw[..<headerRange!.lowerBound], as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw Error(description: "missing HTTP status line")
        }
        let parts = statusLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), let status = Int(parts[1]) else {
            throw Error(description: "invalid HTTP status line: \(statusLine)")
        }

        var contentLength: Int?
        var isChunked = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "transfer-encoding", val.lowercased().contains("chunked") {
                isChunked = true
            } else if name == "content-length", let len = Int(val), len >= 0 {
                contentLength = len
            }
        }

        var bodyBuffer = Data()
        bodyBuffer.append(raw[headerRange!.upperBound...])

        if isChunked {
            let crlf = Data("\r\n".utf8)
            var decoded = Data()
            while true {
                var lineRange: Range<Data.Index>?
                while true {
                    if let found = bodyBuffer.range(of: crlf) {
                        lineRange = found
                        break
                    }
                    if !(try readMore(fd: fd, into: &bodyBuffer, maxTotalBytes: maxTotal)) {
                        throw Error(description: "truncated HTTP chunked header")
                    }
                }
                let sizeLine = String(decoding: bodyBuffer[..<lineRange!.lowerBound], as: UTF8.self)
                let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
                guard let chunkSize = Int(hexPart.trimmingCharacters(in: .whitespaces), radix: 16), chunkSize >= 0 else {
                    throw Error(description: "invalid HTTP chunk size: \(sizeLine)")
                }
                bodyBuffer.removeSubrange(..<lineRange!.upperBound)
                if chunkSize == 0 {
                    // Consume trailing CRLF (or optional trailer headers + CRLF) cleanly.
                    while bodyBuffer.count < 2 {
                        if !(try readMore(fd: fd, into: &bodyBuffer, maxTotalBytes: maxTotal)) { break }
                    }
                    if bodyBuffer.starts(with: crlf) {
                        bodyBuffer.removeSubrange(..<bodyBuffer.index(bodyBuffer.startIndex, offsetBy: 2))
                    } else if !bodyBuffer.isEmpty {
                        while bodyBuffer.range(of: crlfcrlf) == nil {
                            if !(try readMore(fd: fd, into: &bodyBuffer, maxTotalBytes: maxTotal)) { break }
                        }
                        if let trailerEnd = bodyBuffer.range(of: crlfcrlf)?.upperBound {
                            bodyBuffer.removeSubrange(..<trailerEnd)
                        }
                    }
                    break
                }
                guard chunkSize <= limit - decoded.count else {
                    throw Error(description: "HTTP response exceeded \(limit) bytes")
                }
                let needed = chunkSize + 2
                while bodyBuffer.count < needed {
                    if !(try readMore(fd: fd, into: &bodyBuffer, maxTotalBytes: maxTotal)) {
                        throw Error(description: "truncated HTTP chunked body")
                    }
                }
                let payloadEnd = bodyBuffer.index(bodyBuffer.startIndex, offsetBy: chunkSize)
                let crIndex = payloadEnd
                let lfIndex = bodyBuffer.index(after: crIndex)
                guard bodyBuffer[crIndex] == 0x0d, bodyBuffer[lfIndex] == 0x0a else {
                    throw Error(description: "malformed HTTP chunk terminator")
                }
                decoded.append(bodyBuffer[..<payloadEnd])
                bodyBuffer.removeSubrange(..<bodyBuffer.index(after: lfIndex))
            }
            return Response(status: status, body: decoded)
        }

        if let len = contentLength {
            guard len <= limit else {
                throw Error(description: "HTTP Content-Length \(len) exceeded \(limit) bytes")
            }
            while bodyBuffer.count < len {
                if !(try readMore(fd: fd, into: &bodyBuffer, maxTotalBytes: maxTotal)) {
                    throw Error(description: "truncated HTTP body (expected \(len) bytes, got \(bodyBuffer.count))")
                }
            }
            return Response(status: status, body: Data(bodyBuffer.prefix(len)))
        }

        if status == 204 || status == 304 {
            return Response(status: status, body: Data())
        }
        guard bodyBuffer.count <= limit else {
            throw Error(description: "HTTP response exceeded \(limit) bytes")
        }
        while try readMore(fd: fd, into: &bodyBuffer, maxTotalBytes: maxTotal) {
            if bodyBuffer.count > limit {
                throw Error(description: "HTTP response exceeded \(limit) bytes")
            }
        }
        return Response(status: status, body: bodyBuffer)
    }
}

/// Event-driven child exit waiting via Darwin `kqueue` (`EVFILT_PROC` / `NOTE_EXIT`),
/// with `ESRCH` / `waitpid` fallback when the child has already exited before registration.
enum ProcessWait {
    /// Waits up to `timeout` seconds for `pid` to exit without polling or reaping it.
    /// Returns `true` if the process exited (including if already gone / `ESRCH`), `false` on timeout.
    static func waitForExit(pid: pid_t, timeout: TimeInterval) -> Bool {
        guard pid > 0 else { return true }
        let finiteTimeout = timeout.isFinite ? max(0, timeout) : 0
        let timeoutNs = UInt64(min(finiteTimeout, 86_400.0) * 1_000_000_000)
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ timeoutNs

        let kq = kqueue()
        guard kq >= 0 else {
            return fallbackPollExit(pid: pid, deadlineNs: deadlineNs)
        }
        defer { close(kq) }
        _ = fcntl(kq, F_SETFD, FD_CLOEXEC)

        var change = kevent(
            ident: UInt(pid),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: nil
        )
        while true {
            let reg = kevent(kq, &change, 1, nil, 0, nil)
            if reg == 0 { break }
            let err = errno
            if err == EINTR { continue }
            if err == ESRCH { return true }
            return fallbackPollExit(pid: pid, deadlineNs: deadlineNs)
        }

        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            let remNs = deadlineNs > now ? deadlineNs - now : 0
            var ts = timespec(tv_sec: Int(remNs / 1_000_000_000), tv_nsec: Int(remNs % 1_000_000_000))
            var event = kevent()
            let n = kevent(kq, nil, 0, &event, 1, &ts)
            if n < 0 {
                if errno == EINTR { continue }
                return fallbackPollExit(pid: pid, deadlineNs: deadlineNs)
            }
            if n == 0 {
                return false
            }
            if (event.flags & UInt16(EV_ERROR)) != 0 {
                return event.data == Int(ESRCH) || fallbackPollExit(pid: pid, deadlineNs: deadlineNs)
            }
            if (event.fflags & UInt32(NOTE_EXIT)) != 0 {
                return true
            }
        }
    }

    /// Waits up to `timeout` seconds for direct child `pid` to exit and reaps it with `waitpid`.
    /// Returns raw wait status (`st` from `waitpid`), or `nil` on timeout / if not a child (`ECHILD`).
    static func waitAndReap(pid: pid_t, timeout: TimeInterval) -> Int32? {
        guard pid > 0 else { return nil }
        var st: Int32 = 0
        let first = waitpid(pid, &st, WNOHANG)
        if first == pid { return st }
        if first < 0 && errno != EINTR { return nil }

        guard waitForExit(pid: pid, timeout: timeout) else {
            return waitpid(pid, &st, WNOHANG) == pid ? st : nil
        }

        // NOTE_EXIT can fire slightly before XNU transitions the task to SZOMB for waitpid(WNOHANG).
        let reapDeadlineNs = DispatchTime.now().uptimeNanoseconds &+ 200_000_000
        while true {
            let r = waitpid(pid, &st, WNOHANG)
            if r == pid { return st }
            if r < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if DispatchTime.now().uptimeNanoseconds >= reapDeadlineNs {
                return nil
            }
            usleep(1_000)
        }
    }

    private static func fallbackPollExit(pid: pid_t, deadlineNs: UInt64) -> Bool {
        while true {
            var info = siginfo_t()
            if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == pid {
                return true
            }
            if kill(pid, 0) != 0 && errno == ESRCH { return true }
            if DispatchTime.now().uptimeNanoseconds >= deadlineNs { return false }
            usleep(10_000)
        }
    }
}
