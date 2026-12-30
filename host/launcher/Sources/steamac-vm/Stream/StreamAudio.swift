import Accelerate
import AudioToolbox
import CKrun
import CNanors
import CommonCrypto
import Darwin
import Foundation

private func audioStatus(_ status: OSStatus, _ operation: String) throws {
    if status != noErr { throw StreamError("audio \(operation): OSStatus \(status)") }
}

private func audioPCM(_ rate: Double, _ channels: Int) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: UInt32(channels * 4), mFramesPerPacket: 1,
        mBytesPerFrame: UInt32(channels * 4), mChannelsPerFrame: UInt32(channels),
        mBitsPerChannel: 32, mReserved: 0)
}

/// Guest periods arrive in bursts, not in Opus-sized packets. Keep those intact; only a
/// sustained excess over one measured burst plus three packets indicates growing latency.
private final class StreamAudioRing {
    let lock = NSLock()
    let channels: Int
    let capacity: Int
    private let packetDurationMs: Int
    let samples: UnsafeMutablePointer<Float>
    var rate = 48_000
    private var positions: [UInt8] = []
    private var weights: [Float] = []
    private var transposedWeights: [Float] = []
    private var permutation: [Int]?
    private var isIdentityMapping = false
    private var readIndex = 0
    private var count = 0
    private var burstFrames = 0
    private var excessSince: UInt64?

    init(channels: Int, packetDurationMs: Int) {
        self.channels = channels
        self.packetDurationMs = packetDurationMs
        capacity = 24_000 * channels
        samples = .allocate(capacity: capacity)
        samples.initialize(repeating: 0, count: capacity)
    }
    deinit { samples.deinitialize(count: capacity); samples.deallocate() }

    func push(_ source: UnsafePointer<Float>, frames: Int, rate: Int, positions sourcePositions: UnsafeBufferPointer<UInt8>) {
        guard frames > 0, rate > 0, sourcePositions.count > 0, sourcePositions.count <= 12 else { return }
        lock.lock()
        defer { lock.unlock() }
        if self.rate != rate || !positions.elementsEqual(sourcePositions) {
            self.rate = rate
            positions = Array(sourcePositions)
            count = 0
            readIndex = 0
            burstFrames = 0
            excessSince = nil
            // VirtIO/ALSA speaker IDs -> Moonlight's FL FR C LFE RL RR SL SR order.
            let output: [UInt8] = channels == 2 ? [3, 4] : (channels == 6 ? [3, 4, 7, 8, 5, 6] : [3, 4, 7, 8, 5, 6, 9, 10])
            weights = [Float](repeating: 0, count: channels * positions.count)
            for (s, speaker) in positions.enumerated() {
                var target = output.firstIndex(of: speaker)
                if target == nil, speaker == 9 { target = output.firstIndex(of: 5) }
                if target == nil, speaker == 10 { target = output.firstIndex(of: 6) }
                if let target { weights[target * positions.count + s] = 1; continue }
                let left: Set<UInt8> = [3, 5, 9, 12, 22, 25, 30]
                let right: Set<UInt8> = [4, 6, 10, 13, 23, 26, 31]
                if !right.contains(speaker) { weights[s] = speaker == 2 ? 1 : (speaker == 8 ? 0.5 : 0.7071) }
                if !left.contains(speaker) { weights[positions.count + s] = speaker == 2 ? 1 : (speaker == 8 ? 0.5 : 0.7071) }
            }
            for d in 0..<channels {
                let start = d * positions.count
                let sum = weights[start..<(start + positions.count)].reduce(0, +)
                if sum > 1 { for s in 0..<positions.count { weights[start + s] /= sum } }
            }
            let srcCh = positions.count
            transposedWeights = [Float](repeating: 0, count: srcCh * channels)
            var perm = [Int](repeating: -1, count: channels)
            var purePerm = true
            var identity = (srcCh == channels)
            for d in 0..<channels {
                var hit = -1
                for s in 0..<srcCh {
                    let w = weights[d * srcCh + s]
                    transposedWeights[s * channels + d] = w
                    if w == 1 {
                        if hit >= 0 { purePerm = false } else { hit = s }
                    } else if w != 0 {
                        purePerm = false
                    }
                }
                if hit < 0 { purePerm = false }
                perm[d] = hit
                if hit != d { identity = false }
            }
            isIdentityMapping = purePerm && identity
            permutation = purePerm && !identity ? perm : nil
        }
        burstFrames = max(burstFrames, min(frames, capacity / channels))
        let keep = min(frames, capacity / channels)
        let incoming = keep * channels
        if count + incoming > capacity {
            let discard = count + incoming - capacity
            readIndex += discard
            if readIndex >= capacity { readIndex -= capacity }
            count -= discard
        }
        var writeIndex = readIndex + count
        if writeIndex >= capacity { writeIndex -= capacity }
        let sourceChannels = positions.count
        let srcStart = frames - keep
        let firstFrames = min(keep, (capacity - writeIndex) / channels)
        let secondFrames = keep - firstFrames
        func writeSegment(srcFrameOffset: Int, frameCount: Int, dst: UnsafeMutablePointer<Float>) {
            let srcBase = source.advanced(by: srcFrameOffset * sourceChannels)
            let outSamples = frameCount * channels
            var low: Float = -1
            var high: Float = 1
            if isIdentityMapping {
                vDSP_vclip(srcBase, 1, &low, &high, dst, 1, vDSP_Length(outSamples))
                return
            }
            if let perm = permutation {
                var out = dst
                var src = srcBase
                for _ in 0..<frameCount {
                    for d in 0..<channels { out[d] = src[perm[d]] }
                    src = src.advanced(by: sourceChannels)
                    out = out.advanced(by: channels)
                }
                vDSP_vclip(dst, 1, &low, &high, dst, 1, vDSP_Length(outSamples))
                return
            }
            transposedWeights.withUnsafeBufferPointer { wt in
                guard let wtp = wt.baseAddress else { return }
                vDSP_mmul(srcBase, 1, wtp, 1, dst, 1,
                          vDSP_Length(frameCount), vDSP_Length(channels), vDSP_Length(sourceChannels))
                vDSP_vclip(dst, 1, &low, &high, dst, 1, vDSP_Length(outSamples))
            }
        }
        if firstFrames > 0 { writeSegment(srcFrameOffset: srcStart, frameCount: firstFrames, dst: samples.advanced(by: writeIndex)) }
        if secondFrames > 0 { writeSegment(srcFrameOffset: srcStart + firstFrames, frameCount: secondFrames, dst: samples) }
        count += incoming
    }

