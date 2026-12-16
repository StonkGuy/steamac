import CoreMedia
import CoreVideo
import Darwin
import Foundation
import VideoToolbox

/// Hardware encoding, the GameStream packet format, and its authenticated UDP endpoint.
final class StreamVideoStream {
    private let config: StreamVideoConfig
    private let capture: StreamCapture
    private let encoder: StreamVideoEncoder
    private let encodeQueue = DispatchQueue(label: "steamac.stream.video.encode", qos: .userInteractive)
    private let sendQueue = DispatchQueue(label: "steamac.stream.video.send", qos: .userInteractive)
    private let stateLock = NSLock()
    private let stopLock = NSLock()
    private let packetizer = StreamVideoPacketizer()
    private var source: DispatchSourceRead?
    private var socketClosed: DispatchGroup?
    private var fd: Int32 = -1
    private var peer = sockaddr_storage()
    private var peerLength: socklen_t = 0
    private var expected = Data()
    private var pingPayload = Data()
    private var _running = false
    private var forceKeyFrame = true
    private var frameIndex: UInt32 = 1
    private var firstFrameTime: CMTime?
    private var lastSendErrorLog: UInt64?
    private var receiveBuffer = [UInt8](repeating: 0, count: 256)
    var onError: ((String) -> Void)?

