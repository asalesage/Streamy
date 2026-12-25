import SwiftUI
import AppKit
import StreamyCore

enum MockScenario: String, CaseIterable {
    case standby, onAir, degraded, error, noService, linkLost, streamFailed, crowded, firstRun, noClient, rehearsal, rehearsing, wrongPlace
}

@MainActor
final class AppModel: ObservableObject {
    @Published var snapshot: StatusSnapshot?
    @Published var serviceReachable = true
    /// The program picture changes several times a second, so it has its own object: only the preview redraws.
    let feed = PreviewFeed()
    @Published var clients: [ClientProfile] = []
    @Published var actionError: String?
    @Published var busy = false
    /// What the running command is doing, shown where the client name or button label was.
    @Published var progress: Progress?
    /// Last minute of bitrate, for the graph. Empty when not live.
    @Published var bitrateHistory: [Double] = []
    @Published var showGoLive = false
    @Published var showStop = false
    /// The same question, asked on top of Profiles, so editing a client never stands between you and ending a stream.
    @Published var showStopOverProfiles = false
    @Published var showProfiles = false
    /// Profiles should open on a blank client (first run, or "Add Client" on the main screen).
    var startNewClient = false
    /// The main window's height, so the Profiles sheet can use a tall window. Not published: it changes on every resize.
    var windowHeight: CGFloat = 900
    @Published var isFullScreen = false
    @Published var restartingService = false
    @Published var lastPreflight: PreflightReport?
    /// The client named on the open Go Live sheet. Confirming starts this one or nothing.
    @Published var goLiveClient: (id: String, name: String, rehearsal: Bool)?

    let api = ServiceClient()
    let mock: MockScenario?
    private var pollTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var previewAt = Date()
    private var previewData: Data?
    private var statusAt = Date()

    /// What the service last saved, used until it answers: the app can be opened mid-show with the service down.
    private let launchState: PersistedState?

    enum Progress: Equatable { case switching(String), starting, ending }

    init(mock: MockScenario? = nil) {
        self.mock = mock
        launchState = mock == nil ? PersistedState.load() : nil
        if let mock { applyMock(mock) } else { reloadClients() }
    }

    // MARK: derived

    var state: StreamState {
        guard serviceReachable, let s = snapshot else { return .disconnected }
        if case .error = s.streamState { return s.streamState }
        return s.obsConnected ? s.streamState : .disconnected
    }

    /// Live, or possibly live: we were on air and lost contact with OBS or the service.
    var isLocked: Bool { state.isOnAir || mayBeLive }

    var mayBeLive: Bool {
        guard let s = snapshot else { return launchState?.onAir == true }
        return s.onAirUnverified || (!serviceReachable && s.streamState.isOnAir)
    }

    var activeClientId: String? { snapshot != nil ? snapshot?.activeClientId : launchState?.activeClientId }

    var streamError: String? { if case .error(let r) = state { return r } else { return nil } }

    var activeClient: ClientProfile? {
        guard let id = snapshot?.activeClientId else { return nil }
        return clients.first { $0.id == id }
    }

    var isRehearsal: Bool { snapshot?.rehearsal == true }

    /// The worst thing wrong on air, for places with room for one line.
    var headline: String? { state.isLive ? snapshot?.problems?.first?.text : nil }

    /// Nothing is left to stop a recording once the stream has ended by itself, so offer it.
    var leftoverRecording: Bool { !isLocked && snapshot?.recording?.active == true && snapshot?.recording?.startedHere == true }

    struct Readiness: Identifiable { var id: String; var label: String; var value: String; var ok: Bool; var blocking = true
        /// Neither good nor bad: nothing to fix here.
        var idle = false
    }