    /// A period-sized peak is normal. Trim only after 100 ms continuously above the target,
    /// and cut complete source packets so a transient/coalesced timer never chops a burst.
    func trim(now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> (rate: Int, frames: Int) {
        lock.lock()
        defer { lock.unlock() }
        let packetFrames = max(1, (rate * packetDurationMs + 999) / 1000)
        let targetFrames = burstFrames + packetFrames * 3
        let bufferedFrames = count / channels
        if bufferedFrames > targetFrames {
            if let since = excessSince {
                if now >= since, now - since >= 100_000_000 {
                    let drop = (bufferedFrames - targetFrames) / packetFrames * packetFrames * channels
                    readIndex += drop
                    if readIndex >= capacity { readIndex -= capacity }
                    count -= drop
                    excessSince = nil
                }
            } else { excessSince = now }
        } else { excessSince = nil }
        return (rate, count / channels)
    }

    func discard() {
        lock.lock()
        count = 0
        readIndex = 0
        excessSince = nil
        lock.unlock()
    }

    func pull(_ destination: UnsafeMutablePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        let wanted = frames * channels
        let available = min(count, wanted)
        let first = min(available, capacity - readIndex)
        if first > 0 { destination.update(from: samples.advanced(by: readIndex), count: first) }
        let second = available - first
        if second > 0 { destination.advanced(by: first).update(from: samples, count: second) }
        if available < wanted { destination.advanced(by: available).update(repeating: 0, count: wanted - available) }
        readIndex += available
        if readIndex >= capacity { readIndex -= capacity }
        count -= available
    }
}

private final class StreamAudioResampler {
    let converter: AudioConverterRef
    let ring: StreamAudioRing
    let rate: Int
    let input: UnsafeMutablePointer<Float>
    let capacity = 8192
    init(ring: StreamAudioRing, rate: Int) throws {
        self.ring = ring
        self.rate = rate
        input = .allocate(capacity: capacity * ring.channels)
        var source = audioPCM(Double(rate), ring.channels)
        var dest = audioPCM(48_000, ring.channels)
        var created: AudioConverterRef?
        let status = AudioConverterNew(&source, &dest, &created)
        guard status == noErr, let created else { input.deallocate(); throw StreamError("audio resampler: \(status)") }
        converter = created
        var prime = UInt32(kConverterPrimeMethod_None)
        AudioConverterSetProperty(converter, kAudioConverterPrimeMethod, 4, &prime)
    }
    deinit { AudioConverterDispose(converter); input.deallocate() }
    func render(_ output: UnsafeMutablePointer<Float>, frames: Int) throws {
        var packets = UInt32(frames)
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(ring.channels),
            mDataByteSize: UInt32(frames * ring.channels * 4), mData: output))
        try audioStatus(AudioConverterFillComplexBuffer(converter, { _, count, list, descriptions, context in
            let owner = Unmanaged<StreamAudioResampler>.fromOpaque(context!).takeUnretainedValue()
            let frames = min(Int(count.pointee), owner.capacity)
            owner.ring.pull(owner.input, frames: frames)
            count.pointee = UInt32(frames)
            list.pointee.mNumberBuffers = 1
            list.pointee.mBuffers = AudioBuffer(mNumberChannels: UInt32(owner.ring.channels),
                mDataByteSize: UInt32(frames * owner.ring.channels * 4), mData: owner.input)
            descriptions?.pointee = nil
            return noErr
        }, Unmanaged.passUnretained(self).toOpaque(), &packets, &list, nil), "resample")
        guard packets == frames else { throw StreamError("audio resampler returned \(packets) of \(frames) frames") }
    }
}

private final class StreamAudioCodec {
    let converter: AudioConverterRef
    let channels: Int
    let frames: Int
    let compressed: Bool
    private var input: UnsafeRawPointer?
    private var remaining = 0
    private var description = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: 0)
    private var borrowedDescription: UnsafeMutablePointer<AudioStreamPacketDescription>?
    private let output: UnsafeMutableRawPointer
    private let outputCapacity = 16_384

    init(channels: Int, frames: Int, bitrate: Int, decode: Bool = false) throws {
        self.channels = channels; self.frames = frames; compressed = decode
        output = .allocate(byteCount: outputCapacity, alignment: 16)
        var pcm = audioPCM(48_000, channels)
        var opus = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatOpus,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: UInt32(frames), mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        var created: AudioConverterRef?
        let status = decode ? AudioConverterNew(&opus, &pcm, &created) : AudioConverterNew(&pcm, &opus, &created)
        guard status == noErr, let created else { output.deallocate(); throw StreamError("audio Opus converter: \(status)") }
        converter = created
        if decode {
            // Raw GameStream Opus has no container pre-skip; do not trim the first packet.
            var prime = AudioConverterPrimeInfo(leadingFrames: 0, trailingFrames: 0)
            try audioStatus(AudioConverterSetProperty(converter, kAudioConverterPrimeInfo,
                UInt32(MemoryLayout.size(ofValue: prime)), &prime), "Opus decoder priming")
        } else {
            var rate = UInt32(bitrate)
            try audioStatus(AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, 4, &rate), "Opus bitrate")
            var mode = UInt32(kAudioCodecBitRateControlMode_Constant)
            try audioStatus(AudioConverterSetProperty(converter, kAudioCodecPropertyBitRateControlMode, 4, &mode), "Opus CBR")
        }
    }
    deinit { AudioConverterDispose(converter); output.deallocate() }

    func convert(_ data: UnsafeRawPointer, bytes: Int, into destination: UnsafeMutableRawPointer, capacity: Int) throws -> Int {
        input = data; remaining = compressed ? 1 : bytes / (channels * 4)
        description.mDataByteSize = UInt32(bytes)
        var packets: UInt32 = compressed ? UInt32(frames) : 1
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(channels),
            mDataByteSize: UInt32(capacity), mData: destination))
        var packet = AudioStreamPacketDescription()
        let fillInput: AudioConverterComplexInputDataProc = { _, requested, list, descriptions, context in
            let owner = Unmanaged<StreamAudioCodec>.fromOpaque(context!).takeUnretainedValue()
            let supplied = min(Int(requested.pointee), owner.remaining)
            requested.pointee = UInt32(supplied)
            if supplied == 0 { return 1 }
            let bytes = owner.compressed ? Int(owner.borrowedDescription!.pointee.mDataByteSize) : supplied * owner.channels * 4
            list.pointee.mNumberBuffers = 1
            list.pointee.mBuffers = AudioBuffer(mNumberChannels: UInt32(owner.channels), mDataByteSize: UInt32(bytes),
                mData: UnsafeMutableRawPointer(mutating: owner.input))
            if owner.compressed { descriptions?.pointee = owner.borrowedDescription }
            else { descriptions?.pointee = nil }
            owner.input = owner.input?.advanced(by: bytes)
            owner.remaining -= supplied
            return noErr
        }
        let status = withUnsafeMutablePointer(to: &description) { description in
            borrowedDescription = description
            let context = Unmanaged.passUnretained(self).toOpaque()
            if compressed {
                return AudioConverterFillComplexBuffer(converter, fillInput, context, &packets, &list, nil)
            }
            return AudioConverterFillComplexBuffer(converter, fillInput, context, &packets, &list, &packet)
        }
        borrowedDescription = nil
        guard status == noErr || (status == 1 && packets > 0) else { throw StreamError("audio Opus conversion: \(status)") }
        guard packets == (compressed ? UInt32(frames) : 1) else { throw StreamError("audio Opus returned \(packets) packets") }
        if !compressed && packet.mDataByteSize > 0 {
            let pktBytes = Int(packet.mDataByteSize)
            let bufBytes = Int(list.mBuffers.mDataByteSize)
            guard pktBytes <= bufBytes else { throw StreamError("audio Opus packet exceeds buffer") }
            if packet.mStartOffset > 0 {
                let startOff = Int(packet.mStartOffset)
                guard startOff + pktBytes <= bufBytes else { throw StreamError("audio Opus packet offset exceeds buffer") }
                memmove(destination, destination.advanced(by: startOff), pktBytes)
            }
            return pktBytes
        }
        return Int(list.mBuffers.mDataByteSize)
    }

    func convert(_ data: UnsafeRawPointer, bytes: Int) throws -> Data {
        let written = try convert(data, bytes: bytes, into: output, capacity: outputCapacity)
        return Data(bytes: output, count: written)
    }
}

