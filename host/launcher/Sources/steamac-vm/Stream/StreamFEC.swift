import CNanors
import Foundation

enum StreamFEC {
    private static let initialized: Void = { reed_solomon_init() }()
    static func initialize() { _ = initialized }
}

/// GameStream protects complete datagrams, including RTP and NV headers, with nanors.
/// Parity headers are patched afterwards; the client restores those fields after recovery.
final class StreamVideoPacketizer {
    fileprivate final class Slab {
        var bytes: UnsafeMutableRawPointer?
        var byteCapacity = 0
        func ensure(byteCount: Int) -> UnsafeMutableRawPointer {
            if bytes == nil || byteCapacity < byteCount {
                bytes?.deallocate()
                bytes = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
                byteCapacity = byteCount
            }
            return bytes!
        }
        deinit { bytes?.deallocate() }
    }

    final class Block {
        let dataCount: Int
        let parityCount: Int
        let size: Int
        let stride: Int
        let bytes: UnsafeMutableRawPointer
        private let slab: Slab
        var count: Int { dataCount + parityCount }
        init(dataCount: Int, parityCount: Int, size: Int) {
            self.dataCount = dataCount; self.parityCount = parityCount; self.size = size
            stride = (size + 63) & ~63
            let slab = Slab()
            bytes = slab.ensure(byteCount: stride * (dataCount + parityCount))
            bytes.initializeMemory(as: UInt8.self, repeating: 0, count: stride * (dataCount + parityCount))
            self.slab = slab
        }
        fileprivate init(dataCount: Int, parityCount: Int, size: Int, slab: Slab) {
            self.dataCount = dataCount; self.parityCount = parityCount; self.size = size
            stride = (size + 63) & ~63
            bytes = slab.ensure(byteCount: stride * (dataCount + parityCount))
            self.slab = slab
        }
        func pointer(_ index: Int) -> UnsafeMutablePointer<UInt8> {
            bytes.advanced(by: index * stride).assumingMemoryBound(to: UInt8.self)
        }
    }
    private var sequence: UInt32 = 0
    private var codecs: [Int: OpaquePointer] = [:]
    private var slabs: [Slab] = []

    private func acquireSlab(index: Int) -> Slab {
        while slabs.count <= index { slabs.append(Slab()) }
        if !isKnownUniquelyReferenced(&slabs[index]) { slabs[index] = Slab() }
        return slabs[index]
    }

    private func codec(data: Int, parity: Int) throws -> OpaquePointer {
        StreamFEC.initialize()
        let key = data << 8 | parity
        if let existing = codecs[key] { return existing }
        guard let created = reed_solomon_new(Int32(data), Int32(parity)) else {
            throw StreamError("Cannot create video Reed-Solomon codec (\(data)+\(parity))")
        }
        codecs[key] = created
        return created
    }
    deinit { for codec in codecs.values { reed_solomon_release(codec) } }

    private static func fecParameters(data: Int, minimum: Int) -> (parity: Int, percentage: Int) {
        let maximumParity = max(0, 255 - data)
        let minimum = min(minimum, maximumParity)
        let minimumPercentage = minimum > 0 ? ((minimum - 1) * 100 / data + 1) : 0
        let maximumPercentage = min(255, maximumParity * 100 / data)
        let percentage = min(max(20, minimumPercentage), maximumPercentage)
        return ((data * percentage + 99) / 100, percentage)
    }
    private static func little(_ value: UInt32, _ p: UnsafeMutablePointer<UInt8>) {
        p[0] = UInt8(truncatingIfNeeded: value); p[1] = UInt8(truncatingIfNeeded: value >> 8)
        p[2] = UInt8(truncatingIfNeeded: value >> 16); p[3] = UInt8(truncatingIfNeeded: value >> 24)
    }
    private static func big(_ value: UInt32, _ p: UnsafeMutablePointer<UInt8>) {
        p[0] = UInt8(truncatingIfNeeded: value >> 24); p[1] = UInt8(truncatingIfNeeded: value >> 16)
        p[2] = UInt8(truncatingIfNeeded: value >> 8); p[3] = UInt8(truncatingIfNeeded: value)
    }
    private static func readLittle(_ p: UnsafePointer<UInt8>) -> UInt32 {
        UInt32(p[0]) | UInt32(p[1]) << 8 | UInt32(p[2]) << 16 | UInt32(p[3]) << 24
    }

