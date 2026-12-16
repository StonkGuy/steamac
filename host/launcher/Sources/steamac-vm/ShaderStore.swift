import Combine
import Darwin
import Foundation

/// The shader store (host/shader-store, libsteamac_shader_store.dylib in Frameworks): translated and
/// compiled shaders of every graphics path in one place, one budget (Settings > Shaders), evicted
/// by last use. Opened in the VM process before the Vulkan drivers start: they find its C functions
/// with dlsym(RTLD_DEFAULT, ...) and keep their own caches when it is missing or not open. The game
/// in focus is reported so its entries are counted to it.
///
/// STEAMAC_SHADER_STORE_DIR replaces the directory (A/B runs, tests); the default is
/// ~/Library/Caches/<defaults domain>/shader-store, so a separate STEAMAC_DEFAULTS_DOMAIN gets a
/// separate store as well as separate settings.
enum ShaderStore {
    struct Stats: Sendable {
        var entries: UInt64 = 0
        var bytes: UInt64 = 0
        var budget: UInt64 = 0
        var hits: UInt64 = 0
        var misses: UInt64 = 0
        var puts: UInt64 = 0
        var evicted: UInt64 = 0
        var corrupt: UInt64 = 0
    }

    /// Explicit byte layout matching `host/shader-store/include/steamac_shader_store.h`
    /// without assuming Swift struct field ordering.
    enum CABI {
        static let statsSize = 64
        static let appUsageStride = 24
        static let nsUsageStride = 88
        static let nsNameMax = 65

        static func decodeStats(from ptr: UnsafeRawPointer) -> Stats {
            Stats(
                entries: ptr.load(fromByteOffset: 0, as: UInt64.self),
                bytes: ptr.load(fromByteOffset: 8, as: UInt64.self),
                budget: ptr.load(fromByteOffset: 16, as: UInt64.self),
                hits: ptr.load(fromByteOffset: 24, as: UInt64.self),
                misses: ptr.load(fromByteOffset: 32, as: UInt64.self),
                puts: ptr.load(fromByteOffset: 40, as: UInt64.self),
                evicted: ptr.load(fromByteOffset: 48, as: UInt64.self),
                corrupt: ptr.load(fromByteOffset: 56, as: UInt64.self)
            )
        }

        static func decodeAppUsage(from ptr: UnsafeRawPointer) -> (app: Int, usage: Usage) {
            (
                Int(ptr.load(fromByteOffset: 0, as: UInt32.self)),
                Usage(
                    entries: ptr.load(fromByteOffset: 8, as: UInt64.self),
                    bytes: ptr.load(fromByteOffset: 16, as: UInt64.self)
                )
            )
        }

        static func decodeNamespaceUsage(from ptr: UnsafeRawPointer) -> (namespace: String, usage: Usage) {
            let nameBytes = UnsafeRawBufferPointer(start: ptr, count: nsNameMax)
            let end = nameBytes.firstIndex(of: 0) ?? nsNameMax
            let ns = String(decoding: nameBytes.prefix(end), as: UTF8.self)
            return (
                ns,
                Usage(
                    entries: ptr.load(fromByteOffset: 72, as: UInt64.self),
                    bytes: ptr.load(fromByteOffset: 80, as: UInt64.self)
                )
            )
        }
    }

    /// Settings > Shaders "Shader cache size" choices, GB
    static let budgetChoices = [2, 4, 8, 16, 32]
    static let defaultBudgetGiB = 4

    private typealias OpenFn = @convention(c) (UnsafePointer<CChar>, UInt64) -> Int32
    private typealias FlushFn = @convention(c) () -> Int32
    private typealias SetAppFn = @convention(c) (UInt32) -> Void
    private typealias SetBudgetFn = @convention(c) (UInt64) -> Void
    private typealias ClearFn = @convention(c) () -> Int32
    private typealias StatsFn = @convention(c) (UnsafeMutableRawPointer) -> Int32
    private typealias ClearAppFn = @convention(c) (UInt32) -> Int32
    private typealias UsageFn = @convention(c) (UnsafeMutableRawPointer?, Int) -> Int64