/// RFC 6716 packet framing: make each stream self-delimited except the last one, and pad
/// every packet to a constant length so all four encrypted audio-FEC data shards match.
private enum StreamOpusFraming {
    @discardableResult
    static func writePacket(_ packet: UnsafePointer<UInt8>, count: Int, selfDelimited: Bool,
                            paddedSize: Int, into destination: UnsafeMutablePointer<UInt8>) throws -> Int {
        guard count >= 2 else { throw StreamError("audio empty Opus packet") }
        // 5/10 ms encoders produce a single CELT frame; accepting another packet structure
        // would require changing the self-delimited size position, not just prefixing a length.
        guard packet[0] & 3 == 0 else { throw StreamError("audio Opus encoder did not produce a single frame") }
        let length = count - 1
        guard length <= 1275 else { throw StreamError("audio oversized Opus frame") }
        let delimCount = selfDelimited ? (length < 252 ? 1 : 2) : 0
        let budget = paddedSize - 2 - delimCount - length
        guard budget >= 1 else { throw StreamError("audio Opus frame exceeds CBR packet budget") }
        destination[0] = (packet[0] & 0xfc) | 3
        destination[1] = 0x41
        var offset = 2
        // A padding length octet of 255 contributes 254 padding bytes (RFC 6716 §3.2.1).
        var padding = budget - 1
        while padding >= 255 {
            destination[offset] = 255
            offset += 1
            padding -= 255
        }
        destination[offset] = UInt8(padding)
        offset += 1
        if selfDelimited {
            if length < 252 {
                destination[offset] = UInt8(length)
                offset += 1
            } else {
                destination[offset] = UInt8(252 + (length & 3))
                destination[offset + 1] = UInt8((length - 252 - (length & 3)) / 4)
                offset += 2
            }
        }
        destination.advanced(by: offset).update(from: packet.advanced(by: 1), count: length)
        offset += length
        if offset < paddedSize {
            destination.advanced(by: offset).update(repeating: 0, count: paddedSize - offset)
        }
        return paddedSize
    }

    static func packet(_ packet: Data, selfDelimited: Bool, paddedSize: Int) throws -> Data {
        var result = Data(count: paddedSize)
        try result.withUnsafeMutableBytes { dest in
            try packet.withUnsafeBytes { src in
                guard let srcBase = src.bindMemory(to: UInt8.self).baseAddress else {
                    throw StreamError("audio empty Opus packet")
                }
                try writePacket(srcBase, count: packet.count, selfDelimited: selfDelimited,
                                paddedSize: paddedSize, into: dest.bindMemory(to: UInt8.self).baseAddress!)
            }
        }
        return result
    }
}

private enum StreamAudioCrypto {
    /// Persistent AES-128-CBC cryptor reusing the expanded key schedule across packets via `CCCryptorReset`.
    final class Cryptor {
        private let ref: CCCryptorRef
        init(key: Data, decrypt: Bool = false) throws {
            guard key.count == kCCKeySizeAES128 else { throw StreamError("audio requires a 128-bit key") }
            var created: CCCryptorRef?
            let status = key.withUnsafeBytes { keyBytes in
                CCCryptorCreateWithMode(CCOperation(decrypt ? kCCDecrypt : kCCEncrypt), CCMode(kCCModeCBC),
                    CCAlgorithm(kCCAlgorithmAES), CCPadding(ccPKCS7Padding), nil, keyBytes.baseAddress,
                    kCCKeySizeAES128, nil, 0, 0, 0, &created)
            }
            guard status == kCCSuccess, let created else { throw StreamError("audio AES-CBC init: \(status)") }
            ref = created
        }
        deinit { CCCryptorRelease(ref) }

        func crypt(_ source: UnsafeRawPointer, bytes: Int, into destination: UnsafeMutableRawPointer,
                   capacity: Int, keyID: UInt32, sequence: UInt16) throws -> Int {
            guard bytes + kCCBlockSizeAES128 <= capacity else { throw StreamError("audio AES-CBC buffer too small") }
            var iv: (UInt32, UInt32, UInt32, UInt32) = ((keyID &+ UInt32(sequence)).bigEndian, 0, 0, 0)
            let resetStatus = withUnsafeBytes(of: &iv) { ivBytes in
                CCCryptorReset(ref, ivBytes.baseAddress)
            }
            guard resetStatus == kCCSuccess else { throw StreamError("audio AES-CBC reset: \(resetStatus)") }
            var updateMoved = 0
            let updateStatus = CCCryptorUpdate(ref, source, bytes, destination, capacity, &updateMoved)
            guard updateStatus == kCCSuccess else { throw StreamError("audio AES-CBC update: \(updateStatus)") }
            var finalMoved = 0
            let finalStatus = CCCryptorFinal(ref, destination.advanced(by: updateMoved), capacity - updateMoved, &finalMoved)
            guard finalStatus == kCCSuccess else { throw StreamError("audio AES-CBC final: \(finalStatus)") }
            return updateMoved + finalMoved
        }
    }

