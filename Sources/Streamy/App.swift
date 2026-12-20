import SwiftUI
import AppKit
import StreamyCore

@main
struct StreamyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel(mock: LaunchOptions.mock)

    var body: some Scene {
        Window("Streamy", id: "main") {
            RootView(model: model)
                .onAppear { model.start(); delegate.model = model }
                .background(WindowOpener(delegate: delegate))
                .background(UnifiedTitleBar())
        }
        .defaultSize(width: 1440, height: 900)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .appSettings) {
                ProfilesMenuItem(model: model)
            }
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Stream") {
                StreamyCommands(model: model)
                Divider()
                DiagnosticsMenuItem()
            }
        }

        Window("Diagnostics", id: "diagnostics") {
            DiagnosticsView(model: model)
        }
        .defaultSize(width: 640, height: 560)

        // Only while a stream is, or may be, on air: with OBS in front, this is the reminder that you're live.
        MenuBarExtra(isInserted: Binding(get: { LaunchOptions.isInteractive && model.isLocked }, set: { _ in })) {
            OnAirMenu(model: model)
        } label: {
            OnAirMenuLabel(model: model)
        }
    }
}

/// Makes the title bar as tall as the app's own top bar (52 points) and centers the window buttons in it.
struct UnifiedTitleBar: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = view.window, window.toolbar == nil else { return }
            let bar = NSToolbar(identifier: "main")
            bar.showsBaselineSeparator = false
            window.toolbar = bar
            window.toolbarStyle = .unified
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.styleMask.insert(.fullSizeContentView)
        }
    }
}

struct OnAirMenuLabel: View {
    @ObservedObject var model: AppModel

    private static let light: NSImage = {
        let image = NSImage(size: NSSize(width: 9, height: 9), flipped: false) { rect in
            NSColor(srgbRed: 1, green: 0.23, blue: 0.19, alpha: 1).setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
        image.isTemplate = false
        return image
    }()

    var body: some View {
        HStack(spacing: 4) {
            // A different shape as well as different words: a glance shouldn't depend on colour.
            if model.mayBeLive || model.headline != nil { Image(systemName: "exclamationmark.triangle.fill") }
            else if model.isRehearsal { Image(systemName: "circle.dotted") }
            else { Image(nsImage: Self.light) }
            Text(text).monospacedDigit()
        }
        .accessibilityLabel("Streamy: \(text)")
    }

    /// Hours and minutes: this only redraws when the status does, about once a second.
    private var text: String {
        if model.mayBeLive { return "Live?" }
        switch model.state {
        case .live(let since):
            if let problem = model.headline { return problem }
            let m = max(0, Int(Date().timeIntervalSince(since))) / 60
            if model.isRehearsal { return String(format: "Rehearsal %d:%02d", m / 60, m % 60) }
            return String(format: "On Air %d:%02d", m / 60, m % 60)
        case .connecting: return "Starting"
        case .stopping: return "Ending"
        default: return "On Air"
        }
    }
}

struct OnAirMenu: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(model.snapshot?.activeClientName ?? "Streamy")
        if model.isRehearsal { Text("Rehearsal") }
        if model.mayBeLive { Text("Lost contact. The stream may still be live.") }
        if model.state.isLive { ForEach(model.snapshot?.problems ?? []) { p in Text("\(p.text). \(p.hint)") } }
        Divider()
        Button("Show Streamy") { show() }
        Button("End Stream…") { show(); model.requestStop() }
            .disabled(!model.canRequestStop)
    }

    private func show() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// Hands SwiftUI's window opener to the app delegate, so a Dock click can bring back a closed window.
struct WindowOpener: View {
    let delegate: AppDelegate
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Color.clear.onAppear { delegate.showMainWindow = { openWindow(id: "main") } }
    }
}

struct ProfilesMenuItem: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Profiles…") { openWindow(id: "main"); model.showProfiles = true }
            .keyboardShortcut(",", modifiers: .command)
            .disabled(model.anySheetOpen)
    }
}

/// These open the same confirmations as the buttons; no shortcut starts or ends a stream by itself.
struct StreamyCommands: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        // The window may be closed while on air, and the confirmations are attached to it.
        Button("Go Live…") { openWindow(id: "main"); model.requestGoLive() }
            .keyboardShortcut("l", modifiers: [.command, .shift])
            .disabled(model.goLiveBlocker != nil || model.isLocked || model.busy || model.anySheetOpen)
        Button("End Stream…") { openWindow(id: "main"); model.requestStop() }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(!model.canRequestStop)
        Menu("Switch Client") {
            ForEach(Array(model.clients.prefix(9).enumerated()), id: \.element.id) { i, c in
                Button(c.clientName) { model.switchClient(c.id) }
                    .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
            }
        }
        .disabled(model.isLocked || model.busy || model.anySheetOpen || model.clients.isEmpty || !model.serviceReachable)
    }
}