    private struct Symbols: Sendable {
        let setApp: SetAppFn?
        let setBudget: SetBudgetFn?
        let clear: ClearFn?
        let clearApp: ClearAppFn?
        let stats: StatsFn?
        let flush: FlushFn?
        let usageByApp: UsageFn?
        let usageByNamespace: UsageFn?
    }

    static let defaultAppCapacity = 64
    static let defaultNamespaceCapacity = 16

    private static let stateLock = NSLock()
    nonisolated(unsafe) private static var _library: UnsafeMutableRawPointer?
    nonisolated(unsafe) private static var _symbols: Symbols?
    nonisolated(unsafe) private static var _isOpen = false
    nonisolated(unsafe) private static var _directory: String?

    static var isOpen: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isOpen
    }

    /// The directory of the open store (nil before open / when it failed)
    static var directory: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _directory
    }

    /// Mesa's own shader cache, written only by KosmicKrisp before the store (1.10 and older):
    /// removed once the store is open
    static let legacyMesaCache = NSHomeDirectory() + "/.cache/mesa_shader_cache"
    private static let legacyRemovedKey = "shaderStoreRemovedLegacyMesaCache"

    private static func lookup<T>(_ handle: UnsafeMutableRawPointer, _ name: String, _: T.Type) -> T? {
        guard let p = dlsym(handle, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    private static func currentSymbols() -> Symbols? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isOpen ? _symbols : nil
    }

    static func defaultDirectory(domain: String) -> String {
        if let dir = ProcessInfo.processInfo.environment["STEAMAC_SHADER_STORE_DIR"], !dir.isEmpty { return dir }
        return NSHomeDirectory() + "/Library/Caches/" + domain + "/shader-store"
    }

    /// Loads the bundled library (RTLD_GLOBAL, for the drivers' dlsym) and opens the store
    static func open(settings: LauncherSettings) {
        guard let frameworks = Bundle.main.privateFrameworksPath else { return }
        let path = frameworks + "/libsteamac_shader_store.dylib"
        guard FileManager.default.fileExists(atPath: path) else {
            log("shader store: \(path) not bundled; the Vulkan drivers keep their own caches")
            return
        }
        guard let handle = dlopen(path, RTLD_NOW | RTLD_GLOBAL) else {
            let err = dlerror().map { String(cString: $0) } ?? "unknown error"
            log("shader store: cannot load \(path): \(err)")
            return
        }
        let dir = defaultDirectory(domain: LauncherSettings.domain)
        let budget = UInt64(max(1, settings.shaderCacheGiB)) << 30
        guard let open = lookup(handle, "steamac_store_open", OpenFn.self),
              dir.withCString({ open($0, budget) }) == 0 else {
            dlclose(handle)
            log("shader store: cannot open \(dir); the Vulkan drivers keep their own caches")
            return
        }
        let resolved = Symbols(
            setApp: lookup(handle, "steamac_store_set_app", SetAppFn.self),
            setBudget: lookup(handle, "steamac_store_set_budget", SetBudgetFn.self),
            clear: lookup(handle, "steamac_store_clear", ClearFn.self),
            clearApp: lookup(handle, "steamac_store_clear_app", ClearAppFn.self),
            stats: lookup(handle, "steamac_store_stats", StatsFn.self),
            flush: lookup(handle, "steamac_store_flush", FlushFn.self),
            usageByApp: lookup(handle, "steamac_store_usage_by_app_cached", UsageFn.self)
                ?? lookup(handle, "steamac_store_usage_by_app", UsageFn.self),
            usageByNamespace: lookup(handle, "steamac_store_usage_by_namespace_cached", UsageFn.self)
                ?? lookup(handle, "steamac_store_usage_by_namespace", UsageFn.self)
        )
        stateLock.lock()
        _library = handle
        _symbols = resolved
        _isOpen = true
        _directory = dir
        stateLock.unlock()

        let s = stats()
        log("shader store: \(dir), \(s.entries) entries, \(megabytes(s.bytes)) of \(settings.shaderCacheGiB) GB")
        removeLegacyMesaCache(settings: settings)
    }

    static func setApp(_ appid: Int?) {
        currentSymbols()?.setApp?(UInt32(clamping: appid ?? 0))
    }

    static func setBudget(gib: Int) {
        currentSymbols()?.setBudget?(UInt64(max(1, gib)) << 30)
    }

    @discardableResult
    static func clear() -> Bool {
        guard let fn = currentSymbols()?.clear else { return false }
        let ok = fn() == 0
        log(ok ? "shader store: cleared" : "shader store: clear failed")
        return ok
    }

    /// Removes the entries a game used last (0: those used outside a game)
    @discardableResult
    static func clear(app: Int) -> Bool {
        guard let fn = currentSymbols()?.clearApp else { return false }
        let ok = fn(UInt32(clamping: app)) == 0
        log(ok ? "shader store: cleared the shaders of app \(app)" : "shader store: failed to clear app \(app)")
        return ok
    }

    struct Usage: Hashable, Sendable {
        var entries: UInt64
        var bytes: UInt64
    }

    /// By the game that used them last (0: Steam, gamescope and other use outside a game), largest first
    static func usageByApp() -> [(app: Int, usage: Usage)] {
        guard let fn = currentSymbols()?.usageByApp else { return [] }
        return fetchRows(initialCapacity: defaultAppCapacity, stride: CABI.appUsageStride, fetch: { fn($0, $1) }) { p in
            CABI.decodeAppUsage(from: p)
        }
    }

    /// By namespace (graphics path and format), largest first
    static func usageByNamespace() -> [(namespace: String, usage: Usage)] {
        guard let fn = currentSymbols()?.usageByNamespace else { return [] }
        return fetchRows(initialCapacity: defaultNamespaceCapacity, stride: CABI.nsUsageStride, fetch: { fn($0, $1) }) { p in
            CABI.decodeNamespaceUsage(from: p)
        }
    }

    /// Single-call pre-sized buffer read with resize retry when the store holds more entries than `initialCapacity`.
    static func fetchRows<T>(
        initialCapacity: Int,
        stride: Int,
        fetch: (UnsafeMutableRawPointer?, Int) -> Int64,
        _ decode: (UnsafeRawPointer) -> T
    ) -> [T] {
        guard stride > 0 else { return [] }
        var capacity = max(1, initialCapacity)
        for attempt in 0..<4 {
            let (byteCount, overflow) = capacity.multipliedReportingOverflow(by: stride)
            guard !overflow, byteCount > 0 else { return [] }
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 8)
            buffer.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
            let total = Int(fetch(buffer, capacity))
            if total <= 0 {
                buffer.deallocate()
                return []
            }
            if total <= capacity || attempt == 3 {
                let count = min(total, capacity)
                let rows = (0..<count).map { decode(UnsafeRawPointer(buffer + $0 * stride)) }
                buffer.deallocate()
                return rows
            }
            buffer.deallocate()
            capacity = total
        }
        return []
    }

    static func stats() -> Stats {
        guard let fn = currentSymbols()?.stats else { return Stats() }
        let buf = UnsafeMutableRawPointer.allocate(byteCount: CABI.statsSize, alignment: 8)
        defer { buf.deallocate() }
        buf.initializeMemory(as: UInt8.self, repeating: 0, count: CABI.statsSize)
        _ = fn(buf)
        return CABI.decodeStats(from: UnsafeRawPointer(buf))
    }

    /// Commits pending writes quietly (used after UI budget updates without logging session summary).
    static func flushQuiet() {
        _ = currentSymbols()?.flush?()
    }

    /// Commits what is queued (the guest shuts down; the VM process ends with _exit, which skips
    /// atexit) and logs the session's counts
    static func flush() {
        guard let syms = currentSymbols() else { return }
        let ok = syms.flush?() == 0
        let s = stats()
        log("shader store: \(ok ? "" : "flush failed; ")\(s.hits) hits, \(s.misses) misses, \(s.puts) written, \(s.evicted) evicted, \(s.corrupt) corrupt; \(megabytes(s.bytes)) in \(s.entries) entries")
    }

    /// Background telemetry & mutation controller for Settings > Shaders: keeps all SQLite / FFI
    /// calls on a serial `.utility` queue and coalesces overlapping refresh requests.
    @MainActor
    final class ShadersModel: ObservableObject {
        struct Backend: Sendable {
            var stats: @Sendable () -> Stats
            var usageByApp: @Sendable () -> [(app: Int, usage: Usage)]
            var usageByNamespace: @Sendable () -> [(namespace: String, usage: Usage)]
            var clear: @Sendable () -> Bool
            var clearApp: @Sendable (Int) -> Bool
            var setBudget: @Sendable (Int) -> Void

            static let live = Backend(
                stats: { ShaderStore.stats() },
                usageByApp: { ShaderStore.usageByApp() },
                usageByNamespace: { ShaderStore.usageByNamespace() },
                clear: { ShaderStore.clear() },
                clearApp: { ShaderStore.clear(app: $0) },
                setBudget: { ShaderStore.setBudget(gib: $0); ShaderStore.flushQuiet() }
            )
        }

        @Published private(set) var stats = Stats()
        @Published private(set) var apps: [(app: Int, usage: Usage)] = []
        @Published private(set) var paths: [(namespace: String, usage: Usage)] = []
        @Published private(set) var isMutating = false

        private let backend: Backend
        private let queue = DispatchQueue(label: "steamac.shader-store.ui", qos: .utility)
        private var refreshInFlight = false
        private var refreshPending = false
        private var active = true
        private var generation: UInt64 = 0

        init(backend: Backend = .live) {
            self.backend = backend
        }

        func refresh() {
            active = true
            if refreshInFlight {
                refreshPending = true
                return
            }
            refreshInFlight = true
            let gen = generation
            let backend = self.backend
            queue.async { [weak self] in
                let snapshot = (backend.stats(), backend.usageByApp(), backend.usageByNamespace())
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.refreshInFlight = false
                    if gen == self.generation {
                        self.stats = snapshot.0
                        self.apps = snapshot.1
                        self.paths = snapshot.2
                    }
                    let pending = self.refreshPending
                    self.refreshPending = false
                    if pending && self.active {
                        self.refresh()
                    }
                }
            }
        }

        func stop() {
            active = false
            refreshPending = false
        }

        func clear() {
            mutate { _ = $0.clear() }
        }

        func clear(app: Int) {
            mutate { _ = $0.clearApp(app) }
        }

        func setBudget(gib: Int) {
            mutate { $0.setBudget(gib) }
        }

        private func mutate(_ work: @escaping @Sendable (Backend) -> Void) {
            generation &+= 1
            let gen = generation
            refreshPending = false
            isMutating = true
            let backend = self.backend
            queue.async { [weak self] in
                work(backend)
                let snapshot = (backend.stats(), backend.usageByApp(), backend.usageByNamespace())
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if gen == self.generation {
                        self.isMutating = false
                        self.stats = snapshot.0
                        self.apps = snapshot.1
                        self.paths = snapshot.2
                    }
                }
            }
        }
    }

    static func megabytes(_ bytes: UInt64) -> String {
        bytes >= 1 << 30 ? String(format: "%.1f GB", Double(bytes) / Double(1 << 30))
            : String(format: "%.0f MB", Double(bytes) / Double(1 << 20))
    }

    private static let sizeFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .memory  // binary, as the budget choices (4 GB = 4 GiB)
        f.allowedUnits = [.useMB, .useGB]
        return f
    }()

    /// For Settings: in the user's language and number format ("43 МБ", "4 ГБ")
    static func displaySize(_ bytes: UInt64) -> String {
        sizeFormatter.string(fromByteCount: Int64(clamping: bytes))
    }

    private static func removeLegacyMesaCache(settings: LauncherSettings) {
        guard !settings.defaults.bool(forKey: legacyRemovedKey) else { return }
        settings.defaults.set(true, forKey: legacyRemovedKey)
        guard FileManager.default.fileExists(atPath: legacyMesaCache) else { return }
        DispatchQueue.global(qos: .utility).async {
            do {
                try FileManager.default.removeItem(atPath: legacyMesaCache)
                log("shader store: removed the old Mesa shader cache \(legacyMesaCache)")
            } catch {
                log("shader store: cannot remove the old Mesa shader cache \(legacyMesaCache): \(error)")
            }
        }
    }
}