    static func crypt(_ data: Data, key: Data, keyID: UInt32, sequence: UInt16, decrypt: Bool = false) throws -> Data {
        guard key.count == kCCKeySizeAES128 else { throw StreamError("audio requires a 128-bit key") }
        var iv = Data(repeating: 0, count: kCCBlockSizeAES128)
        var counter = (keyID &+ UInt32(sequence)).bigEndian
        withUnsafeBytes(of: &counter) { iv.replaceSubrange(0..<4, with: $0) }
        var output = Data(count: data.count + kCCBlockSizeAES128)
        var written = 0
        let capacity = output.count
        let result = output.withUnsafeMutableBytes { dest in data.withUnsafeBytes { source in key.withUnsafeBytes { keyBytes in iv.withUnsafeBytes { ivBytes in
            CCCrypt(CCOperation(decrypt ? kCCDecrypt : kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                keyBytes.baseAddress, key.count, ivBytes.baseAddress, source.baseAddress, data.count,
                dest.baseAddress, capacity, &written)
        } } } }
        guard result == kCCSuccess else { throw StreamError("audio AES-CBC: \(result)") }
        output.count = written
        return output
    }
}

private final class StreamAudioFEC {
    static let headerHeadroom = 64
    static let dataPrefixBytes = 12
    static let parityPrefixBytes = 24
    let codec: OpaquePointer
    private let slabs: [UnsafeMutableRawPointer]
    let shards: [UnsafeMutablePointer<UInt8>?]
    let capacity = 4096
    init() throws {
        StreamFEC.initialize()
        guard let codec = reed_solomon_new(4, 2), let matrix = cnanors_parity_matrix(codec) else { throw StreamError("audio FEC allocation failed") }
        self.codec = codec
        let parity: [UInt8] = [0x77, 0x40, 0x38, 0x0e, 0xc7, 0xa7, 0x0d, 0x6c]
        for i in parity.indices { matrix[i] = parity[i] }
        // Reserve 64 bytes of prefix headroom before each shard so `shards[i]` remains 64-byte SIMD-aligned
        // for nanors while data (+12B) and parity (+24B) headers sit immediately before the payload.
        slabs = (0..<6).map { _ in UnsafeMutableRawPointer.allocate(byteCount: Self.headerHeadroom + 4096, alignment: 64) }
        shards = slabs.map { $0.advanced(by: Self.headerHeadroom).assumingMemoryBound(to: UInt8.self) }
    }
    deinit { reed_solomon_release(codec); for slab in slabs { slab.deallocate() } }
    func packetBuffer(dataShard index: Int) -> UnsafeMutablePointer<UInt8> {
        shards[index]!.advanced(by: -Self.dataPrefixBytes)
    }
    func packetBuffer(parityShard index: Int) -> UnsafeMutablePointer<UInt8> {
        shards[4 + index]!.advanced(by: -Self.parityPrefixBytes)
    }
    func store(_ data: Data, index: Int) throws {
        guard data.count <= capacity else { throw StreamError("audio FEC shard too large") }
        data.copyBytes(to: shards[index]!, count: data.count)
    }
    func encode(bytes: Int) throws {
        var pointers = shards
        guard reed_solomon_encode(codec, &pointers, 6, Int32(bytes)) == 0 else { throw StreamError("audio FEC encoding failed") }
    }
}

final class StreamAudioStream {
    private static let tapVtable: UnsafePointer<KrunSndPlaybackTapVtable> = {
        let table = UnsafeMutablePointer<KrunSndPlaybackTapVtable>.allocate(capacity: 1)
        table.initialize(to: KrunSndPlaybackTapVtable(
            _num_slots: 1, _reserved1: 0, _reserved2: 0,
            drop: { data in
                if let data { Unmanaged<StreamAudioRing>.fromOpaque(data).release() }
            },
            samples: { data, samples, rate, positions in
                guard let data, let bytes = samples.data, let channels = positions.data,
                      positions.len > 0 else { return }
                let ring = Unmanaged<StreamAudioRing>.fromOpaque(data).takeUnretainedValue()
                let frames = samples.len / MemoryLayout<Float>.stride / positions.len
                ring.push(UnsafeRawPointer(bytes).assumingMemoryBound(to: Float.self),
                          frames: frames, rate: Int(rate),
                          positions: UnsafeBufferPointer(start: channels, count: positions.len))
            }))
        return UnsafePointer(table)
    }()
    private let control: KrunSndControl?
    private let sound: SoundControl
    private let config: StreamAudioConfig
    private let launch: StreamLaunch
    private let setTap: krun_snd_control_set_playback_tap_fn?
    private let clearTap: krun_snd_control_clear_playback_tap_fn?
    private let ring: StreamAudioRing
    private let queue = DispatchQueue(label: "steamac.stream.audio", qos: .userInteractive)
    private let queueKey = DispatchSpecificKey<Bool>()
    private let fec: StreamAudioFEC
    private let cryptor: StreamAudioCrypto.Cryptor?
    private var resampler: StreamAudioResampler?
    private var encoders: [StreamAudioCodec] = []
    private let pcm: UnsafeMutablePointer<Float>
    private let pair: UnsafeMutablePointer<Float>
    private let opusScratch: UnsafeMutablePointer<UInt8>
    private let opusScratchCapacity = 16_384
    private let plaintextScratch: UnsafeMutablePointer<UInt8>?
    private var pingReceiveBuffer = [UInt8](repeating: 0, count: 2048)
    private var source: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private let socketLifetime = DispatchGroup()
    private var socket: Int32 = -1
    private var peer = sockaddr_storage()
    private var peerLength: socklen_t = 0
    private var expectedAddress = ""
    private var pingPayload = Data()
    private var sequence: UInt16 = 0
    private var timestamp: UInt32 = 0
    private var fecSize = 0
    private var running = false
    private var didStart = false
    private var tapped = false
    private var stopped = false
    private let packetBytes: Int
    private var frames: Int { config.packetDurationMs * 48 }