struct DiagnosticsMenuItem: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Diagnostics") { openWindow(id: "diagnostics") }.keyboardShortcut("d", modifiers: [.command, .shift])
    }
}

struct RootView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        MainView(model: model)
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { _ in model.isFullScreen = true }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in model.isFullScreen = false }
            .sheet(isPresented: $model.showGoLive) { GoLiveSheet(model: model) }
            .sheet(isPresented: $model.showStop) { StopSheet(model: model) }
            .sheet(isPresented: $model.showProfiles) { ProfilesSheet(model: model) { model.showProfiles = false } }
    }
}

enum LaunchOptions {
    static var args: [String] { CommandLine.arguments }
    static var mock: MockScenario? {
        guard let i = args.firstIndex(of: "--mock"), i + 1 < args.count else { return nil }
        return MockScenario(rawValue: args[i + 1])
    }
    /// Renders the main window from the real service's data, offscreen: --live-snapshot out.png
    static var liveSnapshot: String? {
        guard let i = args.firstIndex(of: "--live-snapshot"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
    /// False while rendering snapshots or mock data: no Dock badge, no quit warning.
    static var isInteractive: Bool { mock == nil && liveSnapshot == nil && snapshotDir == nil }
    static var snapshotDir: String? {
        guard let i = args.firstIndex(of: "--snapshots"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    var showMainWindow: (() -> Void)?

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showMainWindow?()
        return false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let file = LaunchOptions.liveSnapshot {
            NSApp.setActivationPolicy(.accessory)
            Task { @MainActor in
                let model = AppModel()
                model.start()
                for _ in 0..<100 where model.feed.image == nil || model.snapshot == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
                print("live: obs=\(model.snapshot?.obsConnected == true) preview=\(model.feed.image != nil) client=\(model.snapshot?.activeClientName ?? "none") blocker=\(model.goLiveBlocker ?? "none")")
                Snapshotter.render(model, .none, size: CGSize(width: 960, height: 640), dark: true, to: URL(fileURLWithPath: file))
                NSApp.terminate(nil)
            }
        } else if let dir = LaunchOptions.snapshotDir {
            NSApp.setActivationPolicy(.accessory)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MainActor.assumeIsolated { Snapshotter.renderAll(to: dir) }
                NSApp.terminate(nil)
            }
        }
    }
    /// On air, closing the window leaves the app in the Dock with its LIVE badge; click it to come back.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { model?.isLocked != true }

    /// Quitting never stops a stream, and people expect it to. AppKit doesn't offer Quit while a sheet is open,
    /// so this alert can't end up behind one.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard LaunchOptions.isInteractive, let model, model.isLocked else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = model.mayBeLive ? "The stream may still be live" : "You're still on air"
        alert.informativeText = "Quitting this app doesn't end the stream. OBS keeps sending it."
        alert.addButton(withTitle: "Stay Open")
        alert.addButton(withTitle: "Quit Anyway")
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
}

// MARK: - Diagnostics (kept off the main screen)

struct DiagnosticsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Streamy service: \(model.api.baseURL.absoluteString)").font(.ui(.caption, mono: true))
                Spacer()
                Button("Run Preflight") { model.runPreflight() }.buttonStyle(StreamyButtonStyle())
            }
            if let r = model.lastPreflight {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Preflight: \(r.overall.rawValue.uppercased())").font(.ui(.caption, .semibold))
                    ForEach(r.checks, id: \.id) { c in
                        Text("[\(c.result.rawValue)] \(c.label) — \(c.detail)").font(.ui(.caption, mono: true))
                    }
                }
            }
            ScrollView {
                Text(statusJSON).font(.ui(.caption, mono: true)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            Text("Stream keys and RTMP URLs are never shown here. Logs: ~/Library/Application Support/Streamy/logs/")
                .font(.ui(.caption)).foregroundStyle(Theme.textSecondary)
        }
        .padding(16)
        .background(Theme.canvas).foregroundStyle(Theme.textPrimary)
    }

    private var statusJSON: String {
        guard let s = model.snapshot else { return model.serviceReachable ? "Waiting…" : "The Streamy service isn't reachable." }
        let enc = JSONEncoder.studio
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? String(data: enc.encode(s), encoding: .utf8) ?? "") ?? ""
    }
}

// MARK: - Visual QC snapshots

