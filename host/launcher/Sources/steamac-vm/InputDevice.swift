import CKrun
import Darwin
import os

struct AbsAxis {
    var min: Int32
    var max: Int32
    var fuzz: Int32 = 0
    var flat: Int32 = 0
    var res: Int32 = 0
}

/// A virtio-input device backed by libkrun's input backend and event source vtables.
/// Events are queued from any thread. The input worker drains them when the pipe is readable.
final class InputDevice {
    let name: String
    let serial: String
    let ids: KrunInputDeviceIds
    let properties: [UInt16]
    let capabilities: [UInt16: [UInt16]]   // EV type -> codes
    let absInfo: [UInt16: AbsAxis]

    private var lock = os_unfair_lock()
    private var queue: [KrunInputEvent]
    private var head = 0
    private var count = 0
    private var active = false
    private var wakeSignaled = false
    private let readFd: Int32
    private let writeFd: Int32
    static let capacity = 4096
    private static let mask = capacity - 1

    init(name: String, serial: String, ids: KrunInputDeviceIds, properties: [UInt16] = [],
         capabilities: [UInt16: [UInt16]], absInfo: [UInt16: AbsAxis] = [:]) {
        precondition(InputDevice.capacity > 0 && (InputDevice.capacity & InputDevice.mask) == 0)
        self.name = name
        self.serial = serial
        self.ids = ids
        self.properties = properties
        self.capabilities = capabilities
        self.absInfo = absInfo
        queue = Array(repeating: KrunInputEvent(), count: InputDevice.capacity)
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { fatal("pipe: \(String(cString: strerror(errno)))") }
        readFd = fds[0]
        writeFd = fds[1]
        for fd in fds {
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
    }

    deinit {
        Darwin.close(readFd)
        Darwin.close(writeFd)
    }

    // MARK: producer side

    @inline(__always)
    private func signalWake() {
        var b: UInt8 = 1
        while true {
            let n = Darwin.write(writeFd, &b, 1)
            if n < 0 && errno == EINTR { continue }
            break
        }
    }

    @inline(__always)
    private func prepareLocked(needed: Int) -> Bool {
        guard active, needed <= InputDevice.capacity else { return false }
        if count + needed > InputDevice.capacity {
            evictForRoom(needed)
            // The protected eviction stopped at a queued release and the batch still does not fit:
            // evict freely rather than drop a batch that may itself carry a release.
            if count + needed > InputDevice.capacity {
                evictGroups(forRoom: needed, protectReleases: false)
            }
        }
        return count + needed <= InputDevice.capacity
    }

    typealias Event = (UInt16, UInt16, Int32)

    /// Pointer motion and individual buttons need no temporary array.
    func send(_ first: Event, _ second: Event? = nil) {
        enqueue(second == nil ? 1 : 2) {
            push(KrunInputEvent(type_: first.0, code: first.1, value: first.2))
            if let second {
                push(KrunInputEvent(type_: second.0, code: second.1, value: second.2))
            }
        }
    }

    func send(_ events: [Event]) {
        guard !events.isEmpty else { return }
        enqueue(events.count) {
            for (type, code, value) in events {
                push(KrunInputEvent(type_: type, code: code, value: value))
            }
        }
    }

    /// Queue a batch of events followed by SYN_REPORT, so SYN groups never get split. Dropped
    /// (whole batch) if the guest driver is not active yet or the queue cannot fit it, but not
    /// before evicting room: a key/button release is never dropped (losing one leaves the guest
    /// thinking the key is still held). Whole older SYN groups that hold no release (relative
    /// motion, key/button presses) are evicted oldest-first; a queued release is never evicted, so
    /// if the oldest group already holds one the batch is dropped rather than split. An incoming
    /// batch whose own release cannot fit evicts without that guarantee instead of dropping it.
    private func enqueue(_ size: Int, _ appendEvents: () -> Void) {
        os_unfair_lock_lock(&lock)
        guard prepareLocked(needed: size + 1) else {
            os_unfair_lock_unlock(&lock)
            return
        }
        let shouldWake = !wakeSignaled
        if shouldWake { wakeSignaled = true }
        appendEvents()
        push(KrunInputEvent(type_: EV.SYN, code: SYN.REPORT, value: 0))
        if shouldWake { signalWake() }
        os_unfair_lock_unlock(&lock)
    }

    /// Free `need` slots in a single pass by dropping the oldest whole SYN groups that hold no
    /// key/button release (relative motion and key/button presses are expendable; a release is not).
    private func evictForRoom(_ need: Int) {
        evictGroups(forRoom: need, protectReleases: true)
    }

    /// Single-pass eviction of oldest whole SYN groups across the ring buffer.
    /// When `protectReleases` is true, stops before any group containing an EV_KEY release
    /// (`value == 0`) or an incomplete trailing group. When false, drops whole groups
    /// unconditionally (clearing any incomplete tail) so an incoming batch can fit.
    private func evictGroups(forRoom need: Int, protectReleases: Bool) {
        let targetRemaining = InputDevice.capacity - need
        guard count > targetRemaining else { return }
        var scanned = 0
        var groupStart = 0
        while scanned < count && (count - groupStart) > targetRemaining {
            let e = queue[(head &+ scanned) & InputDevice.mask]
            scanned += 1
            if protectReleases && e.type_ == EV.KEY && e.value == 0 {
                break
            }
            if e.type_ == EV.SYN && e.code == SYN.REPORT && e.value == 0 {
                groupStart = scanned
            }
        }
        if !protectReleases && (count - groupStart) > targetRemaining {
            count = 0
            head = 0
        } else if groupStart > 0 {
            count -= groupStart
            head = (head &+ groupStart) & InputDevice.mask
        }
    }

    private func push(_ e: KrunInputEvent) {
        queue[(head &+ count) & InputDevice.mask] = e
        count += 1
    }

    // MARK: consumer side (libkrun input worker thread)

    private func setActive(_ active: Bool) {
        os_unfair_lock_lock(&lock)
        self.active = active
        head = 0
        count = 0
        wakeSignaled = false
        drainPipe()
        os_unfair_lock_unlock(&lock)
    }

    private func nextEvent() -> KrunInputEvent? {
        os_unfair_lock_lock(&lock)
        guard count > 0 else {
            wakeSignaled = false
            drainPipe()
            os_unfair_lock_unlock(&lock)
            return nil
        }
        let event = queue[head]
        head = (head &+ 1) & InputDevice.mask
        count -= 1
        if count == 0 && wakeSignaled {
            wakeSignaled = false
            drainPipe()
        }
        os_unfair_lock_unlock(&lock)
        return event
    }

    private func drainPipe() {
        var buf: (
            UInt64, UInt64, UInt64, UInt64,
            UInt64, UInt64, UInt64, UInt64
        ) = (0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &buf) { raw in
            while true {
                let n = Darwin.read(readFd, raw.baseAddress, raw.count)
                if n > 0 { continue }
                if n < 0 && errno == EINTR { continue }
                break
            }
        }
    }

    /// Stream/unit self-check: power-of-2 ring wraparound, single-pass eviction, release protection,
    /// unconditional fallback, and stack pipe drain.
    static func selfCheck() -> [String] {
        var failures: [String] = []
        var checks = 0
        func check(_ ok: Bool, _ name: String) {
            checks += 1
            if !ok { failures.append("InputDevice: \(name)") }
        }
        check(capacity > 0 && (capacity & mask) == 0, "power-of-2 capacity")

        func drainAll(_ dev: InputDevice) -> [(UInt16, UInt16, Int32)] {
            var out: [(UInt16, UInt16, Int32)] = []
            while let e = dev.nextEvent() { out.append((e.type_, e.code, e.value)) }
            return out
        }

        // 1. Advance `head` near capacity end so queued batches wrap across `capacity` via `& mask`.
        let wrapDev = InputDevices.mouse()
        wrapDev.setActive(true)
        for i in 0..<1900 {
            wrapDev.send([(EV.REL, REL.X, Int32(i))]) // 1900 * 2 = 3800 events
        }
        for _ in 0..<3500 {
            _ = wrapDev.nextEvent()
        }
        // Now head == 3500, count == 300. Fill past capacity 4096 across wraparound.
        for i in 0..<1900 {
            wrapDev.send([(EV.REL, REL.Y, Int32(i))]) // +3800 -> crosses 4096 & evicts oldest
        }
        let wrapped = drainAll(wrapDev)
        check(wrapped.count <= capacity && wrapped.count >= 3800, "ring wraparound retains newest groups")
        check(wrapped.last.map { $0 == (EV.SYN, SYN.REPORT, 0) } == true, "wrapped tail ends on SYN_REPORT")
        // Verify pipe was drained on last nextEvent (readFd must yield EAGAIN).
        var probe: UInt8 = 0
        let pr = Darwin.read(wrapDev.readFd, &probe, 1)
        check(pr < 0 && (errno == EAGAIN || errno == EWOULDBLOCK), "drainPipe empties ready fd")

        // 2. Protected single-pass eviction stops before a group containing a release (value == 0).
        let protDev = InputDevices.keyboard()
        protDev.setActive(true)
        // Advance head so this also tests non-zero head wrap.
        for _ in 0..<2500 { protDev.send([(EV.KEY, KEY.A, 1)]) }
        for _ in 0..<5000 { _ = protDev.nextEvent() }
        // Group 0..9: 10 release-free groups (20 events total).
        for i in 0..<10 { protDev.send([(EV.KEY, KEY.B, Int32(i + 1))]) }
        // Group 10: a key release (must be preserved by protected eviction).
        protDev.send([(EV.KEY, KEY.B, 0)])
        // Fill remaining capacity exactly: 4096 - 22 = 4074 slots = 2037 groups of 2.
        for i in 0..<2037 { protDev.send([(EV.KEY, KEY.C, Int32(i + 1))]) }
        check(protDev.count == capacity, "filled to exact capacity")
        // Send a batch needing 11 slots: evicts Groups 0..5 (12 slots), stops well before Group 10.
        protDev.send([(EV.KEY, KEY.D, 1), (EV.KEY, KEY.D, 2), (EV.KEY, KEY.D, 3),
                      (EV.KEY, KEY.D, 4), (EV.KEY, KEY.D, 5), (EV.KEY, KEY.D, 6),
                      (EV.KEY, KEY.D, 7), (EV.KEY, KEY.D, 8), (EV.KEY, KEY.D, 9),
                      (EV.KEY, KEY.D, 10)])
        let protEvents = drainAll(protDev)
        check(protEvents.contains { $0 == (EV.KEY, KEY.B, 0) }, "protected eviction preserves queued release")
        check(protEvents.suffix(11).first.map { $0 == (EV.KEY, KEY.D, 1) } == true, "incoming batch appended intact")
        // Every group in protEvents must be aligned: last event is SYN_REPORT and no orphans.
        let synCount = protEvents.filter { $0 == (EV.SYN, SYN.REPORT, 0) }.count
        check(synCount == 4 + 1 + 2037 + 1, "no SYN group split during protected eviction")

        // 3. Unconditional fallback when release sits at head and batch needs room.
        let fbDev = InputDevices.keyboard()
        fbDev.setActive(true)
        fbDev.send([(EV.KEY, KEY.E, 0)]) // release right at head (2 events)
        for i in 0..<2047 { fbDev.send([(EV.KEY, KEY.F, Int32(i + 1))]) } // +4094 = 4096
        fbDev.send([(EV.KEY, KEY.G, 1), (EV.KEY, KEY.G, 0)]) // needs 3 slots -> drops head release + next group (4 slots)
        let fbEvents = drainAll(fbDev)
        check(fbEvents.count == 4095, "unconditional fallback drops whole groups cleanly")
        let expectedFbHead: [(UInt16, UInt16, Int32)] = [(EV.KEY, KEY.F, 2), (EV.SYN, SYN.REPORT, 0)]
        let expectedFbTail: [(UInt16, UInt16, Int32)] = [(EV.KEY, KEY.G, 1), (EV.KEY, KEY.G, 0), (EV.SYN, SYN.REPORT, 0)]
        check(!fbEvents.contains { $0 == (EV.KEY, KEY.E, 0) }
              && fbEvents.prefix(2).elementsEqual(expectedFbHead, by: ==),
              "fallback drops oldest whole SYN groups in order")
        check(fbEvents.suffix(3).elementsEqual(expectedFbTail, by: ==),
              "incoming release batch admitted")

        // 4. Oversized batch (> capacity) is dropped without wiping queued protected releases.
        let bigDev = InputDevices.keyboard()
        bigDev.setActive(true)
        let oversized = [(UInt16, UInt16, Int32)](repeating: (EV.KEY, KEY.A, 1), count: capacity)
        bigDev.send(oversized) // needed = capacity + 1 > capacity
        check(bigDev.count == 0 && drainAll(bigDev).isEmpty, "oversized batch dropped cleanly on empty queue")
        bigDev.send([(EV.KEY, KEY.A, 0)])
        bigDev.send(oversized)
        let expectedPreserved: [(UInt16, UInt16, Int32)] = [(EV.KEY, KEY.A, 0), (EV.SYN, SYN.REPORT, 0)]
        check(drainAll(bigDev).elementsEqual(expectedPreserved, by: ==),
              "oversized batch preserves queued key release")

        log("input selftest: InputDevice: \(checks) checks, \(failures.isEmpty ? "PASS" : failures.joined(separator: "; "))")
        return failures
    }

    // MARK: config queries (libkrun device thread)

    private static func writeBitmap(_ codes: [UInt16], _ buffer: KrunBytesMut) -> UInt8 {
        guard let buf = buffer.data, let maxCode = codes.max() else { return 0 }
        let bytes = min(Int(maxCode) / 8 + 1, buffer.len, Int(UInt8.max))
        for i in 0..<bytes { buf[i] = 0 }
        for c in codes where Int(c) / 8 < bytes {
            buf[Int(c) / 8] |= UInt8(1 << (c % 8))
        }
        return UInt8(bytes)
    }

    private static func writeString(_ s: String, _ buffer: KrunBytesMut) -> UInt8 {
        guard let buf = buffer.data else { return 0 }
        let bytes = s.utf8.prefix(min(buffer.len, Int(UInt8.max)))
        for (i, b) in bytes.enumerated() { buf[i] = b }
        return UInt8(bytes.count)
    }

    private func queryCapabilities(_ type: UInt8, _ buffer: KrunBytesMut) -> UInt8 {
        if UInt16(type) == EV.REP {
            // Advertise EV_REP (1 zero byte, like QEMU): guest input core does soft autorepeat.
            guard capabilities[EV.REP] != nil, let buf = buffer.data, buffer.len >= 1 else { return 0 }
            buf[0] = 0
            return 1
        }
        guard let codes = capabilities[UInt16(type)] else { return 0 }
        return InputDevice.writeBitmap(codes, buffer)
    }

    private func queryAbs(_ axis: UInt8) -> KrunInputAbsInfo {
        guard let a = absInfo[UInt16(axis)] else { return KrunInputAbsInfo() }
        return KrunInputAbsInfo(min: a.min, max: a.max, fuzz: a.fuzz, flat: a.flat, res: a.res)
    }

    // MARK: C vtables

    private static func dev(_ p: UnsafeMutableRawPointer?) -> InputDevice {
        Unmanaged<InputDevice>.fromOpaque(p!).takeUnretainedValue()
    }

    // libkrun borrows each immutable vtable for the lifetime of its handles.
    private static let backendVtable: UnsafePointer<KrunInputBackendVtable> = {
        let vtable = UnsafeMutablePointer<KrunInputBackendVtable>.allocate(capacity: 1)
        vtable.initialize(to: KrunInputBackendVtable(
            _num_slots: 7, _reserved1: 0, _reserved2: 0,
            drop: { Unmanaged<InputDevice>.fromOpaque($0!).release() },
            device_name: { inst, buf, result, _ in
                result?.pointee = writeString(dev(inst).name, buf)
                return 0
            },
            serial_number: { inst, buf, result, _ in
                result?.pointee = writeString(dev(inst).serial, buf)
                return 0
            },
            device_ids: { inst, ids, _ in
                ids?.pointee = dev(inst).ids
                return 0
            },
            event_capabilities: { inst, type, buf, result, _ in
                result?.pointee = dev(inst).queryCapabilities(type, buf)
                return 0
            },
            abs_info: { inst, axis, info, _ in
                info?.pointee = dev(inst).queryAbs(axis)
                return 0
            },
            properties: { inst, buf, result, _ in
                result?.pointee = writeBitmap(dev(inst).properties, buf)
                return 0
            },
            create_event_source: { inst, _ in
                let device = dev(inst)
                device.setActive(true)
                return krun_vtable_handle_new(UInt32(KRUN_INPUT_EVENT_SOURCE_TYPE_TAG), sourceVtable,
                                              Unmanaged.passRetained(device).toOpaque())
            }
        ))
        return UnsafePointer(vtable)
    }()

    private static let sourceVtable: UnsafePointer<KrunInputEventSourceVtable> = {
        let vtable = UnsafeMutablePointer<KrunInputEventSourceVtable>.allocate(capacity: 1)
        vtable.initialize(to: KrunInputEventSourceVtable(
            _num_slots: 2, _reserved1: 0, _reserved2: 0,
            drop: { inst in
                Unmanaged<InputDevice>.fromOpaque(inst!).takeRetainedValue().setActive(false)
            },
            notification_event: { inst, _ in krun_event_rx_from_fd(dev(inst).readFd, 0, 0) },
            next_event: { inst, present, out, _ in
                let event = dev(inst).nextEvent()
                present?.pointee = event != nil
                if let event { out?.pointee = event }
                return 0
            }
        ))
        return UnsafePointer(vtable)
    }()

    func attach(to devices: KrunMmioDeviceManager) {
        let backend = krun_vtable_handle_new(UInt32(KRUN_INPUT_BACKEND_TYPE_TAG), Self.backendVtable,
                                             Unmanaged.passRetained(self).toOpaque())
        krun_mmio_device_manager_add(devices, krun_input_device_new(backend))
    }
}

// MARK: device definitions

enum InputDevices {
    static let absMax: Int32 = 32767
    static let mouseButtons = [BTN.LEFT, BTN.RIGHT, BTN.MIDDLE, BTN.SIDE, BTN.EXTRA]
    /// joydev treats an ABS_X/ABS_Y device as a joystick unless it looks exactly like an absolute
    /// mouse (EV = SYN|KEY|ABS|MSC|REL, keys exactly LEFT/RIGHT/MIDDLE; see
    /// joydev_dev_is_absolute_mouse()). Side/extra buttons go through the relative mouse instead.
    static let tabletButtons = [BTN.LEFT, BTN.RIGHT, BTN.MIDDLE]
    static let MSC_SCAN: UInt16 = 0x04
    static let wheels = [REL.WHEEL, REL.HWHEEL, REL.WHEEL_HI_RES, REL.HWHEEL_HI_RES]