    init(sound: SoundControl, config: StreamAudioConfig, launch: StreamLaunch) throws {
        guard [2, 6, 8].contains(config.channels), config.streams == config.channels / 2,
              config.coupledStreams == config.streams, config.mapping == (0..<config.channels).map(UInt8.init),
              [5, 10].contains(config.packetDurationMs) else { throw StreamError("unsupported audio configuration") }
        self.control = sound.control; self.sound = sound; self.config = config; self.launch = launch
        setTap = krunSoundSymbol("krun_snd_control_set_playback_tap", krun_snd_control_set_playback_tap_fn.self)
        clearTap = krunSoundSymbol("krun_snd_control_clear_playback_tap", krun_snd_control_clear_playback_tap_fn.self)
        ring = StreamAudioRing(channels: config.channels, packetDurationMs: config.packetDurationMs)
        fec = try StreamAudioFEC()
        // Four HQ stereo pairs, CBC and FEC must fit Moonlight's 1400-byte receive buffer.
        packetBytes = (config.highQuality ? 224_000 : 96_000) * config.packetDurationMs / 8000 + 32
        let maxPayload = config.streams * packetBytes + (config.encrypted ? kCCBlockSizeAES128 : 0)
        guard maxPayload <= fec.capacity else { throw StreamError("audio payload exceeds FEC capacity") }
        if config.encrypted {
            cryptor = try StreamAudioCrypto.Cryptor(key: launch.aesKey)
            plaintextScratch = .allocate(capacity: fec.capacity)
        } else {
            cryptor = nil
            plaintextScratch = nil
        }
        pcm = .allocate(capacity: config.packetDurationMs * 48 * config.channels)
        pair = .allocate(capacity: config.packetDurationMs * 48 * 2)
        opusScratch = .allocate(capacity: opusScratchCapacity)
        for _ in 0..<config.streams {
            encoders.append(try StreamAudioCodec(channels: 2, frames: config.packetDurationMs * 48,
                bitrate: config.highQuality ? 224_000 : 96_000))
        }
        queue.setSpecific(key: queueKey, value: true)
    }
    deinit { stop(); pcm.deallocate(); pair.deallocate(); opusScratch.deallocate(); plaintextScratch?.deallocate() }