    /// Everything Go Live needs, so all the gaps show at once instead of one at a time.
    /// Worth seeing before going live, but a quiet room is normal, so it never blocks.
    private func sound(_ s: StatusSnapshot) -> Readiness {
        guard s.obsConnected else { return waiting("sound", "Sound", blocking: false) }
        let t = s.telemetry
        let value = !s.obsConnected || t.audioPeakDb == nil ? "No levels" : (t.audioSilentSeconds == nil ? "Arriving" : "Silent")
        return Readiness(id: "sound", label: "Sound", value: value, ok: value == "Arriving", blocking: false)
    }

    /// With OBS away, nothing behind it can be known. One warning points at the cause; four would point everywhere.
    private func waiting(_ id: String, _ label: String, blocking: Bool = true) -> Readiness {
        Readiness(id: id, label: label, value: "Waiting for OBS", ok: false, blocking: blocking, idle: true)
    }

    private func recording(_ r: RecordingStatus) -> Readiness {
        let value = r.lowSpace ? "Disk nearly full" : r.active ? "Running" : r.wanted ? "With the show" : "Off"
        return Readiness(id: "recording", label: "Recording", value: value, ok: !r.lowSpace, blocking: false, idle: value == "Off")
    }

    var readiness: [Readiness] {
        guard serviceReachable, !mayBeLive, let s = snapshot else { return [] }
        let atem = s.obsConnected && s.atem.signal
        let ready = s.destinations.filter { $0.status == .ready || $0.status == .live }.map(\.platform)
        return [
            Readiness(id: "obs", label: "OBS", value: s.obsConnected ? "Connected" : "Not connected", ok: s.obsConnected),
            !s.obsConnected ? waiting("atem", "ATEM") : Readiness(id: "atem", label: "ATEM", value: atem ? (s.atem.connection.map { "Video over \($0)" } ?? "Video arriving") : "No video", ok: atem),
            // Who's loaded is already in the top bar and the rail, so once someone is, this spot says if the show gets recorded.
            s.activeClientId != nil && s.recording != nil ? recording(s.recording!)
                : Readiness(id: "client", label: "Client", value: s.activeClientName ?? "None loaded", ok: s.activeClientId != nil),
            !s.obsConnected && s.activeClientId != nil ? waiting("dest", "Destination")
                : Readiness(id: "dest", label: ready.count > 1 ? "Destinations" : "Destination", value: ready.isEmpty ? "None ready"
                    : ready.formatted(.list(type: .and, width: .narrow)) + (ready.count < s.destinations.count ? ", \(ready.count)\u{00A0}of\u{00A0}\(s.destinations.count)" : ""), ok: !ready.isEmpty),
            sound(s),
        ]
    }

    var anySheetOpen: Bool { showGoLive || showStop || showProfiles }

    var canRequestStop: Bool { state.isOnAir && state != .stopping && !busy && !showGoLive && !showStop && !showStopOverProfiles }

    var goLiveBlocker: String? {
        if !serviceReachable {
            return mayBeLive ? "The Streamy service isn't running. The stream may still be live, so check OBS." : "The Streamy service isn't running."
        }
        guard let s = snapshot else { return mayBeLive ? "The stream may still be live, so check OBS." : "Connecting to the Streamy service…" }
        if s.obsConnected, s.atem.signal, s.activeClientId == nil, clients.isEmpty { return "Add a client first." }
        return s.goLiveBlocker
    }

    // MARK: lifecycle

