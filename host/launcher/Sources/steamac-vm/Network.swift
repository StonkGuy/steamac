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
    private var childPid: pid_t = -1
    /// Write end of the guard's lifeline pipe (closing it also stops gvproxy).
    private var lifelineWriteFD: Int32 = -1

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
        # (async lists get stdin from /dev/null, so the lifeline is read via fd 3)
        ( while read -r _ <&3; do :; done; kill $p 2>/dev/null ) &
        lp=$!
        trap 'kill $lp 2>/dev/null; kill $p 2>/dev/null; wait $p; exit 0' TERM INT HUP
        wait $p
        """
        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else {
            throw OptionError("pipe: \(String(cString: strerror(errno)))")
        }
        _ = fcntl(pipeFDs[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(pipeFDs[1], F_SETFD, FD_CLOEXEC)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, pipeFDs[0], 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        var defaults = sigset_t(), noMask = sigset_t()
        sigfillset(&defaults); sigemptyset(&noMask)
        posix_spawnattr_setsigdefault(&attr, &defaults)
        posix_spawnattr_setsigmask(&attr, &noMask)
        posix_spawnattr_setpgroup(&attr, 0)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        let args = ["/bin/sh", "-c", guardScript, "gvproxy", binary,
            "-listen-vfkit", "unixgram://" + vfkitSocket,
            "-listen", "unix://" + apiSocket,
            "-ssh-port", String(sshPort == 0 ? -1 : sshPort),
            "-log-file", runDir + "/gvproxy.log",
            "-pid-file", runDir + "/gvproxy.pid",
        ]
        var cArgs = args.map { strdup($0) } + [nil]
        defer { for p in cArgs { free(p) } }

        var spawnedPid: pid_t = -1
        let rc = posix_spawn(&spawnedPid, "/bin/sh", &actions, &attr, &cArgs, environ)
        close(pipeFDs[0])
        guard rc == 0 else {
            close(pipeFDs[1])
            throw OptionError("posix_spawn gvproxy guard: \(String(cString: strerror(rc)))")
        }
        childPid = spawnedPid
        lifelineWriteFD = pipeFDs[1]

        do {
            try waitForVfkitSocket(pid: spawnedPid, sshPort: sshPort)
        } catch {
            stop()
            throw error
        }
        let pid = (try? String(contentsOfFile: runDir + "/gvproxy.pid", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
        log("network: gvproxy \(binary) pid \(pid), guest 192.168.127.2"
            + (sshPort == 0 ? "" : ", ssh -p \(sshPort) <user>@127.0.0.1") + ", API unix://\(apiSocket)")
    }

    private func waitForVfkitSocket(pid: pid_t, sshPort: Int) throws {
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ 10_000_000_000
        let kq = kqueue()
        let dirFD = Darwin.open(runDir, O_EVTONLY | O_CLOEXEC)
        defer {
            if dirFD >= 0 { close(dirFD) }
            if kq >= 0 { close(kq) }
        }
        var kqRegistered = false
        if kq >= 0 {
            _ = fcntl(kq, F_SETFD, FD_CLOEXEC)
            var changes: [kevent] = [
                kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC),
                       flags: UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT),
                       fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
            ]
            if dirFD >= 0 {
                changes.append(kevent(ident: UInt(dirFD), filter: Int16(EVFILT_VNODE),
                                      flags: UInt16(EV_ADD | EV_ENABLE | EV_CLEAR),
                                      fflags: UInt32(NOTE_WRITE | NOTE_EXTEND | NOTE_ATTRIB),
                                      data: 0, udata: nil))
            }
            let regCount = changes.count
            while regCount > 0 {
                let r = kevent(kq, &changes, Int32(regCount), nil, 0, nil)
                if r == 0 {
                    kqRegistered = true
                    break
                }
                if r < 0 && errno != EINTR { break }
            }
        }

        while !FileManager.default.fileExists(atPath: vfkitSocket) {
            var st: Int32 = 0
            let wr = waitpid(pid, &st, WNOHANG)
            if wr == pid {
                childPid = -1
                let tail = ((try? String(contentsOfFile: runDir + "/gvproxy.log", encoding: .utf8)) ?? "")
                    .split(separator: "\n").suffix(3).joined(separator: "\n  ")
                let status = (st & 0x7f) == 0 ? (st >> 8) & 0xff : 128 + (st & 0x7f)
                throw OptionError("gvproxy exited (status \(status))"
                    + (sshPort == 0 ? "" : " — is 127.0.0.1:\(sshPort) already in use? (--ssh-port)") + "\n  \(tail)")
            }
            let now = DispatchTime.now().uptimeNanoseconds
            guard deadlineNs > now else { throw OptionError("gvproxy did not create \(vfkitSocket)") }
            if kqRegistered && dirFD >= 0 {
                let remNs = deadlineNs - now
                var ts = timespec(tv_sec: Int(remNs / 1_000_000_000), tv_nsec: Int(remNs % 1_000_000_000))
                var ev = kevent()
                _ = kevent(kq, nil, 0, &ev, 1, &ts)
            } else {
                usleep(5_000)
            }
        }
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
    static func attach(to devices: KrunMmioDeviceManager, socket: String) throws {
        let fd = try connect(peer: socket, local: (socket as NSString).deletingLastPathComponent + "/vm-net-\(getpid()).sock")
        var mac = guestMAC
        // Virtio net checksum, IPv4 TCP segmentation and UDP fragmentation for gvproxy.
        let features: UInt32 = (1 << 0) | (1 << 1) | (1 << 7) | (1 << 10) | (1 << 11) | (1 << 14)
        let net = try withKrunString("eth0") { id in
            try krunHandle("krun_net_device_new_unixgram_fd") {
                krun_net_device_new_unixgram_fd(id, fd, &mac, features, 0, $0)
            }
        }
        krun_mmio_device_manager_add(devices, net)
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
        let pid = childPid
        childPid = -1
        let writeFD = lifelineWriteFD
        lifelineWriteFD = -1
        defer {
            if writeFD >= 0 { close(writeFD) }
        }
        guard pid > 0 else { return }
        var st: Int32 = 0
        if waitpid(pid, &st, WNOHANG) == pid { return }
        kill(pid, SIGTERM)   // guard forwards it to gvproxy and waits for it
        if !ProcessWait.waitForExit(pid: pid, timeout: 3) {
            kill(-pid, SIGKILL)
            kill(pid, SIGKILL)
        }
        while waitpid(pid, &st, 0) < 0 && errno == EINTR {}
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
        let fl = fcntl(fd, F_GETFL, 0)
        if fl >= 0 { _ = fcntl(fd, F_SETFL, fl | O_NONBLOCK) }

        let clamped: TimeInterval
        if timeout == .infinity {
            clamped = 3600.0
        } else if !timeout.isFinite || timeout < 0.001 {
            clamped = 0.001
        } else {
            clamped = min(timeout, 3600.0)
        }
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(clamped * 1_000_000_000)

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

        try connectSocket(fd: fd, addr: &addr, socketPath: socketPath, deadlineNs: deadlineNs)

        var header = "\(method) \(path) HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
        if let body {
            header += "Content-Type: \(contentType)\r\nContent-Length: \(body.count)\r\n"
        }
        header += "\r\n"
        var wire = Data(header.utf8)
        if let body { wire.append(body) }
        try writeAll(fd: fd, data: wire, deadlineNs: deadlineNs)

        return try readResponse(fd: fd, method: method, maxResponseBytes: maxResponseBytes, deadlineNs: deadlineNs)
    }

    private static func waitPoll(fd: Int32, events: Int16, deadlineNs: UInt64, context: String) throws -> Int16 {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard deadlineNs > now else {
                throw Error(description: "\(context): timed out")
            }
            let remMs = Int32(min(Int64(Int32.max), Int64((deadlineNs - now + 999_999) / 1_000_000)))
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let pr = Darwin.poll(&pfd, 1, remMs)
            if pr < 0 {
                let perr = errno
                if perr == EINTR { continue }
                throw Error(description: "\(context): \(String(cString: strerror(perr))) (errno \(perr))")
            }
            if pr == 0 {
                throw Error(description: "\(context): timed out")
            }
            return pfd.revents
        }
    }

    private static func isSocketConnected(fd: Int32) -> (connected: Bool, err: Int32) {
        var peer = sockaddr_un()
        var peerLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let gr = withUnsafeMutablePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getpeername(fd, $0, &peerLen)
            }
        }
        return gr == 0 ? (true, 0) : (false, errno)
    }

    private static func connectSocket(fd: Int32, addr: inout sockaddr_un, socketPath: String, deadlineNs: UInt64) throws {
        while true {
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if rc == 0 { return }
            let err = errno
            if err == EISCONN { return }
            if err == EINTR { continue }
            if err == EAGAIN || err == EWOULDBLOCK {
                let now = DispatchTime.now().uptimeNanoseconds
                guard deadlineNs > now else {
                    throw Error(description: "connect \(socketPath): timed out")
                }
                usleep(2_000)
                continue
            }
            guard err == EINPROGRESS || err == EALREADY else {
                throw Error(description: "connect \(socketPath): \(String(cString: strerror(err))) (errno \(err))")
            }

            let revents = try waitPoll(fd: fd, events: Int16(POLLOUT), deadlineNs: deadlineNs, context: "connect \(socketPath)")
            if (revents & Int16(POLLNVAL)) != 0 {
                throw Error(description: "connect \(socketPath): invalid socket descriptor")
            }
            var soErr: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) == 0 else {
                let gerr = errno
                throw Error(description: "connect \(socketPath): \(String(cString: strerror(gerr))) (errno \(gerr))")
            }
            if soErr != 0 && soErr != EISCONN {
                throw Error(description: "connect \(socketPath): \(String(cString: strerror(soErr))) (errno \(soErr))")
            }
            if (revents & Int16(POLLERR)) != 0 {
                throw Error(description: "connect \(socketPath): socket error")
            }
            let peer = isSocketConnected(fd: fd)
            if peer.connected { return }
            if peer.err == ENOTCONN { continue }
            throw Error(description: "connect \(socketPath): \(String(cString: strerror(peer.err))) (errno \(peer.err))")
        }
    }

    private static func writeAll(fd: Int32, data: Data, deadlineNs: UInt64) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, base + offset, raw.count - offset, 0)
                if n < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        _ = try waitPoll(fd: fd, events: Int16(POLLOUT), deadlineNs: deadlineNs, context: "send")
                        continue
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

    private static func readMore(
        fd: Int32,
        scratch: UnsafeMutablePointer<UInt8>,
        scratchCapacity: Int,
        into buffer: inout Data,
        totalWireBytes: inout Int,
        maxTotalBytes: Int,
        deadlineNs: UInt64
    ) throws -> Bool {
        while true {
            let n = Darwin.recv(fd, scratch, scratchCapacity, 0)
            if n < 0 {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK {
                    _ = try waitPoll(fd: fd, events: Int16(POLLIN), deadlineNs: deadlineNs, context: "recv")
                    continue
                }
                throw Error(description: "recv: \(String(cString: strerror(err)))")
            }
            if n == 0 { return false }
            guard n <= maxTotalBytes - totalWireBytes else {
                throw Error(description: "HTTP response exceeded \(maxTotalBytes) bytes")
            }
            totalWireBytes += n
            buffer.append(scratch, count: n)
            return true
        }
    }

    private static func readResponse(fd: Int32, method: String, maxResponseBytes: Int, deadlineNs: UInt64) throws -> Response {
        let limit = max(0, maxResponseBytes)
        let (addedTotal, overflow) = limit.addingReportingOverflow(16_384)
        let maxTotal = overflow ? Int.max : addedTotal
        let scratchCapacity = 16_384
        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: scratchCapacity)
        defer { scratch.deallocate() }

        let crlfcrlf = Data("\r\n\r\n".utf8)
        let crlf = Data("\r\n".utf8)
        var raw = Data()
        var totalWireBytes = 0
        var status = 0
        var lines: [String] = []

        while true {
            var headerRange: Range<Data.Index>?
            while true {
                if let found = raw.range(of: crlfcrlf) {
                    headerRange = found
                    break
                }
                if !(try readMore(fd: fd, scratch: scratch, scratchCapacity: scratchCapacity,
                                  into: &raw, totalWireBytes: &totalWireBytes, maxTotalBytes: maxTotal,
                                  deadlineNs: deadlineNs)) {
                    throw Error(description: "truncated HTTP response headers")
                }
            }
            let headerText = String(decoding: raw[..<headerRange!.lowerBound], as: UTF8.self)
            lines = headerText.components(separatedBy: "\r\n")
            guard let statusLine = lines.first else {
                throw Error(description: "missing HTTP status line")
            }
            let parts = statusLine.split(separator: " ", maxSplits: 2)
            guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), let parsed = Int(parts[1]) else {
                throw Error(description: "invalid HTTP status line: \(statusLine)")
            }
            raw.removeSubrange(..<headerRange!.upperBound)
            status = parsed
            if status >= 100 && status < 200 && status != 101 {
                continue
            }
            break
        }

        var contentLength: Int?
        var isChunked = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "transfer-encoding", val.lowercased().contains("chunked") {
                isChunked = true
            } else if name == "content-length" {
                guard let len = Int(val), len >= 0 else {
                    throw Error(description: "invalid HTTP Content-Length: \(val)")
                }
                if let prev = contentLength, prev != len {
                    throw Error(description: "conflicting HTTP Content-Length headers")
                }
                contentLength = len
            }
        }

        if method.uppercased() == "HEAD" || status == 204 || status == 304 || (status >= 100 && status < 200) {
            return Response(status: status, body: Data())
        }

        var bodyBuffer = raw
        if isChunked {
            var decoded = Data()
            while true {
                var lineRange: Range<Data.Index>?
                while true {
                    if let found = bodyBuffer.range(of: crlf) {
                        lineRange = found
                        break
                    }
                    if !(try readMore(fd: fd, scratch: scratch, scratchCapacity: scratchCapacity,
                                      into: &bodyBuffer, totalWireBytes: &totalWireBytes, maxTotalBytes: maxTotal,
                                      deadlineNs: deadlineNs)) {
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
                    while bodyBuffer.count < 2 {
                        if !(try readMore(fd: fd, scratch: scratch, scratchCapacity: scratchCapacity,
                                          into: &bodyBuffer, totalWireBytes: &totalWireBytes, maxTotalBytes: maxTotal,
                                          deadlineNs: deadlineNs)) {
                            throw Error(description: "truncated HTTP chunked trailer")
                        }
                    }
                    if bodyBuffer.starts(with: crlf) {
                        bodyBuffer.removeSubrange(..<bodyBuffer.index(bodyBuffer.startIndex, offsetBy: 2))
                    } else {
                        while bodyBuffer.range(of: crlfcrlf) == nil {
                            if !(try readMore(fd: fd, scratch: scratch, scratchCapacity: scratchCapacity,
                                              into: &bodyBuffer, totalWireBytes: &totalWireBytes, maxTotalBytes: maxTotal,
                                              deadlineNs: deadlineNs)) {
                                throw Error(description: "truncated HTTP chunked trailer")
                            }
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
                let (needed, overflow) = chunkSize.addingReportingOverflow(2)
                guard !overflow else { throw Error(description: "HTTP chunk size overflow") }
                while bodyBuffer.count < needed {
                    if !(try readMore(fd: fd, scratch: scratch, scratchCapacity: scratchCapacity,
                                      into: &bodyBuffer, totalWireBytes: &totalWireBytes, maxTotalBytes: maxTotal,
                                      deadlineNs: deadlineNs)) {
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
                if !(try readMore(fd: fd, scratch: scratch, scratchCapacity: scratchCapacity,
                                  into: &bodyBuffer, totalWireBytes: &totalWireBytes, maxTotalBytes: maxTotal,
                                  deadlineNs: deadlineNs)) {
                    throw Error(description: "truncated HTTP body (expected \(len) bytes, got \(bodyBuffer.count))")
                }
            }
            return Response(status: status, body: Data(bodyBuffer.prefix(len)))
        }

        guard bodyBuffer.count <= limit else {
            throw Error(description: "HTTP response exceeded \(limit) bytes")
        }
        while try readMore(fd: fd, scratch: scratch, scratchCapacity: scratchCapacity,
                           into: &bodyBuffer, totalWireBytes: &totalWireBytes, maxTotalBytes: maxTotal,
                           deadlineNs: deadlineNs) {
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
        let finiteTimeout: TimeInterval
        if timeout == .infinity {
            finiteTimeout = 86_400.0
        } else if timeout.isFinite {
            finiteTimeout = max(0, timeout)
        } else {
            finiteTimeout = 0
        }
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
        while true {
            let first = waitpid(pid, &st, WNOHANG)
            if first == pid { return st }
            if first == 0 { break }
            if errno == EINTR { continue }
            return nil
        }

        guard waitForExit(pid: pid, timeout: timeout) else {
            while true {
                let r = waitpid(pid, &st, WNOHANG)
                if r == pid { return st }
                if r < 0 && errno == EINTR { continue }
                return nil
            }
        }

        // waitForExit returned true for this direct child: waitpid(0) completes without polling.
        while true {
            let r = waitpid(pid, &st, 0)
            if r == pid { return st }
            if r < 0 && errno == EINTR { continue }
            return nil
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