@MainActor
enum Snapshotter {
    enum Overlay { case none, goLive, stop, profiles, clients, health, diagnostics }

    static func renderAll(to dir: String) {
        let url = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let scenes: [(String, MockScenario, Overlay)] = [
            ("1-standby", .standby, .none),
            ("2-go-live-confirm", .standby, .goLive),
            ("3-on-air", .onAir, .none),
            ("4-stop-confirm", .onAir, .stop),
            ("5-degraded", .degraded, .none),
            ("6-error-obs-offline", .error, .none),
            ("7-profiles", .standby, .profiles),
            ("8-service-not-running", .noService, .none),
            ("10-obs-link-lost-mid-show", .linkLost, .none),
            ("11-stream-ended-unexpectedly", .streamFailed, .none),
            ("13-client-switcher", .standby, .clients),
            ("14-status-popover", .error, .health),
            ("16-many-destinations-long-name", .crowded, .none),
            ("15-diagnostics", .standby, .diagnostics),
            ("17-first-run", .firstRun, .none),
            ("18-choose-client", .noClient, .none),
            ("19-first-client", .firstRun, .profiles),
            ("20-rehearsal-ready", .rehearsal, .none),
            ("21-rehearsal-confirm", .rehearsal, .goLive),
            ("22-rehearsal-live", .rehearsing, .none),
            ("23-rehearsal-stop", .rehearsing, .stop),
            ("24-wrong-place", .wrongPlace, .none),
        ]
        let sizes: [(String, CGSize)] = [("960x640", CGSize(width: 960, height: 640)), ("1440x900", CGSize(width: 1440, height: 900))]
        for (name, scenario, overlay) in scenes {
            for (sizeName, size) in sizes {
                render(scenario, overlay, size: size, dark: true, to: url.appendingPathComponent("\(name)_\(sizeName)_dark.png"))
            }
        }
        render(.standby, .none, size: CGSize(width: 1440, height: 900), dark: false, to: url.appendingPathComponent("9-standby_1440x900_light.png"))
        render(.onAir, .none, size: CGSize(width: 1440, height: 900), dark: false, to: url.appendingPathComponent("9-on-air_1440x900_light.png"))
        render(.degraded, .none, size: CGSize(width: 2560, height: 1440), dark: true, to: url.appendingPathComponent("25-full-screen_2560x1440_dark.png"))
        render(.degraded, .none, size: CGSize(width: 960, height: 640), dark: false, to: url.appendingPathComponent("9-degraded_960x640_light.png"))
        render(.standby, .goLive, size: CGSize(width: 960, height: 640), dark: false, to: url.appendingPathComponent("9-go-live_960x640_light.png"))
        render(.standby, .profiles, size: CGSize(width: 960, height: 640), dark: false, to: url.appendingPathComponent("9-profiles_960x640_light.png"))
        print("Snapshots written to \(url.path)")
    }

    static func render(_ scenario: MockScenario, _ overlay: Overlay, size: CGSize, dark: Bool, to file: URL) {
        render(AppModel(mock: scenario), overlay, size: size, dark: dark, to: file)
    }

    static func render(_ model: AppModel, _ overlay: Overlay, size: CGSize, dark: Bool, to file: URL) {
        model.windowHeight = size.height
        let content = ZStack(alignment: .top) {
            MainView(model: model)
            // Stand-ins for the close, minimise and zoom buttons, which only a real window draws.
            HStack(spacing: 8) { ForEach(0..<3, id: \.self) { _ in Circle().fill(Theme.controlHover).frame(width: 12, height: 12) } }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 20).padding(.top, 20)
            if overlay != .none {
                Color.black.opacity(0.35)
                Group {
                    switch overlay {
                    case .goLive: GoLiveSheet(model: model)
                    case .stop: StopSheet(model: model)
                    case .profiles: ProfilesSheet(model: model) {}
                    case .clients: ClientList(model: model) {}.background(Theme.card)
                    case .health: HealthDetail(label: "OBS", style: .warning, detail: model.snapshot?.obsDetail ?? "", offerOBS: true) {}.background(Theme.card)
                    case .diagnostics: DiagnosticsView(model: model).frame(width: 640, height: 460)
                    case .none: EmptyView()
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .shadow(color: .black.opacity(0.5), radius: 24, y: 8)
                .padding(.top, 52)
            }
        }
        .frame(width: size.width, height: size.height)

        let host = NSHostingView(rootView: content)
        host.frame = NSRect(origin: .zero, size: size)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = host.appearance
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        host.layoutSubtreeIfNeeded()
        host.display()

        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) { try? png.write(to: file) }
        window.orderOut(nil)
    }
}