    static func keyboard() -> InputDevice {
        InputDevice(name: "steamac virtio keyboard", serial: "steamac-kbd",
                    ids: KrunInputDeviceIds(bustype: BUS.VIRTUAL, vendor: 0x1af4, product: 0x0001, version: 1),
                    capabilities: [EV.KEY: Keymap.allCodes, EV.REP: []])
    }

    static func tablet() -> InputDevice {
        InputDevice(name: "steamac virtio tablet", serial: "steamac-tablet",
                    ids: KrunInputDeviceIds(bustype: BUS.VIRTUAL, vendor: 0x1af4, product: 0x0003, version: 1),
                    capabilities: [EV.KEY: tabletButtons, EV.REL: wheels, EV.ABS: [ABS.X, ABS.Y], EV.MSC: [MSC_SCAN]],
                    absInfo: [ABS.X: AbsAxis(min: 0, max: absMax), ABS.Y: AbsAxis(min: 0, max: absMax)])
    }

    static func mouse() -> InputDevice {
        InputDevice(name: "steamac virtio mouse", serial: "steamac-mouse",
                    ids: KrunInputDeviceIds(bustype: BUS.VIRTUAL, vendor: 0x1af4, product: 0x0002, version: 1),
                    capabilities: [EV.KEY: mouseButtons, EV.REL: [REL.X, REL.Y] + wheels])
    }
}
