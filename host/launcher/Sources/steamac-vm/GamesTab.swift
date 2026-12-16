import SwiftUI

/// Settings > Games: the "Share game statistics" switch and every game this Mac has recorded
/// sessions of (GameStatsStore), each with its numbers, the player's optional rating and its own
/// sharing switch.
struct GamesTab: View {
    @EnvironmentObject var settings: LauncherSettings
    @ObservedObject var store = GameStatsStore.shared
    @State private var showWhatIsSent = false
    @StateObject private var recommendations = GameRecommendations()

    private var games: [GameStatsStore.Game] {
        var all = Dictionary(uniqueKeysWithValues: store.games.map { ($0.appid, $0) })
        for game in settings.games {
            if all[game.appid] == nil { all[game.appid] = .init(appid: game.appid, name: game.name) }
            else if all[game.appid]?.name == nil { all[game.appid]?.name = game.name }
        }
        return all.values.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        let games = self.games
        Form {
            Section {
                Toggle(isOn: $settings.shareGameStats) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Share game statistics")
                        Text(verbatim: GameStatsText.summary)
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Text("applies now").font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Button("What Is Sent…") { showWhatIsSent = true }
                        .popover(isPresented: $showWhatIsSent, arrowEdge: .bottom) { GameStatsWhatIsSent() }
                    Spacer()
                    Link("Open Statistics Page", destination: GameStatsStore.pageURL)
                }
                if !store.status.isEmpty {
                    Text(verbatim: store.status).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                if games.isEmpty {
                    Text("Games appear here after you play them in SteamOS.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(games) { game in
                        VStack(alignment: .leading, spacing: 10) {
                            GameStatsRow(game: game, store: store, sharingOn: settings.shareGameStats)
                            GameProfileRow(appid: game.appid, recommendations: recommendations)
                        }
                        .padding(.vertical, 6)
                    }
                }
            } header: {
                Text("Games")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Ratings are optional. Sessions and ratings are uploaded only for games with sharing enabled.")
                    if !games.isEmpty {
                        Text("Recommendations aren't fetched automatically. Get Recommendation and Retry send the game's Steam App ID and this Mac's RAM, GPU core count, and performance core count to the statistics service, even with sharing off.")
                    }
                }
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { recommendations.reset() }
    }
}

private struct GameProfileRow: View {
    @EnvironmentObject var settings: LauncherSettings
    let appid: Int
    @ObservedObject var recommendations: GameRecommendations
    @State private var env = ""
    @State private var showSecurity = false
    private var profile: GameProfile { settings.profile(for: appid) }
    private func change(_ body: (inout GameProfile) -> Void) {
        var value = profile; body(&value); settings.setProfile(value, for: appid)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Graphics", selection: Binding(get: { profile.gfx ?? "" }, set: { value in
                    change {
                        $0.gfx = value.isEmpty ? nil : value
                        if value != "dxmt" {
                            $0.dxmtUpscale = nil
                            $0.dxmtMaxFps = nil
                        }
                    }
                })) {
                    Text("Default").tag("")
                    Text(verbatim: "Vulkan").tag("vulkan")
                    Text(verbatim: "DXMT").tag("dxmt")
                }
                Picker("Vulkan driver", selection: Binding(get: { profile.driver ?? "" }, set: { value in change { $0.driver = value.isEmpty ? nil : value } })) {
                    Text("Default").tag("")
                    ForEach(LauncherSettings.VulkanDriver.allCases.filter { $0.unavailableReason == nil }) { driver in
                        Text(verbatim: driver.name).tag(driver.rawValue)
                    }
                }
            }
            if profile.gfx == "dxmt" {
                HStack {
                    Picker("MetalFX upscale", selection: Binding(
                        get: {
                            guard let v = profile.dxmtUpscale else { return 0 }
                            return GameProfile.dxmtUpscalePresets.first { abs($0 - v) < 0.001 } ?? v
                        },
                        set: { value in change { $0.dxmtUpscale = value > 1 ? value : nil } }
                    )) {
                        Text("Off").tag(0.0)
                        ForEach(GameProfile.dxmtUpscalePresets, id: \.self) { factor in
                            Text(verbatim: GameProfile.formatUpscale(factor)).tag(factor)
                        }
                        if let current = profile.dxmtUpscale,
                           !GameProfile.dxmtUpscalePresets.contains(where: { abs($0 - current) < 0.001 }) {
                            Text(verbatim: GameProfile.formatUpscale(current)).tag(current)
                        }
                    }
                    Picker("Frame rate cap", selection: Binding(
                        get: { profile.dxmtMaxFps ?? 0 },
                        set: { value in change { $0.dxmtMaxFps = value > 0 ? value : nil } }
                    )) {
                        Text("Off").tag(0)
                        ForEach(GameProfile.dxmtMaxFpsPresets, id: \.self) { fps in
                            Text("\(fps) FPS").tag(fps)
                        }
                        if let current = profile.dxmtMaxFps, !GameProfile.dxmtMaxFpsPresets.contains(current) {
                            Text("\(current) FPS").tag(current)
                        }
                    }
                }
                if GameProfile.showsRetinaUpscaleWarning(profile: profile, retinaResolution: settings.retinaResolution, renderScale: settings.renderScale) {
                    Text("Retina resolution with 1.0× render scale leaves little room for MetalFX upscaling; lower the game's resolution or turn Retina resolution off.")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                Text(verbatim: "MetalFX upscale and frame rate cap take effect on the next game launch (D3D11/D3D10 only).")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            let collapsedEnv = GameProfile.collapsedEnv(env)
            TextField("Launch options", text: $env)
                .textFieldStyle(.roundedBorder)
                .onChange(of: env) { _, value in
                    let collapsed = GameProfile.collapsedEnv(value)
                    if GameProfile.validEnv(collapsed) { change { $0.env = collapsed } }
                }
            if !GameProfile.validEnv(collapsedEnv) {
                Text(verbatim: "Use NAME=value words (up to 256 characters). Names must start with VKD3D_, DXVK_, PROTON_, WINE_, MESA_, RADV_, VK_, DXMT_, MTL_ or STEAMAC_; values may contain letters, digits and _.,:;+/=- only.")
                    .font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if profile.gfx == "dxmt" && !settings.wmtr {
                HStack {
                    Text("DXMT is not in effect while Allow DXMT is off.").font(.caption).foregroundStyle(.secondary)
                    Button("Allow DXMT…") { showSecurity = true }
                }
            }
            if (profile.driver ?? settings.vulkanDriver.rawValue) != (settings.bootedDriver ?? settings.vulkanDriver).rawValue {
                Text("Vulkan driver applies on the next start of this game (VM restart required).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if profile.gfx == "dxmt", settings.wmtr, settings.bootedDXMT == false {
                Text("Allow DXMT applies on the next VM start.").font(.caption).foregroundStyle(.secondary)
            }
            recommendation
        }
        .onAppear { env = profile.env }
        .onChange(of: profile.env) { _, updated in
            if GameProfile.collapsedEnv(env) != updated {
                env = updated
            }
        }
        .alert("Allow DXMT?", isPresented: $showSecurity) {
            Button("Allow DXMT") { settings.wmtr = true }
            Button("Cancel", role: .cancel) {}
        } message: { Text(verbatim: GameProfile.securityText) }
    }

    @ViewBuilder private var recommendation: some View {
        switch recommendations.rows[appid] {
        case .found(let row):
            HStack {
                Text("Recommended: \(row.profile.summary)").font(.caption).textSelection(.enabled)
                Spacer()
                Button("Apply") {
                    settings.setProfile(row.profile, for: appid)
                    env = row.profile.env
                    // a DXMT recommendation does nothing while Allow DXMT is off: ask for it right away
                    if row.profile.gfx == "dxmt" && !settings.wmtr { showSecurity = true }
                }.disabled(!row.usable)
            }
        case .loading: Text("Recommended: loading…").font(.caption).foregroundStyle(.secondary)
        case .unavailable:
            HStack {
                Text("Recommended: unavailable").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Retry") { recommendations.fetch(appid) }
            }
        case nil:
            Button("Get Recommendation") { recommendations.fetch(appid) }
        }
    }
}

private struct GameStatsWhatIsSent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(GameStatsText.whatIsSent, id: \.self) { line in
                Text(verbatim: "• " + line).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
        .padding(14)
        .frame(width: 380, alignment: .leading)
    }
}

