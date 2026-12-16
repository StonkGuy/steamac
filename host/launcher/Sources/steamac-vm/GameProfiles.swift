import AppKit
import Combine
import Foundation
import SwiftUI

/// Host-only driver choice is deliberately absent from the guest payload.
struct GameProfile: Codable, Equatable {
    var gfx: String?
    var driver: String?
    var env = ""
    var dxmtUpscale: Double?
    var dxmtMaxFps: Int?

    static let dxmtUpscalePresets: [Double] = [1.25, 1.33, 1.5, 2.0]
    static let dxmtMaxFpsPresets: [Int] = [30, 40, 60, 90, 120]

    static func validDXMTUpscale(_ v: Double) -> Bool { v.isFinite && v > 1.0 && v <= 2.0 }
    static func validDXMTMaxFps(_ v: Int) -> Bool { (1...240).contains(v) }
    static func sanitizedGfx(_ v: String?) -> String? { v == "dxmt" || v == "vulkan" ? v : nil }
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
    static func showsRetinaUpscaleWarning(profile: GameProfile, retinaResolution: Bool, renderScale: Double) -> Bool {
        profile.gfx == "dxmt" && profile.dxmtUpscale != nil && retinaResolution && renderScale >= 1
    }

    var isDefault: Bool {
        gfx == nil && driver == nil && env.isEmpty
    }

