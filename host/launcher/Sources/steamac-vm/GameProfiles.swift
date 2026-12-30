import AppKit
import Combine
import Foundation
import SwiftUI

extension GuestGraphicsPath {
    var name: String {
        switch self {
        case .vulkan: return "Vulkan"
        case .dxmt: return "DXMT"
        case .gptk: return "GPTK"
        }
    }

    var symbol: String {
        switch self {
        case .vulkan: return "cube"
        case .dxmt: return "bolt.fill"
        case .gptk: return "hammer.fill"
        }
    }

    func displayName(driver: LauncherSettings.VulkanDriver) -> String {
        switch self {
        case .vulkan: return "Vulkan · " + driver.name
        case .dxmt: return name
        case .gptk: return "GPTK (D3DMetal)"
        }
    }
}

struct GameGraphics: Codable, Equatable {
    let engine: GuestGraphicsPath
    let driver: LauncherSettings.VulkanDriver
}

/// One user choice. Vulkan's two implementations share the same guest wire value.
enum EngineChoice: String, CaseIterable, Identifiable {
    case moltenvk, kosmickrisp, dxmt, gptk

    var id: String { rawValue }
    var driver: LauncherSettings.VulkanDriver? { LauncherSettings.VulkanDriver(rawValue: rawValue) }
    var engine: GuestGraphicsPath { GuestGraphicsPath(rawValue: rawValue) ?? .vulkan }
    var name: String { driver?.name ?? engine.name }
    var symbol: String { self == .kosmickrisp ? "cube.transparent" : engine.symbol }

    init(_ engine: GuestGraphicsPath, driver: LauncherSettings.VulkanDriver) {
        switch engine {
        case .vulkan: self = driver == .kosmickrisp ? .kosmickrisp : .moltenvk
        case .dxmt: self = .dxmt
        case .gptk: self = .gptk
        }
    }
}

/// Host-only driver choice is deliberately absent from the guest payload.
struct GameProfile: Codable, Equatable {
    var gfx: GuestGraphicsPath?
    var driver: String?
    var env = ""
    // Only graphics are eligible for automatic use. Never cache or apply remote launch words here.
    var recommended: GameGraphics?
    var frameGeneration: Bool?
    /// DXMT games only: MetalFX upscaling and the frame rate cap DXMT applies in the guest.
    var dxmtUpscale: Double?
    var dxmtMaxFps: Int?
    var isDefault: Bool {
        gfx == nil && driver == nil && env.isEmpty && recommended == nil && frameGeneration == nil
            && dxmtUpscale == nil && dxmtMaxFps == nil
    }
    /// Before the unified picker, a profile could set only a driver.
    var selectedEngine: GuestGraphicsPath? { gfx ?? (driver == nil ? nil : .vulkan) }

    static let dxmtUpscalePresets: [Double] = [1.25, 1.33, 1.5, 2.0]
    static let dxmtMaxFpsPresets: [Int] = [30, 40, 60, 90, 120]

    static func validDXMTUpscale(_ v: Double) -> Bool { v.isFinite && v > 1.0 && v <= 2.0 }
    static func validDXMTMaxFps(_ v: Int) -> Bool { (1...240).contains(v) }
    static func sanitizedDXMTUpscale(_ v: Double?) -> Double? { v.flatMap { validDXMTUpscale($0) ? $0 : nil } }
    static func sanitizedDXMTMaxFps(_ v: Int?) -> Int? { v.flatMap { validDXMTMaxFps($0) ? $0 : nil } }
    static func formatUpscale(_ v: Double) -> String {
        if abs(v * 10 - (v * 10).rounded()) < 0.0001 {
            return String(format: "%.1f×", v)
        }
        if (v * 100).rounded() > 100 {
            return String(format: "%.2f×", v)
        }
        return String(format: "%.3f×", v)
    }
    static func showsRetinaUpscaleWarning(engine: GuestGraphicsPath, profile: GameProfile, retinaResolution: Bool, renderScale: Double) -> Bool {
        engine == .dxmt && profile.dxmtUpscale != nil && retinaResolution && renderScale >= 1
    }