    private var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _running
    }

    init(config: StreamVideoConfig, capture: StreamCapture) throws {
        self.config = config
        self.capture = capture
        encoder = try StreamVideoEncoder(config: config)
        encoder.sampleOutput = { [weak self] result in
            self?.sendQueue.async { [weak self] in self?.encodedSample(result) }
        }
        encoder.onForcedFrameDropped = { [weak self] in self?.requestKeyFrame() }
    }

    deinit {
        stateLock.lock()
        _running = false
        stateLock.unlock()
        if fd >= 0 {
            source?.cancel()
            if Thread.isMainThread { capture.stop() }
            else { DispatchQueue.main.async { [capture] in capture.stop() } }
        }
    }

    func start(clientAddress: String, pingPayload: Data) throws {
        try sendQueue.sync {
            guard !isRunning else { return }
            guard pingPayload.count == 16 else { throw StreamError("Invalid video ping payload") }
            guard let normalized = StreamPeerAddress.normalized(clientAddress) else {
                throw StreamError("Invalid video client address")
            }
            expected = normalized
            let family = normalized.count == 4 ? AF_INET : AF_INET6
            let socketFD = socket(family, SOCK_DGRAM, IPPROTO_UDP)
            guard socketFD >= 0 else { throw StreamError("Video socket: \(String(cString: strerror(errno)))") }
            var local = sockaddr_storage()
            local.ss_family = sa_family_t(family)
            let length: socklen_t
            if family == AF_INET6 {
                length = socklen_t(MemoryLayout<sockaddr_in6>.size)
                withUnsafeMutablePointer(to: &local) {
                    $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                        $0.pointee.sin6_len = UInt8(length)
                        $0.pointee.sin6_port = StreamPorts.video.bigEndian
                    }
                }
            } else {
                length = socklen_t(MemoryLayout<sockaddr_in>.size)
                withUnsafeMutablePointer(to: &local) {
                    $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                        $0.pointee.sin_len = UInt8(length)
                        $0.pointee.sin_port = StreamPorts.video.bigEndian
                    }
                }
            }
            let bound = withUnsafePointer(to: &local) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socketFD, $0, length) }
            }
            guard bound == 0, fcntl(socketFD, F_SETFL, O_NONBLOCK) == 0 else {
                let message = String(cString: strerror(errno)); close(socketFD)
                throw StreamError("Bind video UDP \(StreamPorts.video): \(message)")
            }
            // AF41 marks interactive video without competing with the audio voice class.
            var tos: Int32 = 34 << 2
            _ = setsockopt(socketFD, family == AF_INET6 ? IPPROTO_IPV6 : IPPROTO_IP,
                           family == AF_INET6 ? IPV6_TCLASS : IP_TOS, &tos, socklen_t(MemoryLayout.size(ofValue: tos)))
            var sendBuffer: Int32 = 1 << 20
            _ = setsockopt(socketFD, SOL_SOCKET, SO_SNDBUF, &sendBuffer, socklen_t(MemoryLayout.size(ofValue: sendBuffer)))
            fd = socketFD
            self.pingPayload = pingPayload
            stateLock.lock()
            _running = true
            stateLock.unlock()
            let source = DispatchSource.makeReadSource(fileDescriptor: socketFD, queue: sendQueue)
            source.setEventHandler { [weak self] in self?.receivePing() }
            let closed = DispatchGroup()
            closed.enter()
            source.setCancelHandler { close(socketFD); closed.leave() }
            socketClosed = closed
            self.source = source
            source.resume()
        }
        encodeQueue.sync { forceKeyFrame = true }
    }

    func requestKeyFrame() {
        encodeQueue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.forceKeyFrame = true
            DispatchQueue.main.async { [weak self] in self?.capture.refresh() }
        }
    }

    func invalidateReferenceFrames(first: Int64, last: Int64) { requestKeyFrame() }

    func stop() {
        stopLock.lock()
        defer { stopLock.unlock() }
        stateLock.lock()
        _running = false
        stateLock.unlock()
        let closed: DispatchGroup? = sendQueue.sync {
            source?.cancel(); source = nil
            fd = -1; peerLength = 0
            let closed = socketClosed
            socketClosed = nil
            return closed
        }
        encodeQueue.sync {
            forceKeyFrame = true
            encoder.stop()
        }
        // The cancel handler owns close; wait outside its queue so /resume can rebind immediately.
        closed?.wait()
        if Thread.isMainThread { capture.stop() }
        else { DispatchQueue.main.async { [capture] in capture.stop() } }
    }

    private func receivePing() {
        while isRunning {
            var address = sockaddr_storage(), length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &receiveBuffer, receiveBuffer.count, 0, $0, &length) }
            }
            guard count >= 0 else { return }
            guard Self.sameAddress(address, expected),
                  count == 20 && receiveBuffer.prefix(16).elementsEqual(pingPayload) else { continue }
            let first = peerLength == 0
            peer = address; peerLength = length
            if first {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isRunning else { return }
                    self.capture.start(width: self.config.width, height: self.config.height, fps: self.config.fps,
                                       nv12: (self.config.fullRange, self.config.colorspace)) { [weak self] buffer, time in
                        self?.encodeQueue.async { [weak self] in
                            guard let self, self.isRunning else { return }
                            let key = self.forceKeyFrame; self.forceKeyFrame = false
                            do { try self.encoder.encode(buffer, time: time, keyFrame: key) }
                            catch { self.fail(String(describing: error)) }
                        }
                    }
                }
            }
        }
    }

    private static func sameAddress(_ address: sockaddr_storage, _ expected: Data) -> Bool {
        var address = address
        var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let length = socklen_t(address.ss_family == AF_INET6 ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, length, &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST)
            }
        }
        return result == 0 && StreamPeerAddress.normalized(String(cString: text)) == expected
    }

    private static func timestamp(_ time: CMTime, since origin: CMTime) -> UInt32 {
        let relative = CMTimeConvertScale(CMTimeSubtract(time, origin), timescale: 90_000, method: .default)
        return UInt32(truncatingIfNeeded: max(0, relative.value))
    }

    private struct DarwinMsgHdrX {
        var msg_name: UnsafeMutableRawPointer?
        var msg_namelen: socklen_t
        var msg_iov: UnsafeMutablePointer<iovec>?
        var msg_iovlen: Int32
        var msg_control: UnsafeMutableRawPointer?
        var msg_controllen: socklen_t
        var msg_flags: Int32
        var msg_datalen: Int
    }
    private typealias SendMsgXFn = @convention(c) (Int32, UnsafeRawPointer, UInt32, Int32) -> Int
    private static let sendMsgX: SendMsgXFn? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "sendmsg_x").map {
        unsafeBitCast($0, to: SendMsgXFn.self)
    }

    private static func sendBatchUDP(fd: Int32, block: StreamVideoPacketizer.Block, range: Range<Int>,
                                     peer: inout sockaddr_storage, peerLength: socklen_t,
                                     shouldContinue: () -> Bool) throws -> Int32 {
        guard fd >= 0 else {
            throw StreamError("Video socket unavailable: \(String(cString: strerror(EBADF)))")
        }
        var index = range.lowerBound
        let end = range.upperBound
        if let sendMsgX, end - index > 1 {
            let maxBatch = 16
            while index < end, shouldContinue() {
                let batchCount = min(maxBatch, end - index)
                if batchCount == 1 { break }
                let sentCount: Int = withUnsafeTemporaryAllocation(of: iovec.self, capacity: batchCount) { iovs in
                    withUnsafeTemporaryAllocation(of: DarwinMsgHdrX.self, capacity: batchCount) { msgs in
                        withUnsafeMutablePointer(to: &peer) { peerPtr in
                            let peerRaw = UnsafeMutableRawPointer(peerPtr)
                            for i in 0..<batchCount {
                                iovs[i] = iovec(iov_base: UnsafeMutableRawPointer(block.pointer(index + i)),
                                                iov_len: block.size)
                                msgs[i] = DarwinMsgHdrX(msg_name: peerRaw, msg_namelen: peerLength,
                                                        msg_iov: iovs.baseAddress!.advanced(by: i), msg_iovlen: 1,
                                                        msg_control: nil, msg_controllen: 0, msg_flags: 0, msg_datalen: 0)
                            }
                            return sendMsgX(fd, msgs.baseAddress!, UInt32(batchCount), 0)
                        }
                    }
                }
                if sentCount == batchCount {
                    index += sentCount
                    continue
                }
                if sentCount > 0 {
                    index += sentCount
                    continue
                }
                if sentCount < 0 {
                    let err = errno
                    if err == EBADF || err == ENOTSOCK {
                        throw StreamError("Video socket unavailable: \(String(cString: strerror(err)))")
                    }
                }
                // Fall through to individual POLLOUT-aware sendUDP for EAGAIN/ENOBUFS/ENOSYS/other.
                break
            }
        }
        var lastError: Int32 = 0
        while index < end, shouldContinue() {
            let err = try sendUDP(fd: fd, data: block.pointer(index), count: block.size,
                                  peer: &peer, peerLength: peerLength, shouldContinue: shouldContinue)
            if err != 0 { lastError = err }
            index += 1
        }
        return lastError
    }

    private static func sendUDP(fd: Int32, data: UnsafePointer<UInt8>, count: Int,
                                peer: inout sockaddr_storage, peerLength: socklen_t,
                                shouldContinue: () -> Bool) throws -> Int32 {
        var sent = withUnsafePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, data, count, 0, $0, peerLength) }
        }
        if sent >= 0 { return 0 }
        var error = errno
        if error == EBADF || error == ENOTSOCK {
            throw StreamError("Video socket unavailable: \(String(cString: strerror(error)))")
        }
        if error == EAGAIN || error == EWOULDBLOCK || error == ENOBUFS {
            let deadline = DispatchTime.now().uptimeNanoseconds + 1_000_000
            var attempts = 0
            while attempts < 2, shouldContinue() {
                attempts += 1
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ready = Darwin.poll(&pfd, 1, 1)
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if ready == 0 { break }
                if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 { break }
                sent = withUnsafePointer(to: &peer) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, data, count, 0, $0, peerLength) }
                }
                if sent >= 0 { return 0 }
                error = errno
                if error == EBADF || error == ENOTSOCK {
                    throw StreamError("Video socket unavailable: \(String(cString: strerror(error)))")
                }
                if error != EAGAIN && error != EWOULDBLOCK && error != ENOBUFS { break }
                if DispatchTime.now().uptimeNanoseconds >= deadline { break }
                if error == ENOBUFS { usleep(250) }
            }
        }
        return error
    }

    private static let annexBStartCode: [UInt8] = [0, 0, 0, 1]

    private func encodedSample(_ result: Result<StreamVideoEncoder.EncodedSample, Error>) {
        guard isRunning, peerLength > 0 else { return }
        do {
            let encoded = try result.get()
            if firstFrameTime == nil { firstFrameTime = encoded.time }
            let timestamp = Self.timestamp(encoded.time, since: firstFrameTime!)
            guard let format = CMSampleBufferGetFormatDescription(encoded.sample),
                  let dataBuffer = CMSampleBufferGetDataBuffer(encoded.sample) else {
                throw StreamError("Encoder returned no bitstream")
            }
            var parameterCount = 0, lengthBytes: Int32 = 0
            if config.codec == .h264 {
                try StreamVideoEncoder.check(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0,
                    parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &parameterCount,
                    nalUnitHeaderLengthOut: &lengthBytes), "read H264 format")
            } else {
                try StreamVideoEncoder.check(CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0,
                    parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &parameterCount,
                    nalUnitHeaderLengthOut: &lengthBytes), "read HEVC format")
            }
            guard (1...4).contains(Int(lengthBytes)) else { throw StreamError("Invalid NAL length prefix") }

            var slices: [(UnsafePointer<UInt8>, Int)] = []
            var totalBytes = 0
            let nalHeaderLen = Int(lengthBytes)
            let total = CMBlockBufferGetDataLength(dataBuffer)
            var contiguous: CMBlockBuffer?
            var blockPtr: UnsafePointer<UInt8>?
            if total > 0 {
                var lengthAtOffset = 0
                var rawBytes: UnsafeMutablePointer<Int8>?
                let directStatus = CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset,
                                                               totalLengthOut: nil, dataPointerOut: &rawBytes)
                if directStatus != kCMBlockBufferNoErr || lengthAtOffset < total || rawBytes == nil {
                    try StreamVideoEncoder.check(CMBlockBufferCreateContiguous(allocator: kCFAllocatorDefault,
                        sourceBuffer: dataBuffer, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                        offsetToData: 0, dataLength: 0, flags: 0, blockBufferOut: &contiguous), "read encoded sample")
                    try StreamVideoEncoder.check(CMBlockBufferGetDataPointer(contiguous!, atOffset: 0,
                        lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: nil, dataPointerOut: &rawBytes), "read NAL bytes")
                }
                guard let rawBytes, lengthAtOffset >= total else { throw StreamError("Truncated NAL block") }
                blockPtr = UnsafeRawPointer(rawBytes).assumingMemoryBound(to: UInt8.self)
            }
            try Self.annexBStartCode.withUnsafeBufferPointer { startBuf in
                let startPtr = startBuf.baseAddress!
                if encoded.keyFrame {
                    slices.reserveCapacity(parameterCount * 2 + 8)
                    for index in 0..<parameterCount {
                        var ptr: UnsafePointer<UInt8>?, size = 0
                        let status = config.codec == .h264
                            ? CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                            : CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                        try StreamVideoEncoder.check(status, "read codec parameter set")
                        guard let ptr else { throw StreamError("Missing codec parameter set") }
                        slices.append((startPtr, 4)); totalBytes += 4
                        slices.append((ptr, size)); totalBytes += size
                    }
                }
                if let ptr = blockPtr, total > 0 {
                    var offset = 0
                    while offset < total {
                        guard offset + nalHeaderLen <= total else { throw StreamError("Truncated NAL length") }
                        var size = 0
                        for i in 0..<nalHeaderLen { size = size << 8 | Int(ptr[offset + i]) }
                        offset += nalHeaderLen
                        guard size > 0, size <= total - offset else { throw StreamError("Truncated NAL unit") }
                        slices.append((startPtr, 4)); totalBytes += 4
                        slices.append((ptr.advanced(by: offset), size)); totalBytes += size
                        offset += size
                    }
                }
                let indexForFrame = frameIndex
                frameIndex &+= 1
                let started = DispatchTime.now().uptimeNanoseconds
                var sentBytes = 0
                let paceBurst = totalBytes + 8 > 65_536
                // Spread a large IDR across at most half a frame instead of overflowing a Wi-Fi queue.
                let bytesPerSecond = max(Double(config.bitrateKbps) * 125 * 2, 1_000_000)
                let maxDelay = 0.5 / Double(max(config.fps, 1))
                let excessBytes = max(Double(totalBytes - 65_536), 1.0)
                let burstSpan = min(excessBytes / bytesPerSecond, maxDelay)
                try packetizer.packetize(slices: slices, totalBytes: totalBytes, keyFrame: encoded.keyFrame,
                                         config: config, frameIndex: indexForFrame, timestamp: timestamp) { block, range in
                    guard isRunning else { return }
                    if paceBurst, sentBytes > 65_536 {
                        let frac = min(max(Double(sentBytes - 65_536) / excessBytes, 0), 1)
                        let target = frac * burstSpan
                        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
                        if target > elapsed { usleep(useconds_t((target - elapsed) * 1_000_000)) }
                    }
                    let sendError = try Self.sendBatchUDP(fd: fd, block: block, range: range,
                                                          peer: &peer, peerLength: peerLength) { isRunning }
                    if sendError != 0 {
                        let now = DispatchTime.now().uptimeNanoseconds
                        if lastSendErrorLog == nil || now - lastSendErrorLog! >= 5_000_000_000 {
                            log("stream: dropping video datagram: \(String(cString: strerror(sendError)))")
                            lastSendErrorLog = now
                        }
                    }
                    sentBytes += range.count * block.size
                }
            }
            withExtendedLifetime((encoded.sample, format, dataBuffer, contiguous)) {}
        } catch { fail(String(describing: error)) }
    }

    private func fail(_ message: String) {
        stateLock.lock()
        let wasRunning = _running
        _running = false
        stateLock.unlock()
        guard wasRunning else { return }
        log("stream: video: \(message)")
        let callback = onError
        DispatchQueue.main.async { callback?(message) }
    }

    static func selfCheck() -> [String] {
        var failures = StreamVideoPacketizer.selfCheck()
        let origin = CMTime(value: 60_000_000, timescale: 60)
        if timestamp(origin, since: origin) != 0
            || timestamp(CMTimeAdd(origin, CMTime(value: 1, timescale: 60)), since: origin) != 1500 {
            failures.append("video RTP timestamp is not relative to the first frame")
        }
        // Verify bounded UDP send helper over loopback and error handling.
        do {
            let rx = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            let tx = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard rx >= 0, tx >= 0 else { throw StreamError("video loopback socket create failed") }
            defer { close(rx); close(tx) }
            _ = fcntl(tx, F_SETFL, O_NONBLOCK)
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            addr.sin_port = 0
            let len = socklen_t(MemoryLayout<sockaddr_in>.size)
            guard withUnsafePointer(to: &addr, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(rx, $0, len) } }) == 0 else {
                throw StreamError("video loopback bind failed")
            }
            var boundStorage = sockaddr_storage()
            var boundLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            guard withUnsafeMutablePointer(to: &boundStorage, {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(rx, $0, &boundLen) }
            }) == 0 else { throw StreamError("video loopback getsockname failed") }
            let payload = [UInt8](repeating: 0x5A, count: 512)
            let status = try payload.withUnsafeBufferPointer { buf in
                try sendUDP(fd: tx, data: buf.baseAddress!, count: buf.count, peer: &boundStorage, peerLength: boundLen) { true }
            }
            if status != 0 { failures.append("video loopback sendUDP returned errno \(status)") }
            var received = [UInt8](repeating: 0, count: 512)
            if recv(rx, &received, received.count, 0) != 512 || received != payload {
                failures.append("video loopback sendUDP payload mismatch")
            }
            var threwInvalidFD = false
            do {
                _ = try payload.withUnsafeBufferPointer { buf in
                    try sendUDP(fd: -1, data: buf.baseAddress!, count: buf.count, peer: &boundStorage, peerLength: boundLen) { true }
                }
            } catch { threwInvalidFD = true }
            if !threwInvalidFD { failures.append("video sendUDP did not throw on invalid fd") }
            if MemoryLayout<DarwinMsgHdrX>.size != 56 {
                failures.append("DarwinMsgHdrX size \(MemoryLayout<DarwinMsgHdrX>.size) != 56")
            }
            let batchBlock = StreamVideoPacketizer.Block(dataCount: 4, parityCount: 0, size: 512)
            for i in 0..<4 {
                batchBlock.pointer(i).initialize(repeating: UInt8(0x30 + i), count: 512)
            }
            let batchErr = try sendBatchUDP(fd: tx, block: batchBlock, range: 0..<4, peer: &boundStorage, peerLength: boundLen) { true }
            if batchErr != 0 { failures.append("video loopback sendBatchUDP returned errno \(batchErr)") }
            for i in 0..<4 {
                var rbuf = [UInt8](repeating: 0, count: 512)
                if recv(rx, &rbuf, rbuf.count, 0) != 512 || !rbuf.allSatisfy({ $0 == UInt8(0x30 + i) }) {
                    failures.append("video loopback sendBatchUDP packet \(i) mismatch")
                }
            }
        } catch { failures.append("video loopback sendUDP: \(error)") }

        for codec in [StreamCodec.h264, .hevc] {
            for (fullRange, colorspace) in [(false, 0), (false, 1), (true, 1), (true, 2)] {
                do { try StreamVideoEncoder.selfCheck(codec: codec, fullRange: fullRange, colorspace: colorspace) }
                catch { failures.append("video \(codec.rawValue) range=\(fullRange) color=\(colorspace): \(error)") }
            }
        }
        return failures
    }
}