    init(gfx: String? = nil, driver: String? = nil, env: String = "",
         dxmtUpscale: Double? = nil, dxmtMaxFps: Int? = nil) {
        self.gfx = Self.sanitizedGfx(gfx)
        self.driver = driver
        self.env = env
        self.dxmtUpscale = Self.sanitizedDXMTUpscale(dxmtUpscale)
        self.dxmtMaxFps = Self.sanitizedDXMTMaxFps(dxmtMaxFps)
    }
    /// Every field is optional in the stored JSON: a profile without launch words (or written by
    /// hand, `defaults write … profile.<appid>`) must not be dropped.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        gfx = Self.sanitizedGfx(try c.decodeIfPresent(String.self, forKey: .gfx))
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
        let graphics = gfx == "dxmt" ? "DXMT" : "Vulkan"
        let driverName = driver.flatMap(LauncherSettings.VulkanDriver.init(rawValue:))?.name
        let upscale = gfx == "dxmt" ? dxmtUpscale.map { String(localized: "MetalFX \(Self.formatUpscale($0))") } : nil
        let fps = gfx == "dxmt" ? dxmtMaxFps.map { String(localized: "\($0) FPS") } : nil
        return ([graphics] + (driverName.map { [$0] } ?? []) + (upscale.map { [$0] } ?? [])
            + (fps.map { [$0] } ?? []) + (env.isEmpty ? [] : [env])).joined(separator: " · ")
    }

    static let securityText = String(localized: "Games use DXMT only when their profile selects it. Their D3D11 and D3D10 draw through DXMT directly with the Mac's Metal using native ARM64EC Proton when installed, or Proton 10.0 (x86-64) otherwise; games with Default graphics stay on Vulkan. DXMT has compatibility gaps, including no D3D11 stream output. Allowing DXMT takes effect on the next VM start. Security risk: while on, programs in SteamOS can run code on the Mac with your user's rights. The executor runs inside the VM process and trusts the guest; a fault can stop the VM.")
    static func selfCheck() -> [String] {
        var failures: [String] = []
        if sanitizedEnv("DXVK_A=1 PROTON_B=2 DXVK_A=3 BAD=secret WINE_X=$(id)") != "DXVK_A=3 PROTON_B=2" { failures.append("profiles: env canonicalization") }
        for value in ["PATH=/tmp", "LD_PRELOAD=/tmp/evil.so", "DXVK_A=%command%", "DXVK_A=$(id)", "DXVK_A=1\nWINE_B=2", "DXVK_A=" + String(repeating: "A", count: 1020)] {
            if validEnv(value) { failures.append("profiles: accepted invalid env") }
        }
        if !validEnv("VKD3D_CONFIG=dxr;dxr11 MTL_HUD_ENABLED=1 DXMT_CONFIG=d3d11.preferredMaxFrameRate=120 PROTON_EAC_RUNTIME=/path/to/eac FEX_TSO=0 MANGOHUD=1 WINEDLLOVERRIDES=d3d11=n")
            || !validEnv("") { failures.append("profiles: valid env rejected") }
        if sanitizedGfx("bogus") != nil || sanitizedGfx("dxmt") != "dxmt" || sanitizedGfx("vulkan") != "vulkan" {
            failures.append("profiles: sanitizedGfx mismatch")
        }
        if formatUpscale(1.5) != "1.5×" || formatUpscale(1.25) != "1.25×"
            || formatUpscale(1.001) == "1.0×" || formatUpscale(1.001) == "1.00×" {
            failures.append("profiles: formatUpscale mismatch")
        }
        let data = Data(#"{"recommended":{"driver":"moltenvk","gfx":"vulkan","env":null,"installs":2,"sessions":3,"ratings":{"well":2,"issues":0,"unplayable":0,"no_start":0},"fps_avg_median":29,"launch_rate":1}}"#.utf8)
        if (try? JSONDecoder().decode(GameRecommendation.Response.self, from: data).recommended?.profile) != GameProfile(gfx: "vulkan", driver: "moltenvk") { failures.append("profiles: recommendation decoding") }
        let progress = BootProgress()
        var event: GuestGameEvent?
        progress.onGameEvent = { event = $0 }
        progress.guestLine("game-gfx 42 dxmt")
        if event != .gfx(appid: 42, gfx: "dxmt") { failures.append("profiles: game-gfx parsing") }
        progress.guestLine("game-gfx 42 unknown")
        if event != .gfx(appid: 42, gfx: "dxmt") { failures.append("profiles: invalid gfx accepted") }
        for v in dxmtUpscalePresets where !validDXMTUpscale(v) { failures.append("profiles: upscale preset \(v) rejected") }
        for v in [1.0, 0.5, -1.5, 2.01, Double.nan, Double.infinity] where validDXMTUpscale(v) {
            failures.append("profiles: invalid upscale \(v) accepted")
        }
        for fps in dxmtMaxFpsPresets + [1, 240] where !validDXMTMaxFps(fps) { failures.append("profiles: fps \(fps) rejected") }
        for fps in [0, -60, 241] where validDXMTMaxFps(fps) { failures.append("profiles: invalid fps \(fps) accepted") }
        if let encoded = try? JSONEncoder().encode(GameProfile(gfx: "dxmt", dxmtUpscale: 1.5, dxmtMaxFps: 60)),
           let decoded = try? JSONDecoder().decode(GameProfile.self, from: encoded) {
            if decoded != GameProfile(gfx: "dxmt", dxmtUpscale: 1.5, dxmtMaxFps: 60) {
                failures.append("profiles: dxmt upscale/fps round-trip mismatch")
            }
        } else {
            failures.append("profiles: dxmt upscale/fps encode/decode failed")
        }
        let invalidJSON = Data(#"{"gfx":"dxmt","dxmtUpscale":1.0,"dxmtMaxFps":300}"#.utf8)
        if (try? JSONDecoder().decode(GameProfile.self, from: invalidJSON)) != GameProfile(gfx: "dxmt") {
            failures.append("profiles: out-of-range dxmt fields not sanitized on decode")
        }
        let dxmtRec = Data(#"{"recommended":{"driver":"moltenvk","gfx":"dxmt","env":null,"dxmt_upscale":1.5,"dxmt_fps":60}}"#.utf8)
        if (try? JSONDecoder().decode(GameRecommendation.Response.self, from: dxmtRec).recommended?.profile)
            != GameProfile(gfx: "dxmt", driver: "moltenvk", dxmtUpscale: 1.5, dxmtMaxFps: 60) {
            failures.append("profiles: dxmt recommendation decoding")
        }
        let vkRec = Data(#"{"recommended":{"driver":"moltenvk","gfx":"vulkan","env":null,"dxmt_upscale":1.5,"dxmt_fps":60}}"#.utf8)
        if (try? JSONDecoder().decode(GameRecommendation.Response.self, from: vkRec).recommended?.profile)
            != GameProfile(gfx: "vulkan", driver: "moltenvk") {
            failures.append("profiles: vulkan recommendation kept dxmt fields")
        }
        if let payload = GameProfileController.payloadData(for: [
            894020: GameProfile(gfx: "dxmt", dxmtUpscale: 1.5, dxmtMaxFps: 60),
            570: GameProfile(gfx: "vulkan", dxmtUpscale: 1.5, dxmtMaxFps: 60),
            12: GameProfile(env: "PROTON_LOG=1", dxmtUpscale: 2.0, dxmtMaxFps: 90),
        ]),
           let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
           let games = json["games"] as? [String: [String: Any]] {
            if games["894020"]?["dxmt_upscale"] as? Double != 1.5 || games["894020"]?["dxmt_fps"] as? Int != 60 {
                failures.append("profiles: payload missing dxmt_upscale/dxmt_fps for dxmt")
            }
            if games["570"]?["dxmt_upscale"] != nil || games["570"]?["dxmt_fps"] != nil {
                failures.append("profiles: payload encoded dxmt fields for vulkan")
            }
            if games["12"]?["dxmt_upscale"] != nil || games["12"]?["dxmt_fps"] != nil {
                failures.append("profiles: payload encoded dxmt fields without gfx=dxmt")
            }
        } else {
            failures.append("profiles: payloadData serialization failed")
        }
        if GameProfile(gfx: "vulkan", dxmtUpscale: 1.5, dxmtMaxFps: 60).summary != "Vulkan" {
            failures.append("profiles: vulkan summary included dxmt fields")
        }
        if !showsRetinaUpscaleWarning(profile: GameProfile(gfx: "dxmt", dxmtUpscale: 1.5), retinaResolution: true, renderScale: 1.0)
            || showsRetinaUpscaleWarning(profile: GameProfile(gfx: "dxmt", dxmtUpscale: 1.5), retinaResolution: true, renderScale: 0.75)
            || showsRetinaUpscaleWarning(profile: GameProfile(gfx: "dxmt"), retinaResolution: true, renderScale: 1.0)
            || showsRetinaUpscaleWarning(profile: GameProfile(gfx: "vulkan", dxmtUpscale: 1.5), retinaResolution: true, renderScale: 1.0) {
            failures.append("profiles: retina upscale warning condition mismatch")
        }
        return failures
    }
}

struct GameRecommendation: Decodable {
    let driver: String
    let gfx: String
    let env: String?
    let dxmtUpscale: Double?
    let dxmtMaxFps: Int?
    enum CodingKeys: String, CodingKey {
        case driver, gfx, env
        case dxmtUpscale = "dxmt_upscale"
        case dxmtMaxFps = "dxmt_fps"
    }
    var profile: GameProfile {
        let isDXMT = gfx == "dxmt"
        return GameProfile(gfx: gfx, driver: driver, env: GameProfile.sanitizedEnv(env ?? ""),
                           dxmtUpscale: isDXMT ? dxmtUpscale : nil,
                           dxmtMaxFps: isDXMT ? dxmtMaxFps : nil)
    }
    var usable: Bool {
        guard let choice = LauncherSettings.VulkanDriver(rawValue: driver) else { return false }
        return ["dxmt", "vulkan"].contains(gfx) && choice.unavailableReason == nil
    }
    struct Response: Decodable { let recommended: GameRecommendation? }
}

/// Lifetime is one Games tab opening. A lookup sends the appid and this Mac's limits to the
/// statistics service, so it runs only when the player asks for it (Get Recommendation), never
/// on its own; a failed lookup can be asked for again.
final class GameRecommendations: ObservableObject {
    enum State { case loading, unavailable, found(GameRecommendation) }
    @Published private(set) var rows: [Int: State] = [:]
    private var generation = UUID()
    func reset() { generation = UUID(); rows = [:] }
    func fetch(_ appid: Int) {
        if case .loading = rows[appid] { return }
        guard let base = ProcessInfo.processInfo.environment[GameStatsStore.urlEnv].flatMap(URL.init(string:))
                ?? (Bundle.main.object(forInfoDictionaryKey: "SteamacGameStatsURL") as? String).flatMap(URL.init(string:)),
              var c = URLComponents(url: base.appendingPathComponent("v1/games/\(appid)"), resolvingAgainstBaseURL: false) else {
            rows[appid] = .unavailable; return
        }
        let mac = GameStatsMac.current
        c.queryItems = [URLQueryItem(name: "max_ram_gb", value: String(mac.ramGB))]
            + (mac.gpuCores.map { [URLQueryItem(name: "max_gpu_cores", value: String($0))] } ?? [])
            + (mac.pcores.map { [URLQueryItem(name: "max_pcores", value: String($0))] } ?? [])
        guard let url = c.url else { rows[appid] = .unavailable; return }
        rows[appid] = .loading
        let generation = generation
        URLSession.shared.dataTask(with: url) { [weak self] data, response, _ in
            let result = data.flatMap { try? JSONDecoder().decode(GameRecommendation.Response.self, from: $0).recommended }
            DispatchQueue.main.async {
                guard self?.generation == generation else { return }
                if let result, (response as? HTTPURLResponse)?.statusCode == 200 { self?.rows[appid] = .found(result) }
                else { self?.rows[appid] = .unavailable }
            }
        }.resume()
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
    private var lastSentData: Data?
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
            ready?(); self?.connected()
            if let self, let id = Supervisor.profileLaunchAppID { _ = self.port.send("launch \(id)") }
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
                self?.lastSentData = nil
                self?.promptedPayload = nil
            default: break
            }
        }
        subscription = settings.$profiles.dropFirst().debounce(for: .milliseconds(350), scheduler: DispatchQueue.main).sink { [weak self] _ in self?.send() }
    }

    private func connected() {
        guard !agentUp else { return }
        agentUp = true
        send()
    }
    struct Payload: Encodable {
        struct Profile: Encodable {
            let gfx: String?
            let env: String?
            let dxmt_upscale: Double?
            let dxmt_fps: Int?
        }
        let v = 1
        let games: [String: Profile]
    }
    static func payloadData(for profiles: [Int: GameProfile]) -> Data? {
        let games = profiles.reduce(into: [String: Payload.Profile]()) { result, entry in
            let gfx = GameProfile.sanitizedGfx(entry.value.gfx)
            let env = GameProfile.sanitizedEnv(entry.value.env)
            let isDXMT = gfx == "dxmt"
            let upscale = isDXMT ? GameProfile.sanitizedDXMTUpscale(entry.value.dxmtUpscale) : nil
            let fps = isDXMT ? GameProfile.sanitizedDXMTMaxFps(entry.value.dxmtMaxFps) : nil
            if gfx != nil || !env.isEmpty {
                result[String(entry.key)] = .init(gfx: gfx, env: env.isEmpty ? nil : env,
                                                  dxmt_upscale: upscale, dxmt_fps: fps)
            }
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(Payload(games: games))
    }
    private func send() {
        guard agentUp, let data = Self.payloadData(for: settings.profiles) else { return }
        if lastSentData != data {
            lastSentData = data
            promptedPayload = nil
        }
        port.send("profiles " + data.base64EncodedString())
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
        let raw = settings.profile(for: appid).driver ?? settings.vulkanDriver.rawValue
        guard appid > 0, !offeredGames.contains(appid), alert == nil, prompt == nil,
              let driver = LauncherSettings.VulkanDriver(rawValue: raw), driver != options.vulkanDriver,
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