    init(gfx: GuestGraphicsPath? = nil, driver: String? = nil, env: String = "",
         dxmtUpscale: Double? = nil, dxmtMaxFps: Int? = nil) {
        self.gfx = gfx
        self.driver = driver
        self.env = env
        self.dxmtUpscale = Self.sanitizedDXMTUpscale(dxmtUpscale)
        self.dxmtMaxFps = Self.sanitizedDXMTMaxFps(dxmtMaxFps)
    }
    /// Every field is optional in the stored JSON: a profile without launch words (or written by
    /// hand, `defaults write … profile.<appid>`) must not be dropped.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        gfx = try c.decodeIfPresent(String.self, forKey: .gfx).flatMap(GuestGraphicsPath.init(rawValue:))
        recommended = try c.decodeIfPresent(GameGraphics.self, forKey: .recommended)
        frameGeneration = try c.decodeIfPresent(Bool.self, forKey: .frameGeneration)
        driver = try c.decodeIfPresent(String.self, forKey: .driver)
        env = try c.decodeIfPresent(String.self, forKey: .env) ?? ""
        dxmtUpscale = Self.sanitizedDXMTUpscale(try c.decodeIfPresent(Double.self, forKey: .dxmtUpscale))
        dxmtMaxFps = Self.sanitizedDXMTMaxFps(try c.decodeIfPresent(Int.self, forKey: .dxmtMaxFps))
    }

    private static let word = try! NSRegularExpression(pattern: "^(?:(?:VKD3D|DXVK|PROTON|WINE|MESA|RADV|VK|DXMT|MTL|STEAMAC|FEX|WMTR|EAC|MVK|SDL|MANGOHUD|STEAM_COMPAT|ENABLE|DISABLE)_[A-Z0-9_]*|MANGOHUD|WINEDLLOVERRIDES|WINEDEBUG|WINEESYNC|WINEFSYNC|WINENTSYNC)=[A-Za-z0-9_.,:;+/=-]*$")
    static func validWord(_ text: String) -> Bool {
        guard !text.contains("%command%") else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return word.firstMatch(in: text, range: range)?.range == range
    }
    static func collapsedEnv(_ text: String) -> String {
        text.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }
    static func validEnv(_ text: String) -> Bool {
        text.count <= 1024 && collapsedEnv(text) == text
            && text.split(separator: " ").allSatisfy { validWord(String($0)) }
    }
    /// Matches the service's allowlist, last assignment wins; reports never include rejected words.
    static func sanitizedEnv(_ text: String) -> String {
        var values: [String: String] = [:]
        for word in text.split(separator: " ") where validWord(String(word)) {
            let name = String(word.prefix { $0 != "=" })
            values[name] = String(word)
        }
        var result = ""
        for key in values.keys.sorted() {
            let next = result.isEmpty ? values[key]! : result + " " + values[key]!
            if next.count <= 1024 { result = next }
        }
        return result
    }

    var summary: String {
        let graphics = (gfx ?? .vulkan).name
        let driverName = gfx == .vulkan ? driver.flatMap(LauncherSettings.VulkanDriver.init(rawValue:))?.name : nil
        let upscale = gfx == .dxmt ? dxmtUpscale.map { String(localized: "MetalFX \(Self.formatUpscale($0))") } : nil
        let fps = gfx == .dxmt ? dxmtMaxFps.map { String(localized: "\($0) FPS") } : nil
        return ([graphics, driverName, upscale, fps].compactMap { $0 } + (env.isEmpty ? [] : [env])).joined(separator: " · ")
    }

    static let securityText = String(localized: "DXMT runs D3D10 and D3D11 directly on Metal. Some features, including D3D11 stream output, are unsupported. Security risk: programs in SteamOS can run code on the Mac with your user's rights. The executor runs inside the VM process and trusts the guest; a fault can stop the VM.")
    static func selfCheck() -> [String] {
        var failures: [String] = []
        if sanitizedEnv("DXVK_A=1 PROTON_B=2 DXVK_A=3 BAD=secret WINE_X=$(id)") != "DXVK_A=3 PROTON_B=2" { failures.append("profiles: env canonicalization") }
        for value in ["PATH=/tmp", "LD_PRELOAD=/tmp/evil.so", "DXVK_A=%command%", "DXVK_A=$(id)", "DXVK_A=1\nWINE_B=2", "DXVK_A=" + String(repeating: "A", count: 1020)] {
            if validEnv(value) { failures.append("profiles: accepted invalid env") }
        }
        if !validEnv("VKD3D_CONFIG=dxr;dxr11 MTL_HUD_ENABLED=1 DXMT_CONFIG=d3d11.preferredMaxFrameRate=120 PROTON_EAC_RUNTIME=/path/to/eac FEX_TSO=0 MANGOHUD=1 WINEDLLOVERRIDES=d3d11=n")
            || !validEnv("") { failures.append("profiles: valid env rejected") }
        if (try? JSONDecoder().decode(GameProfile.self, from: Data(#"{"gfx":"bogus","env":"DXVK_A=1"}"#.utf8))) != GameProfile(env: "DXVK_A=1") {
            failures.append("profiles: unknown stored gfx")
        }
        if formatUpscale(1.5) != "1.5×" || formatUpscale(1.25) != "1.25×"
            || formatUpscale(1.001) == "1.0×" || formatUpscale(1.001) == "1.00×" {
            failures.append("profiles: formatUpscale mismatch")
        }
        let data = Data(#"{"recommended":{"driver":"moltenvk","gfx":"vulkan","env":null,"installs":2,"sessions":3,"ratings":{"well":2,"issues":0,"unplayable":0,"no_start":0},"fps_avg_median":29,"launch_rate":1}}"#.utf8)
        if (try? JSONDecoder().decode(GameRecommendation.Response.self, from: data).recommended?.profile) != GameProfile(gfx: .vulkan, driver: "moltenvk") { failures.append("profiles: recommendation decoding") }
        let progress = BootProgress()
        var event: GuestGameEvent?
        progress.onGameEvent = { event = $0 }
        let paths: [(String, GuestGraphicsPath)] = [("dxmt", .dxmt), ("vulkan", .vulkan), ("gptk", .gptk)]
        for (wire, path) in paths {
            progress.guestLine("game-gfx 42 \(wire)")
            if event != .gfx(appid: 42, path: path) { failures.append("profiles: game-gfx parsing for \(wire)") }
        }
        progress.guestLine("game-gfx 42 future-path")
        if event != .gfx(appid: 42, path: nil) { failures.append("profiles: unknown graphics path was not invalidated") }
        for v in dxmtUpscalePresets where !validDXMTUpscale(v) { failures.append("profiles: upscale preset \(v) rejected") }
        for v in [1.0, 0.5, -1.5, 2.01, Double.nan, Double.infinity] where validDXMTUpscale(v) {
            failures.append("profiles: invalid upscale \(v) accepted")
        }
        for fps in dxmtMaxFpsPresets + [1, 240] where !validDXMTMaxFps(fps) { failures.append("profiles: fps \(fps) rejected") }
        for fps in [0, -60, 241] where validDXMTMaxFps(fps) { failures.append("profiles: invalid fps \(fps) accepted") }
        if let encoded = try? JSONEncoder().encode(GameProfile(gfx: .dxmt, dxmtUpscale: 1.5, dxmtMaxFps: 60)),
           let decoded = try? JSONDecoder().decode(GameProfile.self, from: encoded) {
            if decoded != GameProfile(gfx: .dxmt, dxmtUpscale: 1.5, dxmtMaxFps: 60) {
                failures.append("profiles: dxmt upscale/fps round-trip mismatch")
            }
        } else {
            failures.append("profiles: dxmt upscale/fps encode/decode failed")
        }
        let invalidJSON = Data(#"{"gfx":"dxmt","dxmtUpscale":1.0,"dxmtMaxFps":300}"#.utf8)
        if (try? JSONDecoder().decode(GameProfile.self, from: invalidJSON)) != GameProfile(gfx: .dxmt) {
            failures.append("profiles: out-of-range dxmt fields not sanitized on decode")
        }
        if GameProfile(gfx: .vulkan, dxmtUpscale: 1.5, dxmtMaxFps: 60).summary != "Vulkan" {
            failures.append("profiles: vulkan summary included dxmt fields")
        }
        if !showsRetinaUpscaleWarning(engine: .dxmt, profile: GameProfile(gfx: .dxmt, dxmtUpscale: 1.5), retinaResolution: true, renderScale: 1.0)
            || showsRetinaUpscaleWarning(engine: .dxmt, profile: GameProfile(gfx: .dxmt, dxmtUpscale: 1.5), retinaResolution: true, renderScale: 0.75)
            || showsRetinaUpscaleWarning(engine: .dxmt, profile: GameProfile(gfx: .dxmt), retinaResolution: true, renderScale: 1.0)
            || showsRetinaUpscaleWarning(engine: .vulkan, profile: GameProfile(gfx: .vulkan, dxmtUpscale: 1.5), retinaResolution: true, renderScale: 1.0) {
            failures.append("profiles: retina upscale warning condition mismatch")
        }
        return failures
    }
}

struct GameRecommendation: Decodable {
    let driver: String
    let gfx: String
    let env: String?
    var profile: GameProfile { GameProfile(gfx: GuestGraphicsPath(rawValue: gfx), driver: driver, env: GameProfile.sanitizedEnv(env ?? "")) }
    var graphics: GameGraphics? {
        guard let engine = GuestGraphicsPath(rawValue: gfx), engine != .gptk,
              let choice = LauncherSettings.VulkanDriver(rawValue: driver), choice.unavailableReason == nil else { return nil }
        return GameGraphics(engine: engine, driver: choice)
    }
    struct Response: Decodable {
        let recommended: GameRecommendation?
        /// Every rating of the game from Macs within the same My Mac filters (Mac compatibility badge).
        let ratings: MacCompatibility.Ratings?
    }
}

/// Shared by the game lifecycle and Settings. Opening the tab never makes a request.
/// The same answer's ratings feed the game's Mac compatibility badge (`community`; empty for a game
/// the service has no reports of).
final class GameRecommendations: ObservableObject {
    enum State { case loading, unavailable, noMatch, found(GameRecommendation) }
    @Published private(set) var rows: [Int: State] = [:]
    @Published private(set) var community: [Int: MacCompatibility.Ratings] = [:]
    private var requests: [Int: UUID] = [:]
    private var playing: Set<Int> = []

    func reset() {
        requests.removeAll()
        rows = [:]
        community = [:]
        playing.removeAll()
    }

    func forget(_ appid: Int) {
        requests[appid] = nil
        rows[appid] = nil
        community[appid] = nil
    }

    func gameStarted(_ appid: Int, settings: LauncherSettings, store: GameStatsStore) {
        guard settings.shareGameStats, store.games.first(where: { $0.appid == appid })?.sharing != false,
              let base = GameStatsStore.serviceURL else { return }
        playing.insert(appid)
        fetch(appid, settings: settings, base: base)
    }

    func gameEnded(_ appid: Int, settings: LauncherSettings) {
        guard playing.remove(appid) != nil else { return }
        save(appid, settings: settings)
    }

    /// The current process has already chosen its tool. Don't ask to restart Steam during play.
    /// A late response after game-exit saves here too. A failed request preserves the last good choice.
    private func save(_ appid: Int, settings: LauncherSettings) {
        let graphics: GameGraphics?
        switch rows[appid] {
        case .found(let result): graphics = result.graphics
        case .noMatch: graphics = nil
        default: return
        }
        var profile = settings.profile(for: appid)
        guard profile.recommended != graphics else { return }
        profile.recommended = graphics
        settings.setProfile(profile, for: appid)
    }

    func fetch(_ appid: Int, settings: LauncherSettings, base: URL? = GameStatsStore.lookupURL) {
        if case .loading = rows[appid] { return }
        guard let base,
              var c = URLComponents(url: base.appendingPathComponent("v1/games/\(appid)"), resolvingAgainstBaseURL: false) else {
            rows[appid] = .unavailable; return
        }
        let mac = GameStatsMac.current
        c.queryItems = [URLQueryItem(name: "max_ram_gb", value: String(mac.ramGB))]
            + (mac.gpuCores.map { [URLQueryItem(name: "max_gpu_cores", value: String($0))] } ?? [])
            + (mac.pcores.map { [URLQueryItem(name: "max_pcores", value: String($0))] } ?? [])
        guard let url = c.url else { rows[appid] = .unavailable; return }
        rows[appid] = .loading
        let request = UUID()
        requests[appid] = request
        URLSession.shared.dataTask(with: URLRequest(url: url, timeoutInterval: 10)) { [weak self, weak settings] data, response, _ in
            let result = data.flatMap { try? JSONDecoder().decode(GameRecommendation.Response.self, from: $0) }
            DispatchQueue.main.async {
                guard let self, let settings, self.requests[appid] == request else { return }
                self.requests[appid] = nil
                let status = (response as? HTTPURLResponse)?.statusCode
                // 404: the service has no reports of this game from Macs like this one.
                if status == 404 { self.community[appid] = MacCompatibility.Ratings() }
                guard status == 200, let result else {
                    self.rows[appid] = .unavailable
                    return
                }
                if let ratings = result.ratings { self.community[appid] = ratings }
                self.rows[appid] = result.recommended.map(State.found) ?? .noMatch
                if !self.playing.contains(appid) { self.save(appid, settings: settings) }
            }
        }.resume()
    }
}

extension LauncherSettings {
    func engineChoice(for appid: Int?) -> EngineChoice? {
        guard let appid else { return gameEngine.map { EngineChoice($0, driver: vulkanDriver) } }
        let profile = profile(for: appid)
        guard let engine = profile.selectedEngine else { return nil }
        return EngineChoice(engine, driver: graphics(for: profile).driver)
    }

    var gptkSelectionIssue: String? {
        if overrides[.gptk] == "--no-gptk" { return String(localized: "GPTK is disabled by --no-gptk.") }
        if bootedGPTK == true { return nil }
        guard gptk else { return String(localized: "GPTK is off. Enable it in engine settings.") }
        return GPTK(framework: gptkFramework).unavailableReason ?? GPTK.restartReason(booted: bootedGPTK)
    }

    func selectEngine(_ choice: EngineChoice?, for appid: Int?) {
        if choice == .gptk && gptkSelectionIssue != nil { return }
        if let appid {
            var profile = profile(for: appid)
            guard profile.gfx != choice?.engine || profile.driver != choice?.driver?.rawValue else { return }
            profile.gfx = choice?.engine
            profile.driver = choice?.driver?.rawValue
            setProfile(profile, for: appid)
        } else {
            guard choice != engineChoice(for: nil) else { return }
            gameEngine = choice?.engine
            if let driver = choice?.driver { vulkanDriver = driver }
            if choice == nil {
                vulkanDriver = .preferred
                defaults.removeObject(forKey: Key.vulkanDriver.rawValue)
            }
        }
    }

    func graphics(for profile: GameProfile) -> GameGraphics {
        let manual = profile.selectedEngine ?? gameEngine
        let recommendation = manual == nil ? profile.recommended : nil
        let engine = manual ?? recommendation?.engine ?? .vulkan
        let override = profile.selectedEngine == .vulkan ? profile.driver.flatMap(VulkanDriver.init(rawValue:)) : nil
        let driver = engine == .vulkan ? (override ?? recommendation?.driver ?? vulkanDriver) : vulkanDriver
        return GameGraphics(engine: engine, driver: driver)
    }

    /// The selection never opens a guest channel. Only this boot's grants can do that.
    func bootEngine(_ engine: GuestGraphicsPath) -> GuestGraphicsPath {
        switch engine {
        case .vulkan: return .vulkan
        case .dxmt: return (bootedDXMT ?? wmtr) ? .dxmt : .vulkan
        case .gptk: return (bootedGPTK ?? gptk) ? .gptk : .vulkan
        }
    }

    func profilePayload() -> Data? {
        struct Payload: Encodable {
            struct Profile: Encodable {
                let gfx: GuestGraphicsPath?
                let env: String?
                let dxmt_upscale: Double?
                let dxmt_fps: Int?
            }
            let v = 1
            let gfx: GuestGraphicsPath?
            let games: [String: Profile]
        }
        let base = bootEngine(gameEngine ?? .vulkan)
        let games = profiles.reduce(into: [String: Payload.Profile]()) { result, entry in
            let engine = bootEngine(graphics(for: entry.value).engine)
            let env = GameProfile.sanitizedEnv(entry.value.env)
            let upscale = engine == .dxmt ? GameProfile.sanitizedDXMTUpscale(entry.value.dxmtUpscale) : nil
            let fps = engine == .dxmt ? GameProfile.sanitizedDXMTMaxFps(entry.value.dxmtMaxFps) : nil
            // steam-dxmt-env reads the DXMT options only from an entry that names the engine.
            let named = engine != base || upscale != nil || fps != nil
            if named || !env.isEmpty {
                result[String(entry.key)] = .init(gfx: named ? engine : nil, env: env.isEmpty ? nil : env,
                                                  dxmt_upscale: upscale, dxmt_fps: fps)
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(Payload(gfx: base == .vulkan ? nil : base, games: games))
    }
}

/// One boot's profile synchronization and user-approved restart offers.
final class GameProfileController {
    private let settings: LauncherSettings
    private let port: ProgressPort
    private let options: Options
    private let window: () -> NSWindow?
    private let restart: () -> Void
    private var subscription: AnyCancellable?
    private var agentUp = false
    private var steamReady = false
    private var pendingLaunch = Supervisor.profileLaunchAppID
    weak var sessions: GameSessionTracker?
    var onLaunch: ((_ appid: Int, _ alreadyRunning: Bool) -> Void)?
    private var lastSentPayload: Data?
    private var promptedPayload: String?
    private var offeredGames: Set<Int> = []
    private var alert: NSAlert?
    private var prompt: NSPanel?

    init(settings: LauncherSettings, progress: BootProgress, port: ProgressPort, options: Options,
         window: @escaping () -> NSWindow?, restart: @escaping () -> Void) {
        self.settings = settings; self.port = port; self.options = options; self.window = window; self.restart = restart
        let cursorReady = progress.onCursorReady
        progress.onCursorReady = { [weak self] in cursorReady?(); self?.connected() }
        let alive = progress.onAlive
        progress.onAlive = { [weak self] ms, load in alive?(ms, load); self?.connected() }
        let ready = progress.onReady
        progress.onReady = { [weak self] in
            ready?()
            guard let self else { return }
            self.connected()
            self.steamReady = true
            if let id = self.pendingLaunch {
                self.pendingLaunch = nil
                self.launch(id)
            }
        }
        progress.onProfilesOK = { [weak self] hash, pending in self?.acknowledged(hash, pending: pending) }
        let event = progress.onGameEvent
        progress.onGameEvent = { [weak self] e in
            event?(e)
            if case .start(let id) = e { self?.offerDriver(id) }
        }
        let focus = progress.onFocus
        progress.onFocus = { [weak self] f in
            focus?(f)
            switch f {
            case .game(let id): self?.offerDriver(id)
            case .sessionEnded:
                self?.agentUp = false
                self?.lastSentPayload = nil
                self?.promptedPayload = nil
            default: break
            }
        }
        subscription = settings.$profiles.combineLatest(settings.$gameEngine).dropFirst()
            .debounce(for: .milliseconds(350), scheduler: DispatchQueue.main).sink { [weak self] _ in self?.send() }
    }

    /// While Steam starts, only the most recently opened shortcut should run.
    func launch(_ id: Int) {
        guard steamReady else { pendingLaunch = id; return }
        // A second rungameid for a running game opens Steam's "Game already running" dialog.
        let running = sessions?.isRunning(id) == true
        if !running {
            send()
            port.send("launch \(id)")
            log("profiles: requested Steam launch \(id)")
        }
        onLaunch?(id, running)
    }

    private func connected() {
        guard !agentUp else { return }
        agentUp = true
        send()
    }
    private func send() {
        guard agentUp, let data = settings.profilePayload(), data != lastSentPayload else { return }
        if port.send("profiles " + data.base64EncodedString()) {
            lastSentPayload = data
            promptedPayload = nil
        }
    }
    private func acknowledged(_ hash: String, pending: Bool) {
        guard pending else {
            promptedPayload = nil
            return
        }
        guard hash != promptedPayload, alert == nil, prompt == nil, window() != nil else { return }
        promptedPayload = hash
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 130),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.title = String(localized: "Game profiles")
        panel.contentView = NSHostingView(rootView: VStack(alignment: .leading, spacing: 18) {
            Text("Restart Steam to apply the game profiles?").font(.headline)
            HStack {
                Spacer()
                Button("Later") { [weak self] in self?.prompt?.close(); self?.prompt = nil }
                Button("Restart Steam") { [weak self] in
                    _ = self?.port.send("restart-steam")
                    self?.prompt?.close(); self?.prompt = nil
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(20))
        prompt = panel
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }
    private func offerDriver(_ appid: Int) {
        let graphics = settings.graphics(for: settings.profile(for: appid))
        let driver = graphics.driver
        guard appid > 0, !offeredGames.contains(appid), alert == nil, prompt == nil,
              graphics.engine == .vulkan, driver != options.vulkanDriver,
              driver.unavailableReason == nil, let window = window() else { return }
        offeredGames.insert(appid)
        let name = settings.gameName(appid) ?? String(appid)
        let a = NSAlert(); alert = a
        a.messageText = String(localized: "Restart the VM with \(driver.name) for \(name)?")
        a.informativeText = LauncherSettings.VulkanDriver.switchNote
        a.addButton(withTitle: String(localized: "Restart")); a.addButton(withTitle: String(localized: "Not now"))
        a.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.alert = nil
            if response == .alertFirstButtonReturn, Supervisor.queueProfileBoot(driver: driver, appid: appid) { self.restart() }
        }
    }
}