    func start(clientAddress: String, pingPayload: Data) throws {
        guard pingPayload.count == 16 else { throw StreamError("audio ping payload must contain 16 bytes") }
        try queue.sync {
            guard !running, !stopped else { throw StreamError("audio stream already started or stopped") }
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC; hints.ai_socktype = SOCK_DGRAM; hints.ai_flags = AI_NUMERICHOST
            var address: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(clientAddress, nil, &hints, &address) == 0, let address else { throw StreamError("invalid audio client address") }
            defer { freeaddrinfo(address) }
            let fd = Darwin.socket(address.pointee.ai_family, SOCK_DGRAM, 0)
            guard fd >= 0 else { throw StreamError("audio socket: \(String(cString: strerror(errno)))") }
            var local = sockaddr_storage()
            let length: socklen_t
            if address.pointee.ai_family == AF_INET6 {
                length = socklen_t(MemoryLayout<sockaddr_in6>.size)
                withUnsafeMutablePointer(to: &local) { $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    $0.pointee.sin6_len = UInt8(length); $0.pointee.sin6_family = sa_family_t(AF_INET6); $0.pointee.sin6_port = StreamPorts.audio.bigEndian
                } }
            } else {
                length = socklen_t(MemoryLayout<sockaddr_in>.size)
                withUnsafeMutablePointer(to: &local) { $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    $0.pointee.sin_len = UInt8(length); $0.pointee.sin_family = sa_family_t(AF_INET); $0.pointee.sin_port = StreamPorts.audio.bigEndian
                } }
            }
            let bound = withUnsafePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) } }
            guard bound == 0 else { let error = errno; close(fd); throw StreamError("audio bind: \(String(cString: strerror(error)))") }
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            socket = fd
            expectedAddress = Self.numericAddress(address.pointee.ai_addr, length: address.pointee.ai_addrlen)
            self.pingPayload = pingPayload
            running = true
            didStart = true
            let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            reader.setEventHandler { [weak self] in self?.receivePing() }
            socketLifetime.enter()
            reader.setCancelHandler { [socketLifetime] in
                close(fd)
                socketLifetime.leave()
            }
            source = reader; reader.resume()
            let clock = DispatchSource.makeTimerSource(queue: queue)
            clock.schedule(deadline: .now(), repeating: .milliseconds(config.packetDurationMs), leeway: .microseconds(300))
            clock.setEventHandler { [weak self] in self?.tick() }
            timer = clock; clock.resume()
            if let control, let setTap, clearTap != nil {
                let data = Unmanaged.passRetained(ring)
                if let tap = krun_vtable_handle_new(UInt32(KRUN_SND_PLAYBACK_TAP_TYPE_TAG), Self.tapVtable, data.toOpaque()) {
                    setTap(control, tap)
                    tapped = true
                } else {
                    data.release()
                }
            }
            if !tapped { log("stream: guest playback tap unavailable; streaming silent audio") }
            DispatchQueue.main.async { [sound, launch] in sound.setStreamingMuted(!launch.playAudioOnHost) }
        }
    }

    func stop() {
        let finish = {
            guard !self.stopped else { return }
            if self.tapped, let control = self.control {
                self.clearTap?(control)
                self.tapped = false
            }
            self.stopped = true; self.running = false
            self.timer?.cancel(); self.timer = nil
            self.source?.cancel(); self.source = nil
            self.socket = -1
            if self.didStart {
                DispatchQueue.main.async { [sound = self.sound] in sound.setStreamingMuted(false) }
            }
        }
        if DispatchQueue.getSpecific(key: queueKey) == true { finish() }
        else {
            queue.sync(execute: finish)
            // The cancel handler owns close; an immediate replacement can safely bind.
            socketLifetime.wait()
        }
    }

    private static func numericAddress(_ address: UnsafePointer<sockaddr>?, length: socklen_t) -> String {
        guard let address else { return "" }
        var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, length, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0 else { return "" }
        return String(cString: name)
    }
    private func receivePing() {
        while running {
            var address = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(socket, &pingReceiveBuffer, pingReceiveBuffer.count, 0, $0, &length)
            } }
            if n < 0 { return }
            guard (n == 16 || n == 20), pingReceiveBuffer.prefix(16).elementsEqual(pingPayload) else { continue }
            let name = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Self.numericAddress($0, length: length) } }
            guard StreamPeerAddress.matches(name, expectedAddress) else { continue }
            peer = address; peerLength = length
        }
    }
    private func send(_ packet: UnsafePointer<UInt8>, count: Int) {
        withUnsafePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            _ = sendto(socket, packet, count, 0, $0, peerLength)
        } }
    }
    private static func writeHeader(into p: UnsafeMutablePointer<UInt8>, type: UInt8, sequence: UInt16, timestamp: UInt32) {
        p[0] = 0x80; p[1] = type
        p[2] = UInt8(sequence >> 8); p[3] = UInt8(truncatingIfNeeded: sequence)
        p[4] = UInt8(timestamp >> 24); p[5] = UInt8(truncatingIfNeeded: timestamp >> 16)
        p[6] = UInt8(truncatingIfNeeded: timestamp >> 8); p[7] = UInt8(truncatingIfNeeded: timestamp)
        p[8] = 0; p[9] = 0; p[10] = 0; p[11] = 0
    }
    private func tick() {
        guard running else { return }
        guard peerLength != 0 else {
            ring.discard()
            resampler = nil
            return
        }
        do {
            let rate = ring.trim().rate
            if rate == 48_000 {
                resampler = nil
            } else if resampler?.rate != rate {
                resampler = try StreamAudioResampler(ring: ring, rate: rate)
            }
            let owed = min(4, max(1, Int(timer?.data ?? 1)))
            for _ in 0..<owed {
                if let resampler {
                    try resampler.render(pcm, frames: frames)
                } else {
                    ring.pull(pcm, frames: frames)
                }
                let shard = Int(sequence % 4)
                let targetShard = fec.shards[shard]!
                let plainDestination = cryptor != nil ? plaintextScratch! : targetShard
                for stream in encoders.indices {
                    let pairInput: UnsafeRawPointer
                    if config.channels == 2 {
                        pairInput = UnsafeRawPointer(pcm)
                    } else {
                        for frame in 0..<frames {
                            pair[frame * 2] = pcm[frame * config.channels + stream * 2]
                            pair[frame * 2 + 1] = pcm[frame * config.channels + stream * 2 + 1]
                        }
                        pairInput = UnsafeRawPointer(pair)
                    }
                    let encodedBytes = try encoders[stream].convert(pairInput, bytes: frames * 8,
                                                                    into: opusScratch, capacity: opusScratchCapacity)
                    try StreamOpusFraming.writePacket(opusScratch, count: encodedBytes,
                        selfDelimited: stream != encoders.count - 1, paddedSize: packetBytes,
                        into: plainDestination.advanced(by: stream * packetBytes))
                }
                let plainBytes = encoders.count * packetBytes
                if let cryptor {
                    fecSize = try cryptor.crypt(plainDestination, bytes: plainBytes, into: targetShard,
                                                capacity: fec.capacity, keyID: launch.aesKeyID, sequence: sequence)
                } else {
                    fecSize = plainBytes
                }
                let dataPacket = fec.packetBuffer(dataShard: shard)
                Self.writeHeader(into: dataPacket, type: 97, sequence: sequence, timestamp: timestamp)
                send(dataPacket, count: StreamAudioFEC.dataPrefixBytes + fecSize)
                sequence &+= 1
                timestamp &+= UInt32(config.packetDurationMs)
                if shard == 3 {
                    try fec.encode(bytes: fecSize)
                    for i in 0..<2 {
                        let parityPacket = fec.packetBuffer(parityShard: i)
                        Self.writeHeader(into: parityPacket, type: 127, sequence: sequence &+ UInt16(i), timestamp: 0)
                        let description = parityPacket.advanced(by: 12)
                        Self.writeHeader(into: description, type: 97, sequence: sequence &- 4,
                                         timestamp: timestamp &- UInt32(config.packetDurationMs * 4))
                        description[0] = UInt8(i)
                        send(parityPacket, count: StreamAudioFEC.parityPrefixBytes + fecSize)
                    }
                }
            }
        } catch {
            stop()
            log("stream: audio stopped: \(error)")
        }
    }

    static func sdpAttributes() -> [String] {
        // Normal quality SDP uses GFE order (LFE last); HQ uses the client's WAVE order.
        ["a=rtpmap:97 opus/48000/2", "a=fmtp:97 surround-params=633012453",
         "a=fmtp:97 surround-params=633012345", "a=fmtp:97 surround-params=84401245673",
         "a=fmtp:97 surround-params=84401234567"]
    }
    static func config(channels: Int, channelMask: UInt32, highQuality: Bool, packetDurationMs: Int, encrypted: Bool) -> StreamAudioConfig {
        let count = [6, 8].contains(channels) ? channels : 2
        return StreamAudioConfig(channels: count, streams: count / 2, coupledStreams: count / 2,
            mapping: (0..<count).map(UInt8.init), packetDurationMs: packetDurationMs == 10 ? 10 : 5,
            highQuality: highQuality, encrypted: encrypted)
    }

    static func selfCheck() -> [String] {
        var failures: [String] = []
        for duration in [5, 10] {
            let ring = StreamAudioRing(channels: 2, packetDurationMs: duration)
            let samples = [Float](repeating: 0.5, count: 1440 * 2)
            let positions: [UInt8] = [3, 4]
            let output = UnsafeMutablePointer<Float>.allocate(capacity: duration * 48 * 2)
            var clock: UInt64 = 0
            for _ in 0..<50 {
                samples.withUnsafeBufferPointer { samples in
                    positions.withUnsafeBufferPointer { ring.push(samples.baseAddress!, frames: 1440, rate: 48_000, positions: $0) }
                }
                for packet in 0..<(30 / duration) {
                    if ring.trim(now: clock).frames != 1440 - packet * duration * 48 {
                        failures.append("audio latency control dropped a normal 30 ms burst")
                    }
                    ring.pull(output, frames: duration * 48)
                    if UnsafeBufferPointer(start: output, count: duration * 48 * 2).contains(where: { $0 != 0.5 }) {
                        failures.append("audio latency control inserted silence in a normal burst")
                    }
                    clock += UInt64(duration) * 1_000_000
                }
            }
            output.deallocate()
            ring.discard()
            if ring.trim().frames != 0 { failures.append("audio waiting-for-peer discard failed") }
            do {
                let frames = duration * 48
                let encoder = try StreamAudioCodec(channels: 2, frames: frames, bitrate: 96_000)
                let decoder = try StreamAudioCodec(channels: 2, frames: frames, bitrate: 0, decode: true)
                let samples = (0..<(frames * 2)).map { Float(sin(Double($0 / 2) * 0.05) * 0.2) }
                let encoded = try samples.withUnsafeBytes { try encoder.convert($0.baseAddress!, bytes: $0.count) }
                let padded = try StreamOpusFraming.packet(encoded, selfDelimited: false, paddedSize: 96_000 * duration / 8000 + 32)
                let decoded = try padded.withUnsafeBytes { try decoder.convert($0.baseAddress!, bytes: $0.count) }
                if decoded.count != frames * 8 { failures.append("audio Opus \(duration) ms decoded wrong frame count") }
            } catch { failures.append("audio Opus \(duration) ms: \(error)") }
        }
        // Verify 2-segment contiguous ring push/pull across the 24,000-frame wrap boundary.
        do {
            let wrapRing = StreamAudioRing(channels: 2, packetDurationMs: 5)
            let positions: [UInt8] = [3, 4]
            let firstPush = (0..<(18_000 * 2)).map { Float($0 % 997) / 1000.0 }
            let firstOut = UnsafeMutablePointer<Float>.allocate(capacity: 15_000 * 2)
            defer { firstOut.deallocate() }
            firstPush.withUnsafeBufferPointer { s in
                positions.withUnsafeBufferPointer { wrapRing.push(s.baseAddress!, frames: 18_000, rate: 48_000, positions: $0) }
            }
            wrapRing.pull(firstOut, frames: 15_000) // readIndex = 15,000*2, remaining = 3,000 frames
            let secondPush = (0..<(14_000 * 2)).map { Float(($0 + 7) % 887) / 1000.0 }
            secondPush.withUnsafeBufferPointer { s in
                positions.withUnsafeBufferPointer { wrapRing.push(s.baseAddress!, frames: 14_000, rate: 48_000, positions: $0) }
            } // write wraps past 24,000 across two segments
            let wrapOut = UnsafeMutablePointer<Float>.allocate(capacity: 17_500 * 2)
            defer { wrapOut.deallocate() }
            wrapRing.pull(wrapOut, frames: 17_500) // 17,000 valid (3k tail + 14k wrapped) + 500 zero frames
            let expectedValid = Array(firstPush[(15_000 * 2)...]) + secondPush
            for i in expectedValid.indices where wrapOut[i] != expectedValid[i] {
                failures.append("audio ring wraparound sample mismatch at \(i)")
                break
            }
            for i in expectedValid.count..<(17_500 * 2) where wrapOut[i] != 0 {
                failures.append("audio ring wraparound failed to zero-pad underflow tail")
                break
            }
        }
        for (speaker, side) in [(UInt8(12), 0), (13, 1), (30, 0), (31, 1)] {
            let ring = StreamAudioRing(channels: 2, packetDurationMs: 5)
            var sample: Float = 0.5
            var position = speaker
            withUnsafePointer(to: &sample) { sample in
                withUnsafePointer(to: &position) { ring.push(sample, frames: 1, rate: 48_000, positions: UnsafeBufferPointer(start: $0, count: 1)) }
            }
            let output = UnsafeMutablePointer<Float>.allocate(capacity: 2)
            ring.pull(output, frames: 1)
            if output[side] <= 0 || output[1 - side] != 0 { failures.append("audio downmix routes speaker \(speaker) to the wrong side") }
            output.deallocate()
        }
        do {
            let fec = try StreamAudioFEC()
            for i in 0..<6 {
                if UInt(bitPattern: fec.shards[i]!) & 63 != 0 { failures.append("audio FEC shard \(i) is not 64-byte aligned") }
            }
            let original = (0..<4).map { shard in Data((0..<128).map { UInt8(truncatingIfNeeded: shard * 63 + $0) }) }
            for i in 0..<4 { try fec.store(original[i], index: i) }
            try fec.encode(bytes: 128)
            fec.shards[0]!.update(repeating: 0, count: 128); fec.shards[2]!.update(repeating: 0, count: 128)
            var marks: [UInt8] = [1, 0, 1, 0, 0, 0]
            var pointers = fec.shards
            if reed_solomon_decode(fec.codec, &pointers, &marks, 6, 128) != 0 { failures.append("audio FEC decode failed") }
            for i in 0..<4 where Data(bytes: fec.shards[i]!, count: 128) != original[i] { failures.append("audio FEC recovered incorrect shard \(i)") }
            let key = Data(0..<16)
            let encryptor = try StreamAudioCrypto.Cryptor(key: key)
            let decryptor = try StreamAudioCrypto.Cryptor(key: key, decrypt: true)
            let cipherScratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 2048)
            let plainScratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 2048)
            defer { cipherScratch.deallocate(); plainScratch.deallocate() }
            for size in [17, 128, 173, 1248] {
                let samplePlain = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 * 29 + 3) })
                for sequence: UInt16 in [0, 1, 65534, 65535, 0, 1] {
                    let expectedEnc = try StreamAudioCrypto.crypt(samplePlain, key: key, keyID: 0xffff_fffe, sequence: sequence)
                    let encLen = try samplePlain.withUnsafeBytes { src in
                        try encryptor.crypt(src.baseAddress!, bytes: size, into: cipherScratch, capacity: 2048,
                                            keyID: 0xffff_fffe, sequence: sequence)
                    }
                    let gotEnc = Data(bytes: cipherScratch, count: encLen)
                    if gotEnc != expectedEnc {
                        failures.append("audio persistent Cryptor encrypt mismatch at seq=\(sequence) size=\(size)")
                    }
                    let decLen = try decryptor.crypt(cipherScratch, bytes: encLen, into: plainScratch, capacity: 2048,
                                                     keyID: 0xffff_fffe, sequence: sequence)
                    if Data(bytes: plainScratch, count: decLen) != samplePlain {
                        failures.append("audio persistent Cryptor decrypt mismatch at seq=\(sequence) size=\(size)")
                    }
                }
            }
            // Verify RFC 6716 writePacket parity for short (< 252) and extended (>= 252) frame sizes.
            for frameLen in [40, 251, 252, 260] {
                let fakeOpus = Data([0xf8] + (0..<frameLen).map { UInt8(truncatingIfNeeded: $0 + 5) })
                for delim in [false, true] {
                    let padded = 320
                    let expected = try StreamOpusFraming.packet(fakeOpus, selfDelimited: delim, paddedSize: padded)
                    let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: padded)
                    defer { scratch.deallocate() }
                    scratch.initialize(repeating: 0xAA, count: padded)
                    let written = try fakeOpus.withUnsafeBytes { src in
                        try StreamOpusFraming.writePacket(src.bindMemory(to: UInt8.self).baseAddress!, count: fakeOpus.count,
                                                          selfDelimited: delim, paddedSize: padded, into: scratch)
                    }
                    if written != padded || Data(bytes: scratch, count: padded) != expected {
                        failures.append("audio writePacket mismatch len=\(frameLen) delim=\(delim)")
                    }
                }
            }
            // Verify 2ch and 8ch direct-to-shard encode -> crypt -> FEC -> recovery -> decode parity across sequence wrap.
            for (channels, encrypted) in [(2, false), (2, true), (8, false), (8, true)] {
                let streams = channels / 2
                let duration = 5
                let frames = duration * 48
                let packetBytes = 224_000 * duration / 8000 + 32
                let testFEC = try StreamAudioFEC()
                let encoders = try (0..<streams).map { _ in try StreamAudioCodec(channels: 2, frames: frames, bitrate: 224_000) }
                let decoders = try (0..<streams).map { _ in try StreamAudioCodec(channels: 2, frames: frames, bitrate: 0, decode: true) }
                let encCryptor = encrypted ? try StreamAudioCrypto.Cryptor(key: key) : nil
                let decCryptor = encrypted ? try StreamAudioCrypto.Cryptor(key: key, decrypt: true) : nil
                let opusBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 16_384)
                let plainBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
                let pairBuf = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
                let pcmOut = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
                defer { opusBuf.deallocate(); plainBuf.deallocate(); pairBuf.deallocate(); pcmOut.deallocate() }
                var expectedPayloads: [Data] = []
                var rawOpusPackets: [[Data]] = []
                var seq: UInt16 = 65_534
                var ts: UInt32 = 100
                var lastFecSize = 0
                for shard in 0..<4 {
                    let pcmIn = (0..<(frames * channels)).map { Float(sin(Double($0 / channels + shard * 31) * 0.04) * 0.25) }
                    let targetShard = testFEC.shards[shard]!
                    let plainDest = encrypted ? plainBuf : targetShard
                    var streamPackets: [Data] = []
                    var referencePlain = Data()
                    try pcmIn.withUnsafeBufferPointer { pcmPtr in
                        for s in 0..<streams {
                            for f in 0..<frames {
                                pairBuf[f * 2] = pcmPtr[f * channels + s * 2]
                                pairBuf[f * 2 + 1] = pcmPtr[f * channels + s * 2 + 1]
                            }
                            let opusBytes = try encoders[s].convert(pairBuf, bytes: frames * 8, into: opusBuf, capacity: 16_384)
                            let opusData = Data(bytes: opusBuf, count: opusBytes)
                            streamPackets.append(opusData)
                            referencePlain.append(try StreamOpusFraming.packet(opusData, selfDelimited: s != streams - 1, paddedSize: packetBytes))
                            try StreamOpusFraming.writePacket(opusBuf, count: opusBytes, selfDelimited: s != streams - 1,
                                                              paddedSize: packetBytes, into: plainDest.advanced(by: s * packetBytes))
                        }
                    }
                    rawOpusPackets.append(streamPackets)
                    let plainBytes = streams * packetBytes
                    if let encCryptor {
                        lastFecSize = try encCryptor.crypt(plainDest, bytes: plainBytes, into: targetShard,
                                                           capacity: testFEC.capacity, keyID: 0x1234_5678, sequence: seq)
                        let refCipher = try StreamAudioCrypto.crypt(referencePlain, key: key, keyID: 0x1234_5678, sequence: seq)
                        expectedPayloads.append(refCipher)
                    } else {
                        lastFecSize = plainBytes
                        expectedPayloads.append(referencePlain)
                    }
                    let pktPtr = testFEC.packetBuffer(dataShard: shard)
                    if pktPtr.advanced(by: 12) != testFEC.shards[shard]! {
                        failures.append("audio data shard prefix offset mismatch")
                    }
                    Self.writeHeader(into: pktPtr, type: 97, sequence: seq, timestamp: ts)
                    if Data(bytes: testFEC.shards[shard]!, count: lastFecSize) != expectedPayloads[shard] {
                        failures.append("audio \(channels)ch enc=\(encrypted) direct shard \(shard) payload mismatch")
                    }
                    seq &+= 1
                    ts &+= UInt32(duration)
                }
                try testFEC.encode(bytes: lastFecSize)
                for i in 0..<2 {
                    let parityPtr = testFEC.packetBuffer(parityShard: i)
                    if parityPtr.advanced(by: 24) != testFEC.shards[4 + i]! {
                        failures.append("audio parity shard prefix offset mismatch")
                    }
                    Self.writeHeader(into: parityPtr, type: 127, sequence: seq &+ UInt16(i), timestamp: 0)
                    let desc = parityPtr.advanced(by: 12)
                    Self.writeHeader(into: desc, type: 97, sequence: seq &- 4, timestamp: ts &- UInt32(duration * 4))
                    desc[0] = UInt8(i)
                }
                // Drop 2 data shards (0 and 3), recover via FEC, decrypt, and verify byte parity + Opus decode.
                testFEC.shards[0]!.update(repeating: 0, count: lastFecSize)
                testFEC.shards[3]!.update(repeating: 0, count: lastFecSize)
                var rsMarks: [UInt8] = [1, 0, 0, 1, 0, 0]
                var rsPtrs = testFEC.shards
                if reed_solomon_decode(testFEC.codec, &rsPtrs, &rsMarks, 6, Int32(lastFecSize)) != 0 {
                    failures.append("audio \(channels)ch enc=\(encrypted) FEC recovery failed")
                }
                for shard in 0..<4 {
                    if Data(bytes: testFEC.shards[shard]!, count: lastFecSize) != expectedPayloads[shard] {
                        failures.append("audio \(channels)ch enc=\(encrypted) recovered shard \(shard) mismatch")
                    }
                    if let decCryptor {
                        let decSeq = UInt16(65_534) &+ UInt16(shard)
                        let decBytes = try decCryptor.crypt(testFEC.shards[shard]!, bytes: lastFecSize, into: plainBuf,
                                                            capacity: 4096, keyID: 0x1234_5678, sequence: decSeq)
                        if decBytes != streams * packetBytes {
                            failures.append("audio \(channels)ch decrypted length mismatch")
                        }
                        if channels == 2 {
                            let pcmBytes = try decoders[0].convert(plainBuf, bytes: decBytes, into: pcmOut, capacity: frames * 8)
                            if pcmBytes != frames * 8 { failures.append("audio 2ch encrypted recovered Opus decode mismatch") }
                        }
                    } else if channels == 2 {
                        let pcmBytes = try decoders[0].convert(testFEC.shards[shard]!, bytes: lastFecSize, into: pcmOut, capacity: frames * 8)
                        if pcmBytes != frames * 8 { failures.append("audio 2ch unencrypted recovered Opus decode mismatch") }
                    }
                    for s in 0..<streams {
                        let pcmBytes = try rawOpusPackets[shard][s].withUnsafeBytes {
                            try decoders[s].convert($0.baseAddress!, bytes: $0.count, into: pcmOut, capacity: frames * 8)
                        }
                        if pcmBytes != frames * 8 { failures.append("audio \(channels)ch stream \(s) decode mismatch") }
                    }
                }
            }
        } catch { failures.append("audio FEC/crypto: \(error)") }
        return failures
    }
}