    func packetize(_ frame: Data, keyFrame: Bool, config: StreamVideoConfig,
                   frameIndex: UInt32, timestamp: UInt32) throws -> [Block] {
        var blocks: [Block] = []
        try packetize(frame, keyFrame: keyFrame, config: config, frameIndex: frameIndex, timestamp: timestamp) { block, range in
            if range.lowerBound == 0 {
                blocks.append(block)
            }
        }
        return blocks
    }

    func packetize(_ frame: Data, keyFrame: Bool, config: StreamVideoConfig,
                   frameIndex: UInt32, timestamp: UInt32,
                   emit: (_ block: Block, _ range: Range<Int>) throws -> Void) throws {
        try frame.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var slices: [(UnsafePointer<UInt8>, Int)] = []
            if let base = bytes.baseAddress, bytes.count > 0 {
                slices.append((base, bytes.count))
            }
            try packetize(slices: slices, totalBytes: bytes.count, keyFrame: keyFrame, config: config,
                          frameIndex: frameIndex, timestamp: timestamp, emit: emit)
        }
    }

    /// Streams each block's data shards to `emit` before computing Reed-Solomon parity shards.
    func packetize(slices: [(UnsafePointer<UInt8>, Int)], totalBytes: Int, keyFrame: Bool,
                   config: StreamVideoConfig, frameIndex: UInt32, timestamp: UInt32,
                   emit: (_ block: Block, _ range: Range<Int>) throws -> Void) throws {
        let payloadSize = config.packetSize - 16
        guard payloadSize >= 9, config.packetSize <= 65_491,
              config.minRequiredFecPackets >= 0, config.minRequiredFecPackets <= 254 else {
            throw StreamError("Invalid video packet/FEC configuration")
        }
        let total = totalBytes + 8
        // An eight-bit percentage cannot express four parity shards for one data shard.
        // Zero-padding an extra data shard keeps the negotiated minimum representable.
        let minimumData = config.minRequiredFecPackets > 0 ? (config.minRequiredFecPackets - 1) * 100 / 255 + 1 : 1
        let dataCount = max((total + payloadSize - 1) / payloadSize, minimumData)
        guard dataCount <= 4 * 1023 else {
            log("stream: dropping video frame \(frameIndex): \(dataCount) data shards exceeds the 4092-shard wire limit")
            return
        }
        // Large frames retain four balanced blocks, reducing parity to the GF(256) limit.
        // With more than 255 data shards in a block, the client reassembles without FEC.
        let dataPerProtectedBlock = 255 * 100 / 120
        let blockCount = min(4, (dataCount + dataPerProtectedBlock - 1) / dataPerProtectedBlock)
        let lastSize = UInt32((total - 1) % payloadSize + 1)
        var header: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
            1, 0, 0, keyFrame ? 2 : 1,
            UInt8(truncatingIfNeeded: lastSize),
            UInt8(truncatingIfNeeded: lastSize >> 8),
            UInt8(truncatingIfNeeded: lastSize >> 16),
            UInt8(truncatingIfNeeded: lastSize >> 24)
        )
        var firstDataIndex = 0
        try withUnsafeBytes(of: &header) { h in
            let headerBytes = h.bindMemory(to: UInt8.self).baseAddress!
            var sliceIndex = 0
            var sliceOffset = 0
            func copyNext(_ count: Int, into dst: UnsafeMutablePointer<UInt8>) {
                var remaining = count
                var dstOffset = 0
                while remaining > 0 && sliceIndex < slices.count {
                    let slice = slices[sliceIndex]
                    let avail = slice.1 - sliceOffset
                    if avail <= 0 {
                        sliceIndex += 1
                        sliceOffset = 0
                        continue
                    }
                    let take = min(remaining, avail)
                    dst.advanced(by: dstOffset).update(from: slice.0.advanced(by: sliceOffset), count: take)
                    dstOffset += take
                    sliceOffset += take
                    remaining -= take
                    if sliceOffset == slice.1 {
                        sliceIndex += 1
                        sliceOffset = 0
                    }
                }
                if remaining > 0 {
                    dst.advanced(by: dstOffset).initialize(repeating: 0, count: remaining)
                }
            }
            for blockIndex in 0..<blockCount {
                let count = dataCount / blockCount + (blockIndex < dataCount % blockCount ? 1 : 0)
                let fec = Self.fecParameters(data: count, minimum: config.minRequiredFecPackets)
                let slab = acquireSlab(index: blockIndex)
                let block = Block(dataCount: count, parityCount: fec.parity, size: config.packetSize + 16, slab: slab)
                let multi = UInt8(blockIndex << 4 | (blockCount - 1) << 6)
                for index in 0..<count {
                    let p = block.pointer(index)
                    p.initialize(repeating: 0, count: 32)
                    p[0] = 0x90
                    p[2] = UInt8(truncatingIfNeeded: sequence >> 8); p[3] = UInt8(truncatingIfNeeded: sequence)
                    Self.big(timestamp, p.advanced(by: 4))
                    Self.little(sequence << 8, p.advanced(by: 16))
                    Self.little(frameIndex, p.advanced(by: 20))
                    p[24] = 1 | (index == 0 ? 4 : 0) | (index == count - 1 ? 2 : 0)
                    p[26] = 0x10; p[27] = multi
                    Self.little(UInt32(index << 12 | count << 22 | fec.percentage << 4), p.advanced(by: 28))
                    let offset = (firstDataIndex + index) * payloadSize
                    let length = max(0, min(payloadSize, total - offset))
                    var written = 0
                    if offset < 8 {
                        let n = min(8 - offset, length)
                        p.advanced(by: 32).update(from: headerBytes.advanced(by: offset), count: n)
                        written = n
                    }
                    if length > written {
                        copyNext(length - written, into: p.advanced(by: 32 + written))
                    }
                    if 32 + length < block.size {
                        p.advanced(by: 32 + length).initialize(repeating: 0, count: block.size - 32 - length)
                    }
                    sequence &+= 1
                }
                // Transmit systematic data shards immediately without waiting for RS parity encoding.
                try emit(block, 0..<count)
                if fec.parity > 0 {
                    let rs = try codec(data: count, parity: fec.parity)
                    let status = withUnsafeTemporaryAllocation(of: UnsafeMutablePointer<UInt8>?.self, capacity: block.count) { pointers in
                        for index in 0..<block.count { pointers[index] = block.pointer(index) }
                        return reed_solomon_encode(rs, pointers.baseAddress!, Int32(block.count), Int32(block.size))
                    }
                    guard status == 0 else {
                        throw StreamError("Video FEC encoding failed")
                    }
                    for index in count..<block.count {
                        let p = block.pointer(index)
                        p[0] = 0x90; p[1] = 0
                        p[2] = UInt8(truncatingIfNeeded: sequence >> 8); p[3] = UInt8(truncatingIfNeeded: sequence)
                        Self.little(frameIndex, p.advanced(by: 20))
                        p[27] = multi
                        Self.little(UInt32(index << 12 | count << 22 | fec.percentage << 4), p.advanced(by: 28))
                        sequence &+= 1
                    }
                    try emit(block, count..<block.count)
                }
                firstDataIndex += count
            }
        }
    }

    static func selfCheck() -> [String] {
        do {
            var config = StreamVideoConfig(width: 1920, height: 1080, fps: 60, bitrateKbps: 20000, packetSize: 1024,
                minRequiredFecPackets: 3, codec: .h264, fullRange: false, colorspace: 1, maxReferenceFrames: 1, slicesPerFrame: 1)
            let packetizer = StreamVideoPacketizer()
            // Exercise every block count, a short last packet, and RTP sequence wrap.
            packetizer.sequence = 65_530
            for (size, minimum) in [(1, 0), (1, 3), (1, 4), (1, 12), (1, 183), (999, 3), (1000, 3),
                                     (210_000, 3), (300_000, 3), (510_000, 3), (800_000, 3),
                                     (950_000, 3), (1_100_000, 3), (4 * 1023 * 1008 - 8, 3)] {
                config.minRequiredFecPackets = minimum
                var frame = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 * 37 + 11) })
                if size >= 5 { frame.replaceSubrange(0..<5, with: [0, 0, 0, 1, 0x65]) }
                let blocks = try packetizer.packetize(frame, keyFrame: true, config: config, frameIndex: 3, timestamp: 90_000)
                guard blocks.count <= 4 else { throw StreamError("Too many FEC blocks") }
                guard blocks.allSatisfy({
                    let parameters = fecParameters(data: $0.dataCount, minimum: minimum)
                    let wireInfo = readLittle($0.pointer(0).advanced(by: 28))
                    return $0.dataCount <= 1023 && $0.parityCount == parameters.parity
                        && ($0.parityCount == 0 || $0.count <= 255)
                        && Int(wireInfo >> 22) == $0.dataCount
                        && Int((wireInfo >> 4) & 255) == parameters.percentage
                }) else { throw StreamError("Invalid video FEC shard limits or wire metadata") }
                for loss in [0, 1, 2] {
                    var rebuilt = Data()
                    for (blockIndex, original) in blocks.enumerated() {
                        let block = Block(dataCount: original.dataCount, parityCount: original.parityCount, size: original.size)
                        block.bytes.copyMemory(from: original.bytes, byteCount: original.stride * original.count)
                        var marks = [UInt8](repeating: 0, count: block.count)
                        let drops = block.parityCount == 0 || loss == 0 ? 0 : (loss == 1 ? 1 : block.parityCount)
                        // Spread losses over data and parity, including the first data packet.
                        let order = Array(stride(from: 0, to: block.count, by: 2)) + Array(stride(from: 1, to: block.count, by: 2))
                        let indices = order.prefix(drops)
                        for index in indices {
                            marks[index] = 1
                            block.pointer(index).initialize(repeating: 0, count: block.size)
                        }
                        // The client converts the RTP sequence to host order before FEC.
                        for index in 0..<block.count where marks[index] == 0 {
                            let p = block.pointer(index)
                            let first = p[2]; p[2] = p[3]; p[3] = first
                        }
                        if drops > 0 {
                            let rs = try packetizer.codec(data: block.dataCount, parity: block.parityCount)
                            var pointers: [UnsafeMutablePointer<UInt8>?] = (0..<block.count).map { block.pointer($0) }
                            guard reed_solomon_decode(rs, &pointers, &marks, Int32(block.count), Int32(block.size)) == 0 else {
                                throw StreamError("Video FEC recovery failed")
                            }
                        }
                        for index in 0..<block.dataCount {
                            let p = block.pointer(index)
                            if marks[index] != 0 {
                                // Like RtpVideoQueue: these fields were overwritten on parity packets.
                                Self.little(3, p.advanced(by: 20))
                                p[27] = UInt8(blockIndex << 4 | (blocks.count - 1) << 6)
                            }
                            guard p[24] == original.pointer(index)[24],
                                  readLittle(p.advanced(by: 16)) == readLittle(original.pointer(index).advanced(by: 16)),
                                  p[27] == UInt8(blockIndex << 4 | (blocks.count - 1) << 6) else {
                                throw StreamError("Recovered video packet headers differ")
                            }
                            rebuilt.append(p.advanced(by: 32), count: config.packetSize - 16)
                        }
                    }
                    let lastPayloadSize = rebuilt.withUnsafeBytes { readLittle($0.bindMemory(to: UInt8.self).baseAddress!.advanced(by: 4)) }
                    guard rebuilt[0] == 1, rebuilt[3] == 2,
                          lastPayloadSize == UInt32((frame.count + 7) % (config.packetSize - 16) + 1),
                          rebuilt.subdata(in: 8..<(8 + frame.count)) == frame else {
                        throw StreamError("Recovered video frame differs (\(size) bytes, loss case \(loss))")
                    }
                }
            }
            let oversized = Data(repeating: 0, count: 4 * 1023 * 1008 - 7)
            guard try packetizer.packetize(oversized, keyFrame: true, config: config, frameIndex: 4, timestamp: 90_000).isEmpty else {
                throw StreamError("Oversized video frame was not dropped")
            }
            let smallFrame = Data([0, 0, 0, 1, 0x41] + (0..<635).map { UInt8(truncatingIfNeeded: $0 * 29) })
            for size in [25, 127, 1023, 1408, 1409, 65_491] {
                config.packetSize = size
                let blocks = try packetizer.packetize(smallFrame, keyFrame: false, config: config, frameIndex: 5, timestamp: 0)
                var rebuilt = Data()
                for block in blocks {
                    guard block.size == size + 16, block.size <= 65_507 else { throw StreamError("Invalid video datagram size") }
                    let rs = try packetizer.codec(data: block.dataCount, parity: block.parityCount)
                    var pointers: [UnsafeMutablePointer<UInt8>?] = (0..<block.count).map { block.pointer($0) }
                    var marks = [UInt8](repeating: 0, count: block.count)
                    marks[0] = 1
                    block.pointer(0).initialize(repeating: 0, count: block.size)
                    guard reed_solomon_decode(rs, &pointers, &marks, Int32(block.count), Int32(block.size)) == 0 else {
                        throw StreamError("Video FEC recovery failed at packetSize \(size)")
                    }
                    for index in 0..<block.dataCount { rebuilt.append(block.pointer(index).advanced(by: 32), count: size - 16) }
                }
                guard rebuilt[3] == 1, rebuilt.subdata(in: 8..<(8 + smallFrame.count)) == smallFrame else {
                    throw StreamError("Video frame differs at packetSize \(size)")
                }
            }
            // Verify 4-slab recycling, header/tail zeroing over dirty slab memory, and retained-block isolation.
            let reusePacketizer = StreamVideoPacketizer()
            var reuseConfig = StreamVideoConfig(width: 1920, height: 1080, fps: 60, bitrateKbps: 20000, packetSize: 1024,
                minRequiredFecPackets: 3, codec: .h264, fullRange: false, colorspace: 1, maxReferenceFrames: 1, slicesPerFrame: 1)
            let fourBlockFrame = Data((0..<800_000).map { UInt8(truncatingIfNeeded: $0 * 19 + 7) })
            func packetizeAndDrop(_ frame: Data, keyFrame: Bool, frameIndex: UInt32, dirty: Bool) throws -> [UnsafeMutableRawPointer] {
                let blocks = try reusePacketizer.packetize(frame, keyFrame: keyFrame, config: reuseConfig, frameIndex: frameIndex, timestamp: 1000)
                return blocks.map { block in
                    if dirty { block.bytes.initializeMemory(as: UInt8.self, repeating: 0xA5, count: block.stride * block.count) }
                    return block.bytes
                }
            }
            let firstPtrs = try packetizeAndDrop(fourBlockFrame, keyFrame: true, frameIndex: 10, dirty: true)
            guard firstPtrs.count == 4 else { throw StreamError("Expected 4 blocks for slab reuse test") }
            let secondPtrs = try packetizeAndDrop(fourBlockFrame, keyFrame: false, frameIndex: 11, dirty: true)
            guard secondPtrs == firstPtrs else { throw StreamError("Video FEC 4-slab pool did not recycle all 4 slabs") }
            let smallDirtyFrame = Data((0..<1234).map { UInt8(truncatingIfNeeded: $0 * 31 + 3) })
            reuseConfig.minRequiredFecPackets = 12
            do {
                let blocks = try reusePacketizer.packetize(smallDirtyFrame, keyFrame: false, config: reuseConfig, frameIndex: 12, timestamp: 2500)
                guard blocks.count == 1, blocks[0].bytes == firstPtrs[0] else {
                    throw StreamError("Video FEC slab 0 was not recycled for smaller frame")
                }
                let block = blocks[0]
                for idx in 0..<block.dataCount {
                    let p = block.pointer(idx)
                    guard p[1] == 0, p[25] == 0, (8..<16).allSatisfy({ p[$0] == 0 }) else {
                        throw StreamError("Stale byte leaked into recycled video packet header")
                    }
                    let offset = idx * (reuseConfig.packetSize - 16)
                    let len = max(0, min(reuseConfig.packetSize - 16, smallDirtyFrame.count + 8 - offset))
                    if 32 + len < block.size {
                        guard (32 + len..<block.size).allSatisfy({ p[$0] == 0 }) else {
                            throw StreamError("Stale byte leaked into recycled short-packet tail")
                        }
                    }
                }
                let rs = try reusePacketizer.codec(data: block.dataCount, parity: block.parityCount)
                var pointers: [UnsafeMutablePointer<UInt8>?] = (0..<block.count).map { block.pointer($0) }
                var marks = [UInt8](repeating: 0, count: block.count)
                marks[0] = 1
                marks[block.dataCount - 1] = 1
                block.pointer(0).initialize(repeating: 0, count: block.size)
                block.pointer(block.dataCount - 1).initialize(repeating: 0, count: block.size)
                for i in 0..<block.count where marks[i] == 0 {
                    let p = block.pointer(i)
                    let first = p[2]; p[2] = p[3]; p[3] = first
                }
                guard reed_solomon_decode(rs, &pointers, &marks, Int32(block.count), Int32(block.size)) == 0 else {
                    throw StreamError("Video FEC decode failed on recycled dirty slab")
                }
                var rebuilt = Data()
                for i in 0..<block.dataCount { rebuilt.append(block.pointer(i).advanced(by: 32), count: reuseConfig.packetSize - 16) }
                guard rebuilt.subdata(in: 8..<(8 + smallDirtyFrame.count)) == smallDirtyFrame else {
                    throw StreamError("Recovered recycled-slab video frame differs")
                }
            }
            reuseConfig.minRequiredFecPackets = 3
            let held = try reusePacketizer.packetize(fourBlockFrame, keyFrame: true, config: reuseConfig, frameIndex: 13, timestamp: 3000)
            let snapshot0 = Data(bytes: held[0].bytes, count: held[0].size)
            let whileHeld = try reusePacketizer.packetize(smallDirtyFrame, keyFrame: false, config: reuseConfig, frameIndex: 14, timestamp: 4500)
            guard whileHeld[0].bytes != held[0].bytes,
                  Data(bytes: held[0].bytes, count: held[0].size) == snapshot0 else {
                throw StreamError("Retained FEC block aliased across concurrent packetize")
            }

            // Verify streaming slice emission sends data shards before parity and matches Data packetize().
            let partA = Data([0, 0, 0, 1, 0x67] + (0..<700).map { UInt8(truncatingIfNeeded: $0 * 13) })
            let partB = Data([0, 0, 0, 1, 0x68] + (0..<4200).map { UInt8(truncatingIfNeeded: $0 * 29 + 3) })
            let combined = partA + partB
            let streamRef = StreamVideoPacketizer()
            streamRef.sequence = 500
            let refBlocks = try streamRef.packetize(combined, keyFrame: true, config: reuseConfig, frameIndex: 77, timestamp: 12345)
            let streamTest = StreamVideoPacketizer()
            streamTest.sequence = 500
            var emittedRanges: [(Int, Int)] = []
            var gotBlocks: [Block] = []
            try partA.withUnsafeBytes { ra in
                try partB.withUnsafeBytes { rb in
                    let a = ra.bindMemory(to: UInt8.self).baseAddress!
                    let b = rb.bindMemory(to: UInt8.self).baseAddress!
                    try streamTest.packetize(slices: [(a, partA.count), (b, partB.count)],
                                             totalBytes: combined.count, keyFrame: true,
                                             config: reuseConfig, frameIndex: 77, timestamp: 12345) { block, range in
                        emittedRanges.append((range.lowerBound, range.upperBound))
                        if range.lowerBound == 0 {
                            if block.parityCount > 0 {
                                let p0 = block.pointer(block.dataCount)
                                guard readLittle(p0.advanced(by: 20)) != 77 else {
                                    throw StreamError("Parity shard populated before data emission completed")
                                }
                            }
                            gotBlocks.append(block)
                        }
                    }
                }
            }
            guard emittedRanges.count == 2,
                  emittedRanges[0].0 == 0, emittedRanges[0].1 == refBlocks[0].dataCount,
                  emittedRanges[1].0 == refBlocks[0].dataCount, emittedRanges[1].1 == refBlocks[0].count,
                  gotBlocks.count == refBlocks.count else {
                throw StreamError("Data-first FEC emit order mismatch: \(emittedRanges)")
            }
            for i in 0..<refBlocks[0].count {
                guard Data(bytes: gotBlocks[0].pointer(i), count: refBlocks[0].size)
                    == Data(bytes: refBlocks[0].pointer(i), count: refBlocks[0].size) else {
                    throw StreamError("Multi-slice streaming FEC shard \(i) differs from Data path")
                }
            }
            return []
        } catch { return [String(describing: error)] }
    }
}