    func start() {
        guard mock == nil, pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        // Separate from the polls: a hung request must not leave an old picture or an old status looking current.
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.checkFreshness()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        previewTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshPreview()
                // Smoother while setting up; lighter on OBS while it's encoding a show.
                try? await Task.sleep(nanoseconds: self?.state.isOnAir == true ? 200_000_000 : 110_000_000)
            }
        }
    }

    private func checkFreshness() {
        let frozen = feed.image != nil && Date().timeIntervalSince(previewAt) > 3
        if frozen != feed.frozen { feed.frozen = frozen }
        if serviceReachable, snapshot != nil, Date().timeIntervalSince(statusAt) > 6 { serviceReachable = false; noteTrouble() }
        updateDock()
    }

    private var dockShowsLive: Bool?
    private func updateDock() {
        guard LaunchOptions.isInteractive, dockShowsLive != isLocked else { return }
        dockShowsLive = isLocked
        NSApp.dockTile.badgeLabel = isLocked ? (mayBeLive ? "LIVE?" : isRehearsal ? "TEST" : "LIVE") : nil
    }

    func refresh() async {
        do {
            let s = try await api.status()
            let before = trouble
            let was = situation
            // Off air nothing but the timestamp changes from one second to the next, so don't redraw for it.
            var same = s
            same.updatedAt = snapshot?.updatedAt ?? s.updatedAt
            if same != snapshot || s.streamState.isOnAir { snapshot = s }
            statusAt = Date()
            if !serviceReachable { serviceReachable = true }
            // An old error is wrong as soon as what it was about has moved on.
            if !busy && actionError != nil && was != situation { actionError = nil }
            if trouble > before || newProblem(in: s) { askForAttention() }
            if s.streamState.isLive {
                if let b = s.telemetry.bitrateKbps { bitrateHistory = (bitrateHistory + [b]).suffix(60) }
            } else if !bitrateHistory.isEmpty { bitrateHistory = [] }
            closeStaleSheets()
            if clients.isEmpty || !clients.contains(where: { $0.id == s.activeClientId }) { reloadClients() }
        } catch {
            if serviceReachable { serviceReachable = false; noteTrouble() }
        }
    }

    /// What an error message could be about: who's loaded, whether we're on air, and what's in the way.
    private var situation: String {
        [snapshot?.activeClientId ?? "", snapshot?.stream.state ?? "", goLiveBlocker ?? "", "\(isRehearsal)"].joined(separator: "|")
    }

    /// How much is wrong right now. When it goes up while the app is in the background, the Dock icon bounces.
    /// Never a sound: this Mac's audio may be in the program mix.
    private var trouble: Int {
        guard let s = snapshot else { return 0 }
        if !serviceReachable { return s.streamState.isOnAir ? 3 : 0 }
        if case .error = s.streamState { return 3 }
        if s.onAirUnverified { return 3 }
        return s.streamState.isLive && s.degraded ? 1 : 0
    }

    /// When each problem was last seen, so a second one gets noticed but one that comes and goes doesn't keep asking.
    private var problemSeen: [String: Date] = [:]
    private func newProblem(in s: StatusSnapshot) -> Bool {
        guard s.streamState.isLive else { problemSeen = [:]; return false }
        let now = Date()
        let fresh = (s.problems ?? []).filter { now.timeIntervalSince(problemSeen[$0.id] ?? .distantPast) > 60 }
        for p in s.problems ?? [] { problemSeen[p.id] = now }
        return !fresh.isEmpty
    }

    private func noteTrouble() { if trouble > 0 { askForAttention() } }

    private func askForAttention() {
        guard LaunchOptions.isInteractive, !NSApp.isActive else { return }
        NSApp.requestUserAttention(.criticalRequest)
    }

    /// The stream or the loaded client can change from the Stream Deck or an AI agent while a sheet is open.
    private func closeStaleSheets() {
        if showGoLive, let pinned = goLiveClient {
            if state.isOnAir {
                showGoLive = false
            } else if snapshot?.activeClientId == pinned.id, isRehearsal != pinned.rehearsal {
                showGoLive = false
                actionError = isRehearsal ? "A rehearsal was loaded while you were confirming. Nothing was started."
                    : "The real show was loaded while you were confirming. Nothing was started."
            } else if snapshot?.activeClientId != pinned.id {
                showGoLive = false
                actionError = "The client changed to \(snapshot?.activeClientName ?? "none") while you were confirming. Nothing was started."
            }
        }
        if (showStop || showStopOverProfiles) && !state.isOnAir { cancelStop() }
    }

    private func refreshPreview() async {
        guard serviceReachable, snapshot?.obsConnected == true else {
            if feed.image != nil { feed.image = nil }
            return
        }
        // Nobody can see it, so don't make OBS draw it. The next picture arrives within a moment of the window showing.
        guard windowVisible || showGoLive else {
            if feed.image != nil { feed.image = nil; previewData = nil } // Never greet anyone with an old picture.
            return
        }
        guard let data = try? await api.preview() else { return }
        if data == previewData, feed.image != nil { previewAt = Date(); return }
        guard let img = NSImage(data: data) else { return }
        feed.image = img; previewData = data
        previewAt = Date()
    }

    private var windowVisible: Bool {
        guard LaunchOptions.isInteractive else { return true }
        return NSApp.windows.contains { $0.canBecomeMain && $0.isVisible && $0.occlusionState.contains(.visible) }
    }

    func reloadClients() {
        guard mock == nil else { return }
        clients = ProfileStore().list()
    }

    // MARK: actions

    func switchClient(_ id: String) {
        guard !isLocked else { return }
        if mock != nil { snapshot?.activeClientId = id; snapshot?.activeClientName = clients.first { $0.id == id }?.clientName; return }
        let name = clients.first { $0.id == id }?.clientName ?? "client"
        run(.switching(name)) { try await self.api.switchClient(id) }
    }

    func setRehearsal(_ on: Bool) {
        guard !isLocked, !busy, let id = snapshot?.activeClientId else { return }
        if mock != nil { snapshot?.rehearsal = on; return }
        run(.switching(snapshot?.activeClientName ?? "client")) { try await self.api.switchClient(id, rehearsal: on) }
    }

    func stopLeftoverRecording() { run { try await self.api.stopRecording() } }

    func requestGoLive() {
        guard goLiveBlocker == nil, !isLocked, !busy, !anySheetOpen, let s = snapshot, let id = s.activeClientId else { return }
        actionError = nil
        goLiveClient = (id, s.activeClientName ?? id, isRehearsal)
        showGoLive = true
    }

    func confirmGoLive() {
        showGoLive = false
        guard let pinned = goLiveClient else { return }
        run(.starting) { try await self.api.startStream(clientId: pinned.id, rehearsal: pinned.rehearsal) }
    }

    func requestStop() {
        guard canRequestStop else { return }
        if showProfiles { showStopOverProfiles = true } else { showStop = true }
    }

    func cancelStop() { showStop = false; showStopOverProfiles = false }

    func confirmStop() {
        cancelStop()
        run(.ending) { try await self.api.stopStream() }
    }

    /// Opens Profiles on a blank client.
    func addClient() {
        guard !anySheetOpen else { return }
        startNewClient = true
        showProfiles = true
    }

    /// For a service that has hung or been stopped. launchd restarts it; the on-air lock is on disk, so a show in progress stays locked.
    func restartService() {
        guard mock == nil, !restartingService else { return }
        restartingService = true
        actionError = nil
        Task {
            let problem = await Task.detached { ServiceControl.restart() }.value
            // Give it a moment to come up before saying it didn't.
            for _ in 0..<20 where problem == nil {
                await self.refresh()
                if self.serviceReachable { break }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            self.actionError = problem ?? (self.serviceReachable ? nil : "The service was restarted but isn't answering yet. Check Diagnostics.")
            self.restartingService = false
        }
    }

    func runPreflight() {
        run { let r = try await self.api.preflight(); await MainActor.run { self.lastPreflight = r } }
    }

    private func run(_ doing: Progress? = nil, _ body: @escaping () async throws -> Void) {
        busy = true
        progress = doing
        actionError = nil
        Task {
            do { try await body() } catch { self.actionError = error.localizedDescription }
            await self.refresh()
            self.busy = false
            self.progress = nil
        }
    }

    /// Called after the Profiles sheet saves. Reloads the active client into OBS when safe.
    func profilesChanged(activeEdited: Bool) {
        reloadClients()
        if activeEdited, !isLocked, let id = snapshot?.activeClientId, mock == nil {
            let practice = isRehearsal && clients.first { $0.id == id }?.rehearsal != nil
            run { try await self.api.switchClient(id, rehearsal: practice) }
        }
    }

    // MARK: mock data (visual QC only)

    static let mockClients: [ClientProfile] = [
        ClientProfile(id: "hillside-church", clientName: "Hillside Church", showTitle: "Sunday Evening Service",
                      destinations: [
                        Destination(id: "m-yt", platform: "YouTube", aspect: .landscape, rtmpURL: "rtmp://a.rtmp.youtube.com/live2"),
                        Destination(id: "m-fb", platform: "Facebook", aspect: .landscape, rtmpURL: "rtmps://live-api-s.facebook.com:443/rtmp/"),
                        Destination(id: "m-ig", platform: "Instagram", aspect: .vertical, rtmpURL: "rtmps://live-upload.instagram.com:443/rtmp/"),
                      ], notes: "Camera 2 is the wide shot. Lower thirds are on the ATEM, key 1.",
                      rehearsal: Destination(id: "m-reh", platform: "YouTube", aspect: .landscape, rtmpURL: "rtmps://a.rtmps.youtube.com:443/live2"), recordShows: true),
        ClientProfile(id: "paper-lantern", clientName: "Paper Lantern Podcast", showTitle: "Episode 48 — Live",
                      destinations: [Destination(id: "m-tw", platform: "Twitch", aspect: .landscape, rtmpURL: "rtmp://live.twitch.tv/app")]),
        ClientProfile(id: "copper-room", clientName: "Copper Room Sessions", showTitle: "Studio Session",
                      destinations: [Destination(id: "m-yt2", platform: "YouTube", aspect: .landscape, rtmpURL: "rtmp://a.rtmp.youtube.com/live2")]),
    ]

    private static func mockBitrate(dipping: Bool) -> [Double] {
        (0..<60).map { (i: Int) -> Double in
            let x = Double(i)
            let wobble: Double = 140 * sin(x / 2.3) + 90 * cos(x / 1.1)
            let dip: Double = dipping && i > 42 ? (x - 42) * 225 : 0
            return 6000 + wobble - dip
        }
    }

    private func applyMock(_ m: MockScenario) {
        let loaded = m != .firstRun && m != .noClient
        clients = m == .firstRun ? [] : Self.mockClients
        var c = Self.mockClients[0]
        var problems: [Problem] = []
        let rehearsal = m == .rehearsal || m == .rehearsing
        let internet = "Check this Mac's internet connection."
        var dests: [DestinationStatus] = [
            DestinationStatus(id: "m-yt", platform: "YouTube", aspect: .landscape, status: .ready),
            DestinationStatus(id: "m-fb", platform: "Facebook", aspect: .landscape, status: .ready),
            DestinationStatus(id: "m-ig", platform: "Instagram", aspect: .vertical, status: .unavailable, detail: "9:16 needs the Aitum Vertical plugin.", reason: .needsPlugin),
        ]
        var stream = StreamWire(state: "standby")
        var telemetry = Telemetry(fps: 30)
        telemetry.audioPeakDb = -14
        var lastShow: ShowSummary?
        if m == .standby || m == .streamFailed {
            lastShow = ShowSummary(clientName: c.clientName, startedAt: Date().addingTimeInterval(-90_000), endedAt: Date().addingTimeInterval(-90_000 + 3_909),
                                   averageBitrateKbps: 5_940, droppedFrames: 41, totalFrames: 117_270, silentSeconds: 0, endedUnexpectedly: m == .streamFailed)
        }
        var obs = true
        var atem = AtemHealth(signal: true, deviceConnected: true, sourceName: "ATEM Program")
        var reasons: [String] = []
        switch m {
        case .standby, .noService:
            break
        case .rehearsal, .rehearsing:
            dests = [DestinationStatus(id: "m-reh", platform: "YouTube", aspect: .landscape, status: m == .rehearsing ? .live : .ready)]
            if m == .rehearsing {
                stream = StreamWire(state: "live", startedAt: Date().addingTimeInterval(-125))
                telemetry = Telemetry(bitrateKbps: 6012, fps: 30, droppedFrames: 0, totalFrames: 3_750, recentDroppedPercent: 0)
                telemetry.audioPeakDb = -11
                bitrateHistory = Self.mockBitrate(dipping: false)
            }
        case .firstRun, .noClient:
            dests = []
        case .linkLost:
            obs = false
            stream = StreamWire(state: "disconnected")
            dests = dests.map { var d = $0; d.status = .unavailable; d.detail = "OBS isn't connected."; d.reason = .offline; return d }
        case .streamFailed:
            stream = StreamWire(state: "error", reason: "The stream ended, but not from here. Check OBS.")
        case .onAir:
            stream = StreamWire(state: "live", startedAt: Date().addingTimeInterval(-(42 * 60 + 18)))
            dests[0].status = .live; dests[1].status = .live
            telemetry = Telemetry(bitrateKbps: 6012, fps: 30, droppedFrames: 0, totalFrames: 76_140, recentDroppedPercent: 0)
            telemetry.audioPeakDb = -11
            bitrateHistory = Self.mockBitrate(dipping: false)
        case .wrongPlace:
            let detail = "OBS is live, but not to \(c.clientName)'s YouTube"
            stream = StreamWire(state: "live", startedAt: Date().addingTimeInterval(-74))
            dests[0].status = .error; dests[0].detail = detail
            dests[1].status = .unavailable; dests[1].detail = "This show was started without Facebook."; dests[1].reason = .notInShow
            telemetry = Telemetry(bitrateKbps: 6012, fps: 30, droppedFrames: 0, totalFrames: 2_220, recentDroppedPercent: 0)
            telemetry.audioPeakDb = -100; telemetry.audioSilentSeconds = 12
            bitrateHistory = Self.mockBitrate(dipping: false)
            problems = [Problem(id: "wrong-place", text: detail, hint: "End the stream, load the client again, then go live."),
                        Problem(id: "silence", text: "No sound for 12 s", hint: "Check the sound desk and the audio source in OBS.")]
            reasons = problems.map(\.text)
        case .degraded, .crowded:
            stream = StreamWire(state: "live", startedAt: Date().addingTimeInterval(-(1 * 3600 + 5 * 60 + 9)))
            dests[0].status = .live; dests[1].status = .reconnecting; dests[1].detail = "Facebook closed the connection."
            telemetry = Telemetry(bitrateKbps: 2140, fps: 29.4, droppedFrames: 312, totalFrames: 117_270, recentDroppedPercent: 3.2)
            telemetry.audioPeakDb = -100; telemetry.audioSilentSeconds = 34
            telemetry.bitrateLow = true
            bitrateHistory = Self.mockBitrate(dipping: true)
            problems = [Problem(id: "silence", text: "No sound for 34 s", hint: "Check the sound desk and the audio source in OBS."),
                        Problem(id: "dropping", text: "Dropping 3.2% of frames", hint: internet),
                        Problem(id: "bitrate", text: "Bitrate dropped to 2.1 Mbps", hint: internet)]
            if m == .degraded { problems.insert(Problem(id: "dest-m-fb", text: "Facebook closed the connection.", hint: "The others are fine. It's retried until it works."), at: 0) }
            reasons = problems.map(\.text)
            if m == .crowded {
                c.clientName = "The Greater Riverside Community Fellowship Podcast Network of Fairview"
                dests += ["LinkedIn", "X", "Twitch", "TikTok", "Vimeo", "Rumble"].map {
                    DestinationStatus(id: $0, platform: $0, aspect: .landscape, status: .error, detail: "\($0) has no stream key.")
                }
                problems.append(Problem(id: "destination", text: "A destination has a problem", hint: "See Destinations."))
                reasons = problems.map(\.text)
                actionError = "Preflight failed — ATEM signal: No video coming into UltraStudio HD Mini; Destination ready: YouTube isn't loaded in OBS. Reload the client."
            }
        case .error:
            obs = false
            stream = StreamWire(state: "disconnected")
            atem = AtemHealth(signal: false, deviceConnected: false, detail: "No ATEM video over USB or the UltraStudio.")
            dests = dests.map { var d = $0; d.status = .unavailable; d.detail = "OBS isn't connected."; d.reason = .offline; return d }
        }
        if !obs { telemetry = Telemetry() }
        snapshot = StatusSnapshot(
            obsConnected: obs, obsDetail: obs ? nil : "OBS WebSocket is off. Turn it on in OBS → Tools → WebSocket Server Settings.",
            atem: atem, activeClientId: loaded ? c.id : nil, activeClientName: loaded ? c.clientName : nil, showTitle: loaded ? c.showTitle : nil,
            stream: stream, telemetry: telemetry, destinations: dests, degraded: !reasons.isEmpty, degradedReasons: reasons,
            multistream: MultistreamSupport(relay: true, aitumVertical: true), updatedAt: Date(), onAirUnverified: m == .linkLost, lastShow: lastShow,
            problems: problems, recording: obs && loaded ? RecordingStatus(active: m == .streamFailed || stream.streamState.isOnAir, wanted: true, startedHere: true, freeGB: 3_500) : nil, rehearsal: rehearsal)
        goLiveClient = (c.id, c.clientName, rehearsal)
        if m == .linkLost { atem.signal = false }
        serviceReachable = m != .noService
        feed.image = MockPreview.image(live: m == .onAir || m == .rehearsing || m == .degraded || m == .crowded || m == .wrongPlace, signal: atem.signal)
    }
}