private final class StreamVideoEncoder {
    struct Frame {
        let bytes: Data
        let keyFrame: Bool
        let time: CMTime
    }
    struct EncodedSample {
        let sample: CMSampleBuffer
        let keyFrame: Bool
        let time: CMTime
    }
    let config: StreamVideoConfig
    private let stateLock = NSLock()
    private var stopped = false
    private var session: VTCompressionSession?
    private var transfer: VTPixelTransferSession?
    private(set) var lastEncodeUsedDirectSurface = false
    var output: ((Result<Frame, Error>) -> Void)?
    var sampleOutput: ((Result<EncodedSample, Error>) -> Void)?
    var onForcedFrameDropped: (() -> Void)?
    // Opaque per-frame context, never dereferenced or retained; no per-frame allocation.
    private static let forcedFrame = UnsafeMutableRawPointer(bitPattern: 1)!
    private var targetPixelFormat: OSType {
        config.fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    init(config: StreamVideoConfig) throws {
        guard config.width > 0, config.height > 0, config.fps > 0, config.bitrateKbps > 0,
              config.packetSize > 24, config.packetSize <= 65_491 else { throw StreamError("Invalid video configuration") }
        self.config = config
        let specification = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
                             kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        let format = config.fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: format,
            kCVPixelBufferWidthKey: config.width, kCVPixelBufferHeightKey: config.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        var created: VTCompressionSession?
        try Self.check(VTCompressionSessionCreate(allocator: kCFAllocatorDefault, width: Int32(config.width), height: Int32(config.height),
            codecType: config.codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC,
            encoderSpecification: specification, imageBufferAttributes: attributes as CFDictionary, compressedDataAllocator: nil,
            outputCallback: { context, sourceFrame, status, flags, sample in
                guard let context else { return }
                let encoder = Unmanaged<StreamVideoEncoder>.fromOpaque(context).takeUnretainedValue()
                encoder.didEncode(sourceFrame: sourceFrame, status: status, flags: flags, sample: sample)
            }, refcon: Unmanaged.passUnretained(self).toOpaque(), compressionSessionOut: &created), "create hardware encoder")
        session = created
        do {
            try property(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
            try property(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
            try property(kVTCompressionPropertyKey_ExpectedFrameRate, config.fps as CFNumber)
            try property(kVTCompressionPropertyKey_AverageBitRate, (config.bitrateKbps * 1000) as CFNumber)
            try property(kVTCompressionPropertyKey_MaxKeyFrameInterval, Int32.max as CFNumber)
            try property(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, Double(Int32.max) as CFNumber)
            try property(kVTCompressionPropertyKey_ProfileLevel,
                         config.codec == .h264 ? kVTProfileLevel_H264_High_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
            try property(kVTCompressionPropertyKey_ColorPrimaries, colorPrimaries)
            try property(kVTCompressionPropertyKey_TransferFunction, colorTransfer)
            try property(kVTCompressionPropertyKey_YCbCrMatrix, colorMatrix)
            optionalProperty(kVTCompressionPropertyKey_MaxFrameDelayCount, 0 as CFNumber)
            optionalProperty(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
            if config.maxReferenceFrames > 0 {
                optionalProperty(kVTCompressionPropertyKey_ReferenceBufferCount, config.maxReferenceFrames as CFNumber)
            }
            if config.slicesPerFrame > 1 && config.codec == .h264 {
                let sliceBytes = max(128, config.bitrateKbps * 125 / config.fps / config.slicesPerFrame)
                optionalProperty(kVTCompressionPropertyKey_MaxH264SliceBytes, sliceBytes as CFNumber)
            }
            try Self.check(VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &transfer), "create video color converter")
            if let transfer {
                try Self.check(VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries, value: colorPrimaries), "set converter primaries")
                try Self.check(VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_DestinationTransferFunction, value: colorTransfer), "set converter transfer")
                try Self.check(VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: colorMatrix), "set converter matrix")
            }
            try Self.check(VTCompressionSessionPrepareToEncodeFrames(created!), "prepare encoder")
        } catch { stop(); throw error }
    }

    private func didEncode(sourceFrame: UnsafeMutableRawPointer?, status: OSStatus,
                           flags: VTEncodeInfoFlags, sample: CMSampleBuffer?) {
        stateLock.lock()
        let isStopped = stopped
        let frameOut = output
        let sampleOut = sampleOutput
        let droppedCb = onForcedFrameDropped
        stateLock.unlock()
        guard !isStopped else { return }
        if status == noErr && flags.contains(.frameDropped) {
            if sourceFrame == Self.forcedFrame { droppedCb?() }
            return
        }
        guard status == noErr, let sample else {
            let err = StreamError("Video encoder callback: \(status)")
            frameOut?(.failure(err))
            sampleOut?(.failure(err))
            return
        }
        if let sampleOut {
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
            let keyFrame = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
            sampleOut(.success(EncodedSample(sample: sample, keyFrame: keyFrame, time: CMSampleBufferGetPresentationTimeStamp(sample))))
        }
        if let frameOut {
            do { frameOut(.success(try annexB(sample))) }
            catch { frameOut(.failure(error)) }
        }
    }

    private var colorPrimaries: CFString {
        config.colorspace == 2 ? kCVImageBufferColorPrimaries_ITU_R_2020 :
            (config.colorspace == 0 ? kCVImageBufferColorPrimaries_SMPTE_C : kCVImageBufferColorPrimaries_ITU_R_709_2)
    }
    // CoreVideo defines the SDR Rec.2020 transfer as equivalent to, and prefers, Rec.709.
    private var colorTransfer: CFString { kCVImageBufferTransferFunction_ITU_R_709_2 }
    private var colorMatrix: CFString {
        config.colorspace == 2 ? kCVImageBufferYCbCrMatrix_ITU_R_2020 :
            (config.colorspace == 0 ? kCVImageBufferYCbCrMatrix_ITU_R_601_4 : kCVImageBufferYCbCrMatrix_ITU_R_709_2)
    }
    private func property(_ key: CFString, _ value: CFTypeRef) throws {
        try Self.check(VTSessionSetProperty(session!, key: key, value: value), "set \(key)")
    }
    private func optionalProperty(_ key: CFString, _ value: CFTypeRef) {
        let result = VTSessionSetProperty(session!, key: key, value: value)
        if result != noErr { log("stream: encoder does not support \(key) (\(result))") }
    }
    fileprivate static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw StreamError("\(operation): \(status)") }
    }

    func encode(_ image: CVPixelBuffer, time: CMTime, keyFrame: Bool) throws {
        stateLock.lock()
        let isStopped = stopped
        let session = self.session
        let transfer = self.transfer
        stateLock.unlock()
        guard !isStopped, let session, let transfer, let pool = VTCompressionSessionGetPixelBufferPool(session) else {
            throw StreamError("Video encoder stopped or has no pixel buffer pool")
        }
        let sourceBuffer: CVPixelBuffer
        if CVPixelBufferGetPixelFormatType(image) == targetPixelFormat,
           CVPixelBufferGetWidth(image) == config.width,
           CVPixelBufferGetHeight(image) == config.height,
           CVPixelBufferGetIOSurface(image) != nil {
            sourceBuffer = image
            lastEncodeUsedDirectSurface = true
        } else {
            var converted: CVPixelBuffer?
            try Self.check(CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &converted), "allocate encoder surface")
            guard let converted else { throw StreamError("No encoder surface") }
            try Self.check(VTPixelTransferSessionTransferImage(transfer, from: image, to: converted), "convert captured image")
            sourceBuffer = converted
            lastEncodeUsedDirectSurface = false
        }
        CVBufferSetAttachment(sourceBuffer, kCVImageBufferColorPrimariesKey, colorPrimaries, .shouldPropagate)
        CVBufferSetAttachment(sourceBuffer, kCVImageBufferTransferFunctionKey, colorTransfer, .shouldPropagate)
        CVBufferSetAttachment(sourceBuffer, kCVImageBufferYCbCrMatrixKey, colorMatrix, .shouldPropagate)
        let options = keyFrame ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        try Self.check(VTCompressionSessionEncodeFrame(session, imageBuffer: sourceBuffer, presentationTimeStamp: time,
            duration: CMTime(value: 1, timescale: Int32(config.fps)), frameProperties: options,
            sourceFrameRefcon: keyFrame ? Self.forcedFrame : nil, infoFlagsOut: nil), "encode video frame")
    }

    func complete() throws {
        stateLock.lock()
        let session = self.session
        stateLock.unlock()
        if let session { try Self.check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid), "flush video encoder") }
    }
    func stop() {
        stateLock.lock()
        stopped = true
        let session = self.session
        let transfer = self.transfer
        self.session = nil
        self.transfer = nil
        self.output = nil
        self.sampleOutput = nil
        self.onForcedFrameDropped = nil
        stateLock.unlock()
        if let session {
            _ = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        if let transfer { VTPixelTransferSessionInvalidate(transfer) }
    }
    deinit { stop() }

    private func annexB(_ sample: CMSampleBuffer) throws -> Frame {
        guard let format = CMSampleBufferGetFormatDescription(sample), let block = CMSampleBufferGetDataBuffer(sample) else {
            throw StreamError("Encoder returned no bitstream")
        }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let keyFrame = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        var parameterCount = 0, lengthBytes: Int32 = 0
        if config.codec == .h264 {
            try Self.check(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0,
                parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &parameterCount, nalUnitHeaderLengthOut: &lengthBytes), "read H264 format")
        } else {
            try Self.check(CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0,
                parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &parameterCount, nalUnitHeaderLengthOut: &lengthBytes), "read HEVC format")
        }
        let startCode: [UInt8] = [0, 0, 0, 1]
        let total = CMBlockBufferGetDataLength(block)
        var result = Data(); result.reserveCapacity(total + parameterCount * 64 + 64)
        if keyFrame {
            for index in 0..<parameterCount {
                var pointer: UnsafePointer<UInt8>?, size = 0
                let status = config.codec == .h264
                    ? CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                    : CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                try Self.check(status, "read codec parameter set")
                guard let pointer else { throw StreamError("Missing codec parameter set") }
                result.append(contentsOf: startCode); result.append(pointer, count: size)
            }
        }
        guard (1...4).contains(Int(lengthBytes)) else { throw StreamError("Invalid NAL length prefix") }
        if total > 0 {
            var lengthAtOffset = 0
            var bytes: UnsafeMutablePointer<Int8>?
            let directStatus = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset,
                                                           totalLengthOut: nil, dataPointerOut: &bytes)
            var contiguous: CMBlockBuffer?
            if directStatus != kCMBlockBufferNoErr || lengthAtOffset < total || bytes == nil {
                try Self.check(CMBlockBufferCreateContiguous(allocator: kCFAllocatorDefault, sourceBuffer: block,
                    blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: 0, flags: 0,
                    blockBufferOut: &contiguous), "read encoded sample")
                try Self.check(CMBlockBufferGetDataPointer(contiguous!, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset,
                    totalLengthOut: nil, dataPointerOut: &bytes), "read NAL bytes")
            }
            guard let bytes, lengthAtOffset >= total else { throw StreamError("Truncated NAL block") }
            let pointer = UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self)
            try withExtendedLifetime(contiguous) {
                var offset = 0
                while offset < total {
                    guard offset + Int(lengthBytes) <= total else { throw StreamError("Truncated NAL length") }
                    var size = 0
                    for i in 0..<Int(lengthBytes) { size = size << 8 | Int(pointer[offset + i]) }
                    offset += Int(lengthBytes)
                    guard size > 0, size <= total - offset else { throw StreamError("Truncated NAL unit") }
                    result.append(contentsOf: startCode); result.append(pointer.advanced(by: offset), count: size)
                    offset += size
                }
            }
        }
        return Frame(bytes: result, keyFrame: keyFrame, time: CMSampleBufferGetPresentationTimeStamp(sample))
    }

    static func selfCheck(codec: StreamCodec, fullRange: Bool, colorspace: Int) throws {
        let config = StreamVideoConfig(width: 320, height: 180, fps: 60, bitrateKbps: 2000, packetSize: 1024,
            minRequiredFecPackets: 2, codec: codec, fullRange: fullRange, colorspace: colorspace, maxReferenceFrames: 1, slicesPerFrame: 2)
        let encoder = try StreamVideoEncoder(config: config)
        defer { encoder.stop() }
        let lock = NSLock()
        var frames: [Frame] = [], errors: [String] = []
        encoder.output = { result in
            lock.lock(); defer { lock.unlock() }
            switch result { case .success(let frame): frames.append(frame); case .failure(let error): errors.append(String(describing: error)) }
        }
        var forcedDrops = 0
        encoder.onForcedFrameDropped = { forcedDrops += 1 }
        encoder.didEncode(sourceFrame: nil, status: noErr, flags: .frameDropped, sample: nil)
        encoder.didEncode(sourceFrame: Self.forcedFrame, status: noErr, flags: .frameDropped, sample: nil)
        guard forcedDrops == 1, errors.isEmpty else { throw StreamError("Dropped forced frame did not request exactly one replacement") }
        encoder.onForcedFrameDropped = nil
        var pool: CVPixelBufferPool?
        try check(CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: config.width, kCVPixelBufferHeightKey: config.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pool), "create test IOSurface pool")
        for index in 0..<4 {
            var buffer: CVPixelBuffer?
            try check(CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool!, &buffer), "create test frame")
            CVPixelBufferLockBaseAddress(buffer!, [])
            let base = CVPixelBufferGetBaseAddress(buffer!)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer!)
            for y in 0..<config.height {
                for x in 0..<config.width {
                    let p = base.advanced(by: y * stride + x * 4)
                    p[0] = UInt8(truncatingIfNeeded: x + index * 20); p[1] = UInt8(truncatingIfNeeded: y)
                    p[2] = 120; p[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer!, [])
            try encoder.encode(buffer!, time: CMTime(value: Int64(index), timescale: 60), keyFrame: index == 0 || index == 2)
            guard !encoder.lastEncodeUsedDirectSurface else { throw StreamError("BGRA surface unexpectedly bypassed VTPixelTransferSession") }
        }
        try encoder.complete()
        guard errors.isEmpty, frames.count == 4, frames[0].keyFrame, frames[2].keyFrame,
              !frames[1].keyFrame, !frames[3].keyFrame else { throw StreamError("Encoder frame/IDR check failed: \(errors), \(frames.map(\.keyFrame))") }
        for frame in frames {
            guard frame.bytes.prefix(4).elementsEqual([0, 0, 0, 1]) else { throw StreamError("Missing Annex-B start code") }
            if frame.keyFrame {
                let type = codec == .h264 ? frame.bytes[4] & 31 : (frame.bytes[4] >> 1) & 63
                guard type == (codec == .h264 ? 7 : 32) else { throw StreamError("Missing IDR parameter sets") }
            }
        }
        var format: CMVideoFormatDescription?
        let samples = try frames.map { try sampleFromAnnexB($0, codec: codec, format: &format) }
        guard let format else { throw StreamError("No test format") }
        // Verify non-contiguous CMBlockBuffer fallback matches contiguous fast-path byte-for-byte.
        if let firstBlock = CMSampleBufferGetDataBuffer(samples[0]) {
            let totalLen = CMBlockBufferGetDataLength(firstBlock)
            if totalLen >= 4 {
                let split = totalLen / 2
                var data = Data(count: totalLen)
                try data.withUnsafeMutableBytes { ptr in
                    try check(CMBlockBufferCopyDataBytes(firstBlock, atOffset: 0, dataLength: totalLen, destination: ptr.baseAddress!), "copy block for split")
                }
                var partA: CMBlockBuffer?, partB: CMBlockBuffer?, combined: CMBlockBuffer?
                try check(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: split,
                    blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: split, flags: 0, blockBufferOut: &partA), "alloc partA")
                try check(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: totalLen - split,
                    blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: totalLen - split, flags: 0, blockBufferOut: &partB), "alloc partB")
                try data.withUnsafeBytes { ptr in
                    try check(CMBlockBufferReplaceDataBytes(with: ptr.baseAddress!, blockBuffer: partA!, offsetIntoDestination: 0, dataLength: split), "fill partA")
                    try check(CMBlockBufferReplaceDataBytes(with: ptr.baseAddress!.advanced(by: split), blockBuffer: partB!, offsetIntoDestination: 0, dataLength: totalLen - split), "fill partB")
                }
                try check(CMBlockBufferCreateEmpty(allocator: kCFAllocatorDefault, capacity: 2, flags: 0, blockBufferOut: &combined), "empty combined")
                try check(CMBlockBufferAppendBufferReference(combined!, targetBBuf: partA!, offsetToData: 0, dataLength: split, flags: 0), "append partA")
                try check(CMBlockBufferAppendBufferReference(combined!, targetBBuf: partB!, offsetToData: 0, dataLength: totalLen - split, flags: 0), "append partB")
                guard !CMBlockBufferIsRangeContiguous(combined!, atOffset: 0, length: totalLen) else {
                    throw StreamError("Expected non-contiguous CMBlockBuffer for fallback test")
                }
                var splitSample: CMSampleBuffer?
                var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: frames[0].time, decodeTimeStamp: .invalid)
                var sampleSize = totalLen
                try check(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: combined, formatDescription: format,
                    sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                    sampleSizeArray: &sampleSize, sampleBufferOut: &splitSample), "create split sample")
                let splitFrame = try encoder.annexB(splitSample!)
                guard splitFrame.bytes == frames[0].bytes else { throw StreamError("Non-contiguous CMBlockBuffer Annex-B mismatch") }
            }
        }
        let extensions = CMFormatDescriptionGetExtensions(format) as NSDictionary?
        guard (extensions?[kCMFormatDescriptionExtension_FullRangeVideo] as? Bool ?? false) == config.fullRange else {
            throw StreamError("Encoded range does not match requested range")
        }
        guard extensions?[kCMFormatDescriptionExtension_ColorPrimaries] as? String == encoder.colorPrimaries as String,
              extensions?[kCMFormatDescriptionExtension_TransferFunction] as? String == encoder.colorTransfer as String,
              extensions?[kCMFormatDescriptionExtension_YCbCrMatrix] as? String == encoder.colorMatrix as String else {
            throw StreamError("Encoded color metadata differs: \(String(describing: extensions))")
        }
        final class DecodeState {
            let lock = NSLock()
            var count = 0
            var failed = false
        }
        let state = DecodeState()
        var callback = VTDecompressionOutputCallbackRecord(decompressionOutputCallback: { context, _, status, _, image, _, _ in
            let state = Unmanaged<DecodeState>.fromOpaque(context!).takeUnretainedValue()
            state.lock.lock(); defer { state.lock.unlock() }
            if status == noErr && image != nil { state.count += 1 } else { state.failed = true }
        }, decompressionOutputRefCon: Unmanaged.passUnretained(state).toOpaque())
        var decoder: VTDecompressionSession?
        try check(VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
            decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: &callback, decompressionSessionOut: &decoder), "create test decoder")
        defer { VTDecompressionSessionInvalidate(decoder!) }
        for sample in samples {
            try check(VTDecompressionSessionDecodeFrame(decoder!, sampleBuffer: sample, flags: [], frameRefcon: nil, infoFlagsOut: nil), "decode test frame")
        }
        try check(VTDecompressionSessionWaitForAsynchronousFrames(decoder!), "wait for test decoder")
        guard !state.failed, state.count == 4 else { throw StreamError("Decoder output check: \(state.count) frames") }

        // Verify native matching NV12 surface skips VTPixelTransferSession while preserving range/color metadata and decoding.
        lock.lock(); frames.removeAll(); errors.removeAll(); lock.unlock()
        let nv12Encoder = try StreamVideoEncoder(config: config)
        defer { nv12Encoder.stop() }
        nv12Encoder.output = { result in
            lock.lock(); defer { lock.unlock() }
            switch result { case .success(let frame): frames.append(frame); case .failure(let error): errors.append(String(describing: error)) }
        }
        var nv12Pool: CVPixelBufferPool?
        try check(CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, [
            kCVPixelBufferPixelFormatTypeKey: nv12Encoder.targetPixelFormat,
            kCVPixelBufferWidthKey: config.width, kCVPixelBufferHeightKey: config.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &nv12Pool), "create NV12 test pool")
        for index in 0..<2 {
            var buffer: CVPixelBuffer?
            try check(CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, nv12Pool!, &buffer), "create NV12 test frame")
            CVPixelBufferLockBaseAddress(buffer!, [])
            let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer!, 0)!.assumingMemoryBound(to: UInt8.self)
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer!, 0)
            for y in 0..<config.height {
                for x in 0..<config.width {
                    yBase[y * yStride + x] = UInt8(truncatingIfNeeded: (x + y + index * 17) % 200 + 20)
                }
            }
            let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer!, 1)!.assumingMemoryBound(to: UInt8.self)
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer!, 1)
            for y in 0..<(config.height / 2) {
                for x in 0..<(config.width / 2) {
                    uvBase[y * uvStride + x * 2] = 128
                    uvBase[y * uvStride + x * 2 + 1] = 128
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer!, [])
            try nv12Encoder.encode(buffer!, time: CMTime(value: Int64(index), timescale: 60), keyFrame: index == 0)
            guard nv12Encoder.lastEncodeUsedDirectSurface else {
                throw StreamError("Matching NV12 surface did not bypass VTPixelTransferSession")
            }
        }
        let mismatchedFormat = fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        var mismatched: CVPixelBuffer?
        try check(CVPixelBufferCreate(kCFAllocatorDefault, config.width, config.height, mismatchedFormat,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &mismatched), "create mismatched NV12 frame")
        CVPixelBufferLockBaseAddress(mismatched!, [])
        for plane in 0..<CVPixelBufferGetPlaneCount(mismatched!) {
            let h = CVPixelBufferGetHeightOfPlane(mismatched!, plane)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(mismatched!, plane)
            CVPixelBufferGetBaseAddressOfPlane(mismatched!, plane)!.initializeMemory(as: UInt8.self, repeating: 128, count: h * stride)
        }
        CVPixelBufferUnlockBaseAddress(mismatched!, [])
        try nv12Encoder.encode(mismatched!, time: CMTime(value: 2, timescale: 60), keyFrame: false)
        guard !nv12Encoder.lastEncodeUsedDirectSurface else {
            throw StreamError("Mismatched-range NV12 surface unexpectedly bypassed VTPixelTransferSession")
        }
        try nv12Encoder.complete()
        guard errors.isEmpty, frames.count == 3 else { throw StreamError("NV12 direct encode check failed: \(errors), count=\(frames.count)") }
        var nv12Format: CMVideoFormatDescription?
        let nv12Samples = try frames.map { try sampleFromAnnexB($0, codec: codec, format: &nv12Format) }
        guard let nv12Format, let nv12Ext = CMFormatDescriptionGetExtensions(nv12Format) as NSDictionary?,
              (nv12Ext[kCMFormatDescriptionExtension_FullRangeVideo] as? Bool ?? false) == config.fullRange,
              nv12Ext[kCMFormatDescriptionExtension_ColorPrimaries] as? String == nv12Encoder.colorPrimaries as String,
              nv12Ext[kCMFormatDescriptionExtension_TransferFunction] as? String == nv12Encoder.colorTransfer as String,
              nv12Ext[kCMFormatDescriptionExtension_YCbCrMatrix] as? String == nv12Encoder.colorMatrix as String else {
            throw StreamError("NV12 direct encode metadata mismatch")
        }
        state.lock.lock(); state.count = 0; state.failed = false; state.lock.unlock()
        var nv12Decoder: VTDecompressionSession?
        try check(VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: nv12Format,
            decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: &callback, decompressionSessionOut: &nv12Decoder), "create NV12 test decoder")
        defer { VTDecompressionSessionInvalidate(nv12Decoder!) }
        for sample in nv12Samples {
            try check(VTDecompressionSessionDecodeFrame(nv12Decoder!, sampleBuffer: sample, flags: [], frameRefcon: nil, infoFlagsOut: nil), "decode NV12 frame")
        }
        try check(VTDecompressionSessionWaitForAsynchronousFrames(nv12Decoder!), "wait for NV12 decoder")
        guard !state.failed, state.count == 3 else { throw StreamError("NV12 decoder output check: \(state.count) frames") }
    }

    private static func sampleFromAnnexB(_ frame: Frame, codec: StreamCodec,
                                        format: inout CMVideoFormatDescription?) throws -> CMSampleBuffer {
        let bytes = [UInt8](frame.bytes)
        var units: [Data] = []
        var start = 4, index = 4
        while index + 3 < bytes.count {
            if bytes[index] == 0 && bytes[index + 1] == 0 && bytes[index + 2] == 0 && bytes[index + 3] == 1 {
                units.append(Data(bytes[start..<index]))
                index += 4; start = index
            } else { index += 1 }
        }
        units.append(Data(bytes[start...]))
        func isParameter(_ unit: Data) -> Bool {
            guard let first = unit.first else { return false }
            let type = codec == .h264 ? first & 31 : first >> 1 & 63
            return codec == .h264 ? (type == 7 || type == 8) : (32...34).contains(type)
        }
        let containsIDR = units.contains { unit in
            guard let first = unit.first else { return false }
            let type = codec == .h264 ? first & 31 : first >> 1 & 63
            return codec == .h264 ? type == 5 : (type == 19 || type == 20)
        }
        guard containsIDR == frame.keyFrame else { throw StreamError("Annex-B IDR NAL does not match key-frame request") }
        if frame.keyFrame {
            let parameters = units.filter(isParameter).map { $0 as NSData }
            guard parameters.count == (codec == .h264 ? 2 : 3) else { throw StreamError("Incomplete Annex-B parameter sets") }
            let pointers = parameters.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
            let sizes = parameters.map { $0.length }
            let status = codec == .h264
                ? CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
                : CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
            try check(status, "parse Annex-B codec configuration")
        }
        guard let format else { throw StreamError("Annex-B picture before configuration") }
        var compressed = Data()
        for unit in units where !isParameter(unit) {
            var length = UInt32(unit.count).bigEndian
            withUnsafeBytes(of: &length) { compressed.append(contentsOf: $0) }
            compressed.append(unit)
        }
        var block: CMBlockBuffer?
        try check(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: compressed.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: compressed.count,
            flags: 0, blockBufferOut: &block), "allocate Annex-B decoder sample")
        try compressed.withUnsafeBytes {
            try check(CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0,
                dataLength: compressed.count), "copy Annex-B decoder sample")
        }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: frame.time, decodeTimeStamp: .invalid)
        var size = compressed.count
        try check(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
            sampleSizeArray: &size, sampleBufferOut: &sample), "create Annex-B decoder sample")
        return sample!
    }
}