private struct GameStatsRow: View {
    let game: GameStatsStore.Game
    let store: GameStatsStore
    let sharingOn: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: game.title)
                Text(verbatim: totals).font(.caption).foregroundStyle(.secondary)
                if let last = lastSession { Text(verbatim: last).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            Picker(selection: Binding(get: { game.rating }, set: { store.setRating($0, for: game.appid) })) {
                Text("Not rated").tag(GameRating?.none)
                ForEach(GameRating.allCases) { r in Text(verbatim: r.title).tag(GameRating?.some(r)) }
            } label: {
                EmptyView()
            }
            .labelsHidden()
            .fixedSize()
            Toggle("Share", isOn: Binding(get: { game.sharing }, set: { store.setSharing($0, for: game.appid) }))
                .toggleStyle(.checkbox)
                .help(sharingOn ? String(localized: "Send this game's sessions and rating")
                      : String(localized: "Turn on Share game statistics above to upload sessions and ratings"))
        }
    }

    /// "Sessions: 3 · 4 h 12 min · last played 22 Oct 2026 · App ID 1091500"
    private var totals: String {
        var parts = [String(localized: "Sessions: \(game.totalSessions)")]
        if game.totalPlayS >= 60 {
            parts.append(Duration.seconds(game.totalPlayS).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))
        }
        if let d = game.lastPlayed { parts.append(String(localized: "last played \(d.formatted(date: .abbreviated, time: .omitted))")) }
        parts.append(String(localized: "App ID \(String(game.appid))"))
        return parts.joined(separator: " · ")
    }

    /// The newest session: "Last session: 54 FPS (1% low 31) · 5.4 GB game memory · KosmicKrisp", or
    /// "Last session: no window appeared" for a launch that never showed.
    private var lastSession: String? {
        guard let r = game.sessions.first?.report else { return nil }
        guard r.launched else { return String(localized: "Last session: no window appeared") }
        var parts: [String] = []
        if let f = r.fps {
            parts.append(String(localized: "\(Int(f.avg.rounded())) FPS (1% low \(Int(f.low1.rounded())))"))
        }
        if let mib = r.mem?.gameMiB {
            parts.append(String(localized: "\(ByteCountFormatter.string(fromByteCount: Int64(mib) << 20, countStyle: .memory)) game memory"))
        }
        parts.append(LauncherSettings.VulkanDriver(rawValue: r.vm.driver)?.name ?? r.vm.driver)
        return String(localized: "Last session: \(parts.joined(separator: " · "))")
    }
}