final class PreviewFeed: ObservableObject {
    @Published var image: NSImage?
    /// The picture on screen is old: the preview stopped updating.
    @Published var frozen = false
}

/// Starts the background service again through launchd. Returns what went wrong, or nil.
enum ServiceControl {
    static func restart() -> String? {
        let label = StreamyInfo.serviceLabel, domain = "gui/\(getuid())"
        if launchctl(["kickstart", "-k", "\(domain)/\(label)"]) { return nil }
        let plist = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
        guard FileManager.default.fileExists(atPath: plist.path) else {
            return "Streamy's service isn't installed on this Mac. Run scripts/install.sh from the Streamy folder."
        }
        guard launchctl(["bootstrap", domain, plist.path]) else { return "macOS wouldn't start Streamy's service. Check Diagnostics." }
        _ = launchctl(["kickstart", "\(domain)/\(label)"])   // loaded isn't the same as running
        return nil
    }

    private static func launchctl(_ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}

enum MockPreview {
    /// A neutral stand-in for the ATEM program feed in QC screenshots.
    static func image(live: Bool, signal: Bool) -> NSImage? {
        guard signal else { return nil }
        let size = NSSize(width: 1280, height: 720)
        return NSImage(size: size, flipped: false) { rect in
            NSColor(white: 0.16, alpha: 1).setFill(); rect.fill()
            NSColor(white: 0.22, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: 560, y: 330, width: 160, height: 160)).fill()
            NSBezierPath(roundedRect: NSRect(x: 470, y: 0, width: 340, height: 300), xRadius: 150, yRadius: 150).fill()
            NSColor(white: 0.12, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 1280, height: 110).fill()
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 34, weight: .semibold), .foregroundColor: NSColor(white: 0.9, alpha: 1)]
            ("Sunday Evening Service" as NSString).draw(at: NSPoint(x: 60, y: 40), withAttributes: attrs)
            return true
        }
    }
}
