import AppKit
import Darwin
import Foundation
import Metal
import QuartzCore

/// Passive evidence, not a Game Mode switch: macOS owns activation and remembers the
/// user's per-app choice. Plist eligibility or fullscreen alone does not mean it is on.
enum GameModeDiagnostics {
    static func metadata(_ info: [String: Any]) -> String {
        ["LSApplicationCategoryType", "LSSupportsGameMode", "GCSupportsGameMode", "LSUIElement"].map { key in
            let value = info[key].map { String(describing: $0) } ?? "missing"
            return "\(key)=\(value)"
        }.joined(separator: ", ")
    }

    @MainActor
    static func snapshot(window: NSWindow?) -> String {
        let diskInfo = Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist")
        let disk = (try? Data(contentsOf: diskInfo)).flatMap {
            (try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil)) as? [String: Any]
        }
        let windowState = window.map {
            "native-fullscreen=\($0.styleMask.contains(.fullScreen)) visible=\($0.isVisible) miniaturized=\($0.isMiniaturized) key=\($0.isKeyWindow)"
        } ?? "no VM window"
        return "runtime metadata: \(metadata(Bundle.main.infoDictionary ?? [:]))\n"
            + "disk metadata: \(disk.map(metadata) ?? "unavailable")\n"
            + "application: activation-policy=\(NSApp.activationPolicy().rawValue) active=\(NSApp.isActive)\n"
            + "VM window: \(windowState)\n"
            + "direct-to-display: \(directToDisplaySnapshot(window: window))\n"
            + "Game Mode activation: owned by macOS; see game-policy.log (eligibility is not activation).\n"
    }

    struct DirectToDisplayInput: Equatable {
        struct LayerInfo: Equatable {
            var isOpaque: Bool
            var opacity: Float
            var framebufferOnly: Bool
            var displaySyncEnabled: Bool
            var presentsWithTransaction: Bool
            var drawableSize: CGSize
            var contentsScale: CGFloat
            var frame: CGRect
            var hasBackgroundColor: Bool
            var metalHUDVisible: Bool

            var summary: String {
                "opaque=\(isOpaque) opacity=\(opacity) fb-only=\(framebufferOnly) sync=\(displaySyncEnabled)"
                    + " tx=\(presentsWithTransaction) drawable=\(Int(drawableSize.width))x\(Int(drawableSize.height))"
                    + " scale=\(contentsScale) bg=\(hasBackgroundColor) hud=\(metalHUDVisible)"
            }
        }

        var hasWindow: Bool
        var isFullScreen: Bool
        var isVisible: Bool
        var isMiniaturized: Bool
        var hasModalOrChildWindow: Bool
        var backingScaleFactor: CGFloat
        var hasVMView: Bool
        var viewIsOpaque: Bool
        var viewBounds: CGRect
        var visibleOverlaySubviews: [String]
        var streamCaptureActive: Bool
        var cursorLayerPresent: Bool
        var cursorLayerHidden: Bool
        var visibleUnexpectedSublayers: Int
        var metalLayer: LayerInfo?
        var gameLayersVisible: Bool
        var visibleGameLayers: [LayerInfo]
        var windowIsOpaque: Bool = true
        var windowAlpha: CGFloat = 1
        var coversScreenFrame: Bool = true
        var promotedGameLayer: Bool = false
        var scanoutViewHidden: Bool = false
        var promotedDelegateMatches: Bool = true

        static let empty = DirectToDisplayInput(
            hasWindow: false, isFullScreen: false, isVisible: false, isMiniaturized: false,
            hasModalOrChildWindow: false, backingScaleFactor: 0, hasVMView: false,
            viewIsOpaque: false, viewBounds: .zero, visibleOverlaySubviews: [],
            streamCaptureActive: false, cursorLayerPresent: false, cursorLayerHidden: true,
            visibleUnexpectedSublayers: 0, metalLayer: nil, gameLayersVisible: false, visibleGameLayers: []
        )
    }

    struct DirectToDisplayEligibility: Equatable {
        enum Target: String { case none, scanout, gameLayer = "game-layer" }
        var eligible: Bool
        var target: Target
        var reasons: [String]
        var summary: String
    }

    /// Evaluates macOS WindowServer Direct-to-Display fullscreen eligibility from captured window/layer state.
    static func evaluateDirectToDisplay(_ input: DirectToDisplayInput) -> DirectToDisplayEligibility {
        guard input.hasWindow else {
            return DirectToDisplayEligibility(
                eligible: false, target: .none, reasons: ["no-window"],
                summary: "eligible=false target=none reasons=[no-window]"
            )
        }
        var reasons: [String] = []
        func appendReason(_ reason: String) {
            if !reasons.contains(reason) { reasons.append(reason) }
        }
        if !input.isFullScreen { appendReason("not-fullscreen") }
        if !input.isVisible { appendReason("window-not-visible") }
        if input.isMiniaturized { appendReason("window-miniaturized") }
        if !input.windowIsOpaque || input.windowAlpha < 1 { appendReason("window-not-opaque") }
        if input.isFullScreen && !input.coversScreenFrame { appendReason("window-does-not-cover-screen") }
        if input.hasModalOrChildWindow { appendReason("covering-sheet-or-child-window") }
        guard input.hasVMView, let metal = input.metalLayer else {
            appendReason("no-vm-view")
            let joined = reasons.joined(separator: ",")
            return DirectToDisplayEligibility(
                eligible: false, target: .none, reasons: reasons,
                summary: "eligible=false target=none reasons=[\(joined)]"
            )
        }
        if !input.viewIsOpaque { appendReason("view-not-opaque") }
        if !input.visibleOverlaySubviews.isEmpty {
            appendReason("visible-overlay-subviews(\(input.visibleOverlaySubviews.joined(separator: ",")))")
        }
        if input.streamCaptureActive { appendReason("stream-capture-active") }
        if input.cursorLayerPresent && !input.cursorLayerHidden { appendReason("cursor-overlay-visible") }
        if input.visibleUnexpectedSublayers > 0 {
            appendReason("visible-non-game-sublayers(\(input.visibleUnexpectedSublayers))")
        }

        func inspect(_ layer: DirectToDisplayInput.LayerInfo, prefix: String, expectedFrame: CGRect?) {
            if !layer.isOpaque || layer.opacity < 1 { appendReason("\(prefix)-not-opaque") }
            if !layer.framebufferOnly { appendReason("\(prefix)-not-framebuffer-only") }
            if layer.presentsWithTransaction { appendReason("\(prefix)-presents-with-transaction") }
            if layer.drawableSize.width <= 0 || layer.drawableSize.height <= 0 {
                appendReason("\(prefix)-empty-drawable")
            }
            if input.viewBounds.isEmpty || (expectedFrame.map { layer.frame != $0 } ?? (layer.frame.size != input.viewBounds.size)) {
                appendReason("\(prefix)-geometry-mismatch")
            }
            if input.backingScaleFactor > 0 && layer.contentsScale != input.backingScaleFactor {
                appendReason("\(prefix)-scale-mismatch")
            }
            if !layer.hasBackgroundColor { appendReason("\(prefix)-missing-background-color") }
            if layer.metalHUDVisible { appendReason("metal-hud-visible") }
        }

        let target: DirectToDisplayEligibility.Target
        if input.gameLayersVisible && !input.visibleGameLayers.isEmpty {
            target = .gameLayer
            if input.visibleGameLayers.count > 1 {
                appendReason("multiple-visible-game-layers(\(input.visibleGameLayers.count))")
            }
            for game in input.visibleGameLayers {
                inspect(game, prefix: "game-layer", expectedFrame: input.viewBounds)
            }
            if !input.scanoutViewHidden {
                inspect(metal, prefix: "metal-layer", expectedFrame: nil)
            } else if metal.metalHUDVisible {
                appendReason("metal-hud-visible")
            }
            if input.promotedGameLayer && !input.promotedDelegateMatches {
                appendReason("promoted-game-layer-delegate-mismatch")
            }
            if input.promotedGameLayer && !input.scanoutViewHidden {
                appendReason("promoted-game-layer-scanout-visible")
            }
        } else {
            target = .scanout
            if !input.gameLayersVisible && !input.visibleGameLayers.isEmpty {
                appendReason("visible-game-layers-while-hidden(\(input.visibleGameLayers.count))")
            }
            inspect(metal, prefix: "metal-layer", expectedFrame: nil)
        }

        let eligible = reasons.isEmpty
        let reasonText = reasons.isEmpty ? "none" : reasons.joined(separator: ",")
        return DirectToDisplayEligibility(
            eligible: eligible,
            target: target,
            reasons: reasons,
            summary: "eligible=\(eligible) target=\(target.rawValue) reasons=[\(reasonText)]"
        )
    }

    @MainActor
    private static func layerInfo(_ layer: CAMetalLayer) -> DirectToDisplayInput.LayerInfo {
        DirectToDisplayInput.LayerInfo(
            isOpaque: layer.isOpaque,
            opacity: layer.opacity,
            framebufferOnly: layer.framebufferOnly,
            displaySyncEnabled: layer.displaySyncEnabled,
            presentsWithTransaction: layer.presentsWithTransaction,
            drawableSize: layer.drawableSize,
            contentsScale: layer.contentsScale,
            frame: layer.frame,
            hasBackgroundColor: layer.backgroundColor.map { $0.alpha >= 1 } ?? false,
            metalHUDVisible: (layer.developerHUDProperties?["mode"] as? String) == "default"
        )
    }

    @MainActor
    static func directToDisplayInput(window: NSWindow?) -> DirectToDisplayInput {
        guard let window else { return .empty }
        let sheetExclusion = ReportSheet.sheetWindow
        let hasCoveringSheet = window.sheets.contains { $0 !== sheetExclusion }
        let coveringChild = (window.childWindows ?? []).contains { $0.isVisible && $0 !== sheetExclusion }
        let view = window.contentView as? VMView
        let sublayers = view?.metalLayer.sublayers ?? []
        let promotedSubs = view?.promotedGameLayer?.sublayers ?? []
        let cursor = sublayers.first { $0.name == VMView.cursorLayerName }
            ?? promotedSubs.first { $0.name == VMView.cursorLayerName }
        let unexpected = (sublayers.filter {
            !$0.isHidden && !($0 is CAMetalLayer) && $0.name != VMView.cursorLayerName
        }.count) + (promotedSubs.filter {
            !$0.isHidden && $0.name != VMView.cursorLayerName
        }.count)
        let visibleGames = (view?.allGameLayers ?? [])
            .filter { !$0.isHidden }
            .map(layerInfo)
        let visibleOverlays = (view?.subviews ?? [])
            .filter { !$0.isHidden && !(view?.isHostContentSubview($0) ?? false) }
            .map { String(describing: type(of: $0)) }
        let coversScreen = window.screen.map { screen in
            abs(window.frame.minX - screen.frame.minX) <= 1
                && abs(window.frame.minY - screen.frame.minY) <= 1
                && abs(window.frame.width - screen.frame.width) <= 1
                && abs(window.frame.height - screen.frame.height) <= 1
        } ?? true
        return DirectToDisplayInput(
            hasWindow: true,
            isFullScreen: window.styleMask.contains(.fullScreen),
            isVisible: window.isVisible,
            isMiniaturized: window.isMiniaturized,
            hasModalOrChildWindow: hasCoveringSheet || coveringChild,
            backingScaleFactor: window.backingScaleFactor,
            hasVMView: view != nil,
            viewIsOpaque: view?.isOpaque ?? false,
            viewBounds: view?.bounds ?? .zero,
            visibleOverlaySubviews: visibleOverlays,
            streamCaptureActive: view?.streamCaptureActive ?? false,
            cursorLayerPresent: cursor != nil,
            cursorLayerHidden: cursor?.isHidden ?? true,
            visibleUnexpectedSublayers: unexpected,
            metalLayer: view.map { layerInfo($0.metalLayer) },
            gameLayersVisible: view?.gameLayersVisible ?? false,
            visibleGameLayers: visibleGames,
            windowIsOpaque: window.isOpaque,
            windowAlpha: window.alphaValue,
            coversScreenFrame: coversScreen,
            promotedGameLayer: view?.promotedGameLayer != nil,
            scanoutViewHidden: view?.isScanoutHidden ?? false,
            promotedDelegateMatches: view?.promotedGameLayer == nil ? true : (view?.isGameLayerHostedByView ?? false)
        )
    }

    @MainActor
    static func directToDisplaySnapshot(window: NSWindow?) -> String {
        let input = directToDisplayInput(window: window)
        let result = evaluateDirectToDisplay(input)
        guard input.hasWindow, input.hasVMView, let metal = input.metalLayer else {
            return result.summary
        }
        let gameSummary = input.visibleGameLayers.last.map { "{\($0.summary)}" } ?? "none"
        return "\(result.summary) fullscreen=\(input.isFullScreen) cursor-hidden=\(input.cursorLayerHidden)"
            + " overlay-subviews=\(input.visibleOverlaySubviews.count) stream=\(input.streamCaptureActive)"
            + " promoted=\(input.promotedGameLayer) scanout-hidden=\(input.scanoutViewHidden)"
            + " game-visible=\(input.gameLayersVisible) visible-games=\(input.visibleGameLayers.count)"
            + " metal={\(metal.summary)} game=\(gameSummary)"
    }

    /// Called only when the user includes launcher logs in a problem report. Keep policy
    /// messages about this app and anonymous on/off transitions, never other game titles.
    static func policyLog(in directory: String) -> String {
        let url = URL(fileURLWithPath: directory).appendingPathComponent(".game-policy.tmp")
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            return "gamepolicyd log unavailable: cannot create output\n"
        }
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            let process = Process(), done = DispatchSemaphore(value: 0)
            process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
            process.arguments = ["show", "--last", "10m", "--style", "compact", "--info", "--debug", "--predicate",
                "process == 'gamepolicyd' AND (eventMessage BEGINSWITH 'Found game GameProcess(Optional(\"steamac-vm\"),' OR eventMessage BEGINSWITH 'Found game GameProcess(Optional(\"FX Steam Launcher\"),' OR eventMessage BEGINSWITH 'Game mode status is now ')"]
            process.standardOutput = file; process.standardError = file
            process.terminationHandler = { _ in done.signal() }
            try process.run()
            let timedOut = done.wait(timeout: .now() + 5) != .success
            if timedOut && process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            let reader = try FileHandle(forReadingFrom: url)
            defer { try? reader.close() }
            let size = try reader.seekToEnd()
            try reader.seek(toOffset: size > 64 << 10 ? size - (64 << 10) : 0)
            let data = try reader.read(upToCount: 64 << 10) ?? Data()
            return "gamepolicyd query: status=\(process.terminationStatus) timed-out=\(timedOut) (last 10 minutes)\n"
                + String(decoding: data, as: UTF8.self)
        } catch {
            return "gamepolicyd log unavailable: \(error)\n"
        }
    }

    static func selfCheck() -> [String] {
        let missing = metadata([:])
        let declared = metadata(["LSSupportsGameMode": true, "GCSupportsGameMode": false,
                                 "LSApplicationCategoryType": "public.app-category.games", "LSUIElement": true])
        var failures: [String] = []
        if !missing.contains("LSSupportsGameMode=missing") || !missing.contains("GCSupportsGameMode=missing") {
            failures.append("missing Game Mode declarations must stay distinct from false")
        }
        if !declared.contains("LSSupportsGameMode=true") || !declared.contains("GCSupportsGameMode=false")
            || !declared.contains("LSUIElement=true") || !declared.contains("public.app-category.games") {
            failures.append("Game Mode eligibility metadata loses an explicit value")
        }

        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        func baseLayer(drawable: CGSize = CGSize(width: 2880, height: 1800)) -> DirectToDisplayInput.LayerInfo {
            DirectToDisplayInput.LayerInfo(
                isOpaque: true, opacity: 1, framebufferOnly: true, displaySyncEnabled: true,
                presentsWithTransaction: false, drawableSize: drawable, contentsScale: 2,
                frame: bounds, hasBackgroundColor: true, metalHUDVisible: false
            )
        }
        func baseInput() -> DirectToDisplayInput {
            DirectToDisplayInput(
                hasWindow: true, isFullScreen: true, isVisible: true, isMiniaturized: false,
                hasModalOrChildWindow: false, backingScaleFactor: 2, hasVMView: true,
                viewIsOpaque: true, viewBounds: bounds, visibleOverlaySubviews: [],
                streamCaptureActive: false, cursorLayerPresent: true, cursorLayerHidden: true,
                visibleUnexpectedSublayers: 0, metalLayer: baseLayer(),
                gameLayersVisible: false, visibleGameLayers: []
            )
        }
        let scanoutOK = evaluateDirectToDisplay(baseInput())
        if !scanoutOK.eligible || scanoutOK.target != .scanout || !scanoutOK.reasons.isEmpty {
            failures.append("D2D: valid fullscreen scanout marked ineligible: \(scanoutOK.summary)")
        }
        var gameOKInput = baseInput()
        gameOKInput.gameLayersVisible = true
        gameOKInput.visibleGameLayers = [baseLayer(drawable: CGSize(width: 1920, height: 1080))]
        let gameOK = evaluateDirectToDisplay(gameOKInput)
        if !gameOK.eligible || gameOK.target != .gameLayer || !gameOK.reasons.isEmpty {
            failures.append("D2D: valid fullscreen DXMT game layer marked ineligible: \(gameOK.summary)")
        }
        let noWin = evaluateDirectToDisplay(.empty)
        if noWin.eligible || noWin.target != .none || noWin.reasons != ["no-window"] {
            failures.append("D2D: nil window eligibility mismatch: \(noWin.summary)")
        }
        let cases: [(String, (inout DirectToDisplayInput) -> Void, String)] = [
            ("windowed", { $0.isFullScreen = false }, "not-fullscreen"),
            ("cursor visible", { $0.cursorLayerHidden = false }, "cursor-overlay-visible"),
            ("scanout readable", { $0.metalLayer?.framebufferOnly = false }, "metal-layer-not-framebuffer-only"),
            ("scanout non-opaque", { $0.metalLayer?.isOpaque = false }, "metal-layer-not-opaque"),
            ("overlay subview", { $0.visibleOverlaySubviews = ["OverlayView"] }, "visible-overlay-subviews(OverlayView)"),
            ("streaming", { $0.streamCaptureActive = true }, "stream-capture-active"),
            ("metal HUD", { $0.metalLayer?.metalHUDVisible = true }, "metal-hud-visible"),
            ("game readable", {
                $0.gameLayersVisible = true
                var g = baseLayer(); g.framebufferOnly = false
                $0.visibleGameLayers = [g]
            }, "game-layer-not-framebuffer-only"),
            ("game geometry", {
                $0.gameLayersVisible = true
                var g = baseLayer(); g.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
                $0.visibleGameLayers = [g]
            }, "game-layer-geometry-mismatch"),
            ("game scale", {
                $0.gameLayersVisible = true
                var g = baseLayer(); g.contentsScale = 1
                $0.visibleGameLayers = [g]
            }, "game-layer-scale-mismatch"),
            ("game missing bg", {
                $0.gameLayersVisible = true
                var g = baseLayer(); g.hasBackgroundColor = false
                $0.visibleGameLayers = [g]
            }, "game-layer-missing-background-color"),
            ("multiple games", {
                $0.gameLayersVisible = true
                $0.visibleGameLayers = [baseLayer(), baseLayer()]
            }, "multiple-visible-game-layers(2)"),
            ("visible game while hidden", {
                $0.gameLayersVisible = false
                $0.visibleGameLayers = [baseLayer()]
            }, "visible-game-layers-while-hidden(1)"),
        ]
        var promotedOKInput = baseInput()
        promotedOKInput.gameLayersVisible = true
        promotedOKInput.promotedGameLayer = true
        promotedOKInput.scanoutViewHidden = true
        promotedOKInput.promotedDelegateMatches = true
        promotedOKInput.visibleGameLayers = [baseLayer(drawable: CGSize(width: 1920, height: 1080))]
        let promotedOK = evaluateDirectToDisplay(promotedOKInput)
        if !promotedOK.eligible || promotedOK.target != .gameLayer || !promotedOK.reasons.isEmpty {
            failures.append("D2D: valid promoted game layer marked ineligible: \(promotedOK.summary)")
        }
        let extraCases: [(String, (inout DirectToDisplayInput) -> Void, String)] = cases + [
            ("window non-opaque", { $0.windowIsOpaque = false }, "window-not-opaque"),
            ("window off screen frame", { $0.coversScreenFrame = false }, "window-does-not-cover-screen"),
            ("promoted delegate mismatch", {
                $0.gameLayersVisible = true
                $0.promotedGameLayer = true
                $0.scanoutViewHidden = true
                $0.promotedDelegateMatches = false
                $0.visibleGameLayers = [baseLayer()]
            }, "promoted-game-layer-delegate-mismatch"),
            ("unpromoted broken metal layer", {
                $0.gameLayersVisible = true
                $0.promotedGameLayer = false
                $0.scanoutViewHidden = false
                $0.metalLayer?.framebufferOnly = false
                $0.visibleGameLayers = [baseLayer()]
            }, "metal-layer-not-framebuffer-only"),
            ("non-last game readable", {
                $0.gameLayersVisible = true
                var bad = baseLayer(); bad.framebufferOnly = false
                $0.visibleGameLayers = [bad, baseLayer()]
            }, "game-layer-not-framebuffer-only"),
        ]
        for (name, mutate, wantReason) in extraCases {
            var input = baseInput()
            mutate(&input)
            let got = evaluateDirectToDisplay(input)
            if got.eligible || !got.reasons.contains(wantReason) {
                failures.append("D2D \(name): got \(got.summary), expected \(wantReason)")
            }
        }
        MainActor.assumeIsolated {
            let clearLayer = CAMetalLayer()
            clearLayer.backgroundColor = NSColor.clear.cgColor
            if layerInfo(clearLayer).hasBackgroundColor {
                failures.append("D2D: clear backgroundColor treated as opaque background")
            }
            let blackLayer = CAMetalLayer()
            blackLayer.backgroundColor = NSColor.black.cgColor
            if !layerInfo(blackLayer).hasBackgroundColor {
                failures.append("D2D: black backgroundColor not recognized as opaque background")
            }
        }
        let nilSnap = MainActor.assumeIsolated { directToDisplaySnapshot(window: nil) }
        if !nilSnap.contains("eligible=false") || !nilSnap.contains("no-window") {
            failures.append("D2D nil window snapshot mismatch: \(nilSnap)")
        }
        return failures
    }
}
