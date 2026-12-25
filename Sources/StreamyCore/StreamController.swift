import CDeckLink
import Foundation
import IOKit

// MARK: - Hardware / plugin probes

public enum AtemProbe {
    /// Names of USB devices whose product name contains "ATEM". STREAMY_FAKE_ATEM=1 simulates one and 0 simulates none (mock testing only).
    public static func connectedDevices() -> [String] {
        if ProcessInfo.processInfo.environment["STREAMY_FAKE_ATEM"] == "1" { return ["ATEM Mini Extreme ISO (simulated)"] }
        if ProcessInfo.processInfo.environment["STREAMY_FAKE_ATEM"] == "0" { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var names: [String] = []
        var service = IOIteratorNext(iterator)
        while service != 0 {
            if let name = IORegistryEntryCreateCFProperty(service, "USB Product Name" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String, name.localizedCaseInsensitiveContains("ATEM") {
                names.append(name)
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return names
    }
}

public enum DeckLinkProbe {
    public struct Device: Equatable, Sendable {
        public var name: String
        /// Whether video is arriving on the input; nil when the driver won't say.
        public var signalLocked: Bool?
    }

    /// Blackmagic capture devices such as the UltraStudio. Only reads status, so it never interrupts an input or output.
    /// STREAMY_FAKE_ULTRASTUDIO=<file> simulates one; the file holds "locked", "none" or "unknown" (mock testing only).
    public static func devices() -> [Device] {
        if let path = ProcessInfo.processInfo.environment["STREAMY_FAKE_ULTRASTUDIO"] {
            let state = (try? String(contentsOfFile: path, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
            return [Device(name: "UltraStudio HD Mini", signalLocked: state == "locked" ? true : (state == "none" ? false : nil))]
        }
        var raw = [CDeckLinkDevice](repeating: CDeckLinkDevice(), count: 8)
        let n = cdecklink_read(&raw, Int32(raw.count))
        return raw.prefix(Int(max(0, n))).map { d in
            let name = withUnsafeBytes(of: d.name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return Device(name: name, signalLocked: d.statusKnown ? d.signalLocked : nil)
        }
    }

    /// The card an OBS source is set to. A source with no device chosen, or one that can't be told apart, matches nothing.
    static func match(device: String, hash: String, in cards: [Device]) -> Device? {
        if let exact = cards.first(where: { !$0.name.isEmpty && $0.name == device }) { return exact }
        guard device.isEmpty, !hash.isEmpty else { return nil }
        return cards.count == 1 ? cards[0] : nil
    }
}

public enum PluginProbe {
    /// Looks for installed OBS plugins by bundle-name fragment in the user and system plugin folders.
    public static func installed(_ fragment: String) -> Bool {
        let fm = FileManager.default
        let dirs = [
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/obs-studio/plugins"),
            URL(fileURLWithPath: "/Library/Application Support/obs-studio/plugins"),
            URL(fileURLWithPath: "/Applications/OBS.app/Contents/PlugIns"),
        ]
        for dir in dirs {
            if let items = try? fm.contentsOfDirectory(atPath: dir.path),
               items.contains(where: { $0.lowercased().contains(fragment) }) { return true }
        }
        return false
    }
    public static var aitumVertical: Bool { installed("aitum-vertical") || installed("vertical-canvas") }
}

// MARK: - Controller

/// The single OBS controller. The MCP server owns it; the app and Stream Deck reach it over HTTP,
/// so every surface sees the same state.
public actor StreamController {
    public typealias Log = @Sendable (String) -> Void

    private let obs: OBSClient
    private let profiles = ProfileStore()
    private let keys = StreamKeyStore()
    private let log: Log

    private var persisted = PersistedState.load()
    private var obsDetail: String? = "Connecting to OBS…"
    private var lastConnectAttempt = Date.distantPast

    // Stream state
    private var outputActive = false
    private var outputReconnecting = false
    private var liveStartedAt: Date?
    /// Set from StartStream until OBS says it's live or has given up. Saved, so a service restart can't forget it.
    private var pendingStart: Date? {
        didSet {
            guard pendingStart != oldValue else { return }
            persisted.startingAt = pendingStart
            do { try persisted.save() } catch { log("Couldn't save start state: \(error.localizedDescription)") }
        }
    }
    /// Stop was pressed while OBS was still connecting. OBS refuses a stop then, so it's sent the moment the stream goes live.
    private var stopWhenLive = false
    /// OBS itself said it's stopping, so a slow end isn't mistaken for an ignored stop.
    private var stopAcknowledged = false
    /// A start we gave up waiting for. If OBS goes live after all, it's this client on air, whoever is loaded by then.
    /// `seen`: OBS had already said it was starting, so a later "starting" is a new attempt, not this one.
    private var lateStart: (clientID: String, rehearsal: Bool?, at: Date, stop: Bool, seen: Bool)? {
        didSet { if oldValue != nil && lateStart == nil { needsDestinationLoad = true } }
    }
    private static let lateWindow = 300.0
    /// True after a service restart too: by then OBS has long since said it.
    private var startSeen = true
    /// When OBS said it's starting a stream, whoever asked, until it says how that went.
    /// It's already using the settings it had then, so changing them now would only hide where it's going.
    private var obsStartingAt: Date?
    /// Why OBS's destination can't be changed, or another start sent, right now.
    private var startingBlock: String? {
        if let lateBlock { return lateBlock }
        guard lateStart == nil, let at = obsStartingAt, Date().timeIntervalSince(at) < Self.startGiveUp else { return nil }
        return "OBS is starting a stream right now. Wait for it, press Stop Streaming in OBS, or reopen OBS."
    }
    /// Set while OBS may still go live for someone other than what's loaded now. Its settings and the next start have to wait.
    private var lateBlock: String? {
        guard let late = lateStart, Date().timeIntervalSince(late.at) < Self.lateWindow,
              late.clientID != persisted.activeClientId || (late.rehearsal == true) != (persisted.rehearsal == true) else { return nil }
        let name = profiles.get(late.clientID)?.clientName ?? late.clientID
        return "OBS may still be starting \(name)\(late.rehearsal == true ? "'s rehearsal" : ""). Press Stop Streaming in OBS or reopen OBS, then try again."
    }
    /// Goes up each time a stream ends, so an answer asked for before the end can't bring the show back.
    private var endings = 0
    private static let startGiveUp = ProcessInfo.processInfo.environment["STREAMY_START_GIVE_UP_S"].flatMap(TimeInterval.init) ?? 90
    private var pendingStop: Date?
    private var lastError: String?
    /// When someone here asked to stop, so the end that follows isn't reported as a surprise.
    private var stopRequestedAt: Date?
    /// A start is still checking and nothing has reached OBS, so a stop can cancel it outright.
    private var startPreparing = false
    private var startCancelled = false
    /// OBS just connected and may hold another client's destination.
    private var needsDestinationLoad = false
    private var idlePolls = 0
    /// One switch/start at a time: the actor suspends at every OBS call, so without this they interleave.
    private var commandInFlight = false

    // Telemetry
    private var telemetry = Telemetry()
    private var lastBytes: (bytes: Double, at: Date)?
    private var frameHistory: [(at: Date, skipped: Int, total: Int)] = []
    private var bitrateHistory: [(at: Date, kbps: Double)] = []
    private let audio = AudioMonitor()
    /// Asked for now and then, not with every preview picture. OBS says when it changes.
    private var programScene: (name: String, at: Date)?
    /// Silence shorter than this is a pause, not a problem.
    private static let silenceWarningAfter = 10.0

    // The show in progress, summed up when it ends.
    private var showBitrate: (sum: Double, count: Int) = (0, 0)
    private var showFrames: (skipped: Int, total: Int) = (0, 0)
    private var showSilentSeconds = 0
    private var lastFrames: (skipped: Int, total: Int)?
    /// When OBS last said it was live, so a show whose end nobody saw isn't recorded as longer than it was.
    private var lastLiveAt: Date?

    // What can go wrong on air, noted once a second.
    private var lastStatusAt = Date()
    private var atemLostAt: Date?
    private var renderHistory: [(at: Date, renderSkipped: Int, renderTotal: Int, encodeSkipped: Int, encodeTotal: Int)] = []
    /// OBS quitting mid-show must still be on screen after it's reopened.
    private var keepError = false

    // Recording
    private var recordingActive = false
    private var recordingFreeGB: Double?
    private var recordingAsked = false
    private var recordingIdlePolls = 0
    /// After a lost link, the recording now running may be someone else's.
    private var recordingUnsure = true
    private var recordingPaused = false
    private var lastRecordingSeconds: Double?
    /// When a recording was asked for and OBS didn't answer, so it may have started anyway.
    private var recordingRequestedAt: Date?
    private var recordingError: String?
    private var lastShow: ShowSummary?

    // ATEM / plugins
    private var atem = AtemHealth(signal: false, deviceConnected: false, detail: "Checking ATEM…")
    private var lastAtemCheck = Date.distantPast
    private var multistream = MultistreamSupport(relay: false, aitumVertical: false)

    // What OBS's own stream output is pointed at (server only; never the key).
    private var obsServiceServer: String?
    /// The destination whose key OBS holds. An id, not a yes or no: a rehearsal and a show often share a server address.
    private var obsServiceKeyFor: String?

    // The relay that carries a show to more than one destination.
    private var plan = RelayPlan.load()
    /// OBS is pointed at the relay, with this session.
    private var obsRelaySession: String?
    /// Its last answer about the plan. Kept through a missed answer or two.
    private var relay: RelayStatus?
    private var relayMisses = 0
    /// Per destination: recent counts of frames offered and left out, to tell a slow one now from one that was slow earlier.
    private var relayHistory: [String: [(at: Date, dropped: Int, total: Int)]] = [:]
    /// The most any one destination has missed this show.
    private var relayDropped = 0

    private var loopTask: Task<Void, Never>?

    public init(obsConfig: OBSClient.Config = .local(), log: @escaping Log = { print($0) }) {
        self.obs = OBSClient(config: obsConfig)
        self.log = log
        if persisted.onAir == true { pendingStart = persisted.startingAt }
    }

    public func start() {
        guard loopTask == nil else { return }
        // One queue, so "started" and "stopped" are always handled in the order OBS sent them.
        let (events, queue) = AsyncStream.makeStream(of: OBSSignal.self)
        // Audio meters arrive about 20 times a second, so they skip the queue and go straight to the monitor.
        let audio = audio
        obs.onEvent = { type, data in
            if type == "InputVolumeMeters" { audio.ingest(data) } else { queue.yield(.event(type, data)) }
        }
        obs.onDisconnect = { queue.yield(.disconnected($0)) }
        Task { [weak self] in
            for await signal in events {
                switch signal {
                case .event(let type, let data): await self?.handleEvent(type, data)
                case .disconnected(let reason): await self?.handleDisconnect(reason)
                }
            }
        }
        multistream.aitumVertical = PluginProbe.aitumVertical
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    // MARK: loop

    private func tick() async {
        if !obs.isIdentified {
            guard Date().timeIntervalSince(lastConnectAttempt) >= 3 else { return }
            lastConnectAttempt = Date()
            if obs.config.serverEnabledInOBS == false {
                // Re-read in case the user just enabled it in OBS.
                obs.config = .local()
            }
            do {
                try await obs.connect()
                obsDetail = nil
                if !keepError { lastError = nil }
                lastStatusAt = Date()
                needsDestinationLoad = true; recordingUnsure = true
                log("OBS connected on port \(obs.config.port)")
                await refreshServiceSettings()
                await refreshAtem(force: true)
            } catch {
                obsDetail = describeConnectFailure(error)
                resetStreamState()
                // Whatever is recording after OBS reopens, Streamy didn't start it.
                if !NSWorkspaceProbe.isOBSRunning() { setRecordingHere(false); recordingRequestedAt = nil; lateStart = nil }
                if onAirLatched && !NSWorkspaceProbe.isOBSRunning() {
                    log("OBS has quit; releasing the on-air lock")
                    let asked = stopRequestedAt != nil
                    let wasLive = persisted.liveSince != nil
                    endShow(unexpected: !asked)
                    if !asked {
                        lastError = wasLive ? "OBS quit during the show, so the stream ended." : "OBS quit before the stream started."
                        keepError = true
                    } else { leaveRehearsal() }
                    pendingStart = nil; pendingStop = nil; stopRequestedAt = nil
                    stopWhenLive = false; stopAcknowledged = false; lateStart = nil
                    setOnAir(false)
                }
                await refreshAtem(force: true)
            }
            return
        }
        await pollStream()
        await pollRelay()
        // One missed answer mustn't leave a show in the wrong place unnoticed.
        if outputActive, obsServiceServer == nil, Date().timeIntervalSince(lastStatusAt) < 2 { await refreshServiceSettings() }
        await loadDestinationAfterConnect()
        await refreshAtem(force: false)
        expirePending()
    }

    /// A client picked or edited while OBS was closed is loaded once OBS connects and says it's idle. Never while it is, or may be, live.
    private func loadDestinationAfterConnect() async {
        guard needsDestinationLoad, obs.isIdentified, idlePolls >= 1, !commandInFlight else { return }
        guard !outputActive, !onAirLatched, pendingStart == nil, startingBlock == nil else { return }
        needsDestinationLoad = false
        guard let client = activeProfile, let primary = client.primaryDestination, !loadedAsWanted(client, primary) else { return }
        do { try await exclusively { try await applyDestinations(client) } }
        catch { log("Couldn't load \(client.id) into OBS: \(error.localizedDescription)") }
    }

    private func describeConnectFailure(_ error: Error) -> String {
        if obs.config.serverEnabledInOBS == false {
            return "OBS WebSocket is off. Turn it on in OBS → Tools → WebSocket Server Settings."
        }
        if case OBSClient.OBSError.authFailed = error { return "OBS rejected the WebSocket password." }
        let running = NSWorkspaceProbe.isOBSRunning()
        return running ? "Can't reach OBS WebSocket on port \(obs.config.port)." : "OBS isn't running."
    }

    private func handleDisconnect(_ reason: String) {
        log("OBS disconnected: \(reason)")
        obsDetail = "Lost connection to OBS."
        audio.reset()
        resetStreamState()
    }

    // MARK: on-air latch

    private var onAirLatched: Bool { persisted.onAir == true }

    private func setOnAir(_ on: Bool) {
        guard onAirLatched != on else { return }
        persisted.onAir = on
        if !on { persisted.liveSince = nil; persisted.lastLive = nil }
        do { try persisted.save() } catch { log("Couldn't save on-air state: \(error.localizedDescription)") }
    }

    /// OBS says its stream output is running.
    private func confirmLive() {
        let justStarted = !outputActive
        outputActive = true; pendingStart = nil; obsStartingAt = nil; idlePolls = 0; lastError = nil; keepError = false
        lastLiveAt = Date()
        setOnAir(true)
        if justStarted {
            if let late = lateStart, Date().timeIntervalSince(late.at) < Self.lateWindow {
                log("OBS went live late, for \(late.clientID)")
                if persisted.activeClientId != late.clientID || persisted.rehearsal != late.rehearsal {
                    persisted.activeClientId = late.clientID
                    persisted.rehearsal = late.rehearsal
                    do { try persisted.save() } catch { log("Couldn't save the live client: \(error.localizedDescription)") }
                }
                if late.stop { stopWhenLive = true }
            }
            lateStart = nil
            // The stream may have been started in OBS itself, so look at where it's really going.
            Task { await refreshServiceSettings() }
            Task { await startRecordingIfWanted() }
        }
        if stopWhenLive { sendQueuedStop() }
        // OBS ignored the stop and kept streaming, so if it ends later that's a surprise again.
        if let s = stopRequestedAt, !stopAcknowledged, Date().timeIntervalSince(s) > 20 { stopRequestedAt = nil }
    }

    private func sendQueuedStop() {
        stopWhenLive = false
        pendingStop = Date(); stopRequestedAt = Date()
        log("Sending the stop that was waiting for OBS to connect")
        Task {
            do { try await obs.request("StopStream") } catch {
                log("The waiting stop failed: \(error.localizedDescription)")
                pendingStop = nil; stopRequestedAt = nil
            }
        }
    }

    /// OBS says its stream output has stopped. An end nobody asked for here becomes a visible error.
    private func confirmIdle() {
        endings += 1
        let wasOnAir = onAirLatched
        let surprise = wasOnAir && stopRequestedAt == nil && lastError == nil
        if surprise {
            lastError = pendingStart != nil
                ? "The stream didn't start. Check the destination."
                : "The stream ended, but not from here. Check OBS."
        }
        endShow(unexpected: surprise)
        outputActive = false; outputReconnecting = false; liveStartedAt = nil; obsStartingAt = nil
        pendingStart = nil; pendingStop = nil; stopRequestedAt = nil; idlePolls = 0
        stopWhenLive = false; stopAcknowledged = false; lateStart = nil
        lastBytes = nil; frameHistory = []; bitrateHistory = []; relayHistory = [:]
        setOnAir(false)
        // After a surprise the recording is the only copy, so it keeps rolling until someone decides.
        // A later "stopped" from OBS, such as a failed retry there, isn't that decision.
        if wasOnAir && !surprise { Task { await stopOwnRecording() } }
        if wasOnAir && !surprise && lastError == nil { leaveRehearsal() }
    }

    /// A finished rehearsal goes back to the real show by itself, so the next Go Live isn't a rehearsal by accident.
    private func leaveRehearsal() {
        guard persisted.rehearsal == true else { return }
        persisted.rehearsal = nil
        savePersisted()
        needsDestinationLoad = true
        log("Rehearsal over; back to the show's destinations")
    }

    private func savePersisted() {
        do { try persisted.save() } catch { log("Couldn't save state: \(error.localizedDescription)") }
    }

    private func noteLiveSince(_ date: Date) {
        guard persisted.liveSince == nil else { return }
        persisted.liveSince = date
        savePersisted()
    }

    /// Writes up the show in progress, whichever way it ended, and clears its running totals so none reach the next one.
    private func endShow(unexpected: Bool) {
        defer { showBitrate = (0, 0); showFrames = (0, 0); relayDropped = 0; showSilentSeconds = 0; lastFrames = nil; lastLiveAt = nil }
        guard let started = persisted.liveSince ?? liveStartedAt else { return }
        let end = (lastLiveAt ?? persisted.lastLive).map { Date().timeIntervalSince($0) > 5 ? $0 : Date() } ?? Date()
        let show = ShowSummary(
            clientName: activeProfile?.clientName, startedAt: started, endedAt: max(end, started),
            averageBitrateKbps: showBitrate.count > 0 ? showBitrate.sum / Double(showBitrate.count) : nil,
            droppedFrames: max(showFrames.skipped, relayDropped), totalFrames: showFrames.total,
            silentSeconds: showSilentSeconds, endedUnexpectedly: unexpected, rehearsal: persisted.rehearsal == true)
        lastShow = show
        log(String(format: "%@ ended: %@, %d s, avg %.0f kbps, dropped %d of %d frames, %d s silent%@",
                   persisted.rehearsal == true ? "Rehearsal" : "Show",
                   show.clientName ?? "no client", Int(show.duration), show.averageBitrateKbps ?? 0,
                   show.droppedFrames, show.totalFrames, show.silentSeconds, unexpected ? ", not stopped from here" : ""))
    }

    // MARK: recording

    private func setRecordingHere(_ on: Bool) {
        guard (persisted.recordingHere == true) != on else { return }
        persisted.recordingHere = on ? true : nil
        persisted.recordingSince = on ? Date() : nil
        savePersisted()
    }

    private func refreshRecording() async {
        guard let r = try? await obs.request("GetRecordStatus") else { return }
        recordingActive = r["outputActive"] as? Bool ?? false
        recordingPaused = recordingActive && r["outputPaused"] as? Bool == true
        if recordingActive {
            recordingError = nil; recordingIdlePolls = 0
            let seconds = ((r["outputDuration"] as? Double) ?? Double(r["outputDuration"] as? Int ?? 0)) / 1000
            let began = Date().addingTimeInterval(-seconds)
            // A pause holds the count still; only a new recording makes it go back.
            if let last = lastRecordingSeconds, seconds < last - 1 { setRecordingHere(false) }
            lastRecordingSeconds = seconds
            if let asked = recordingRequestedAt {
                recordingRequestedAt = nil
                // OBS never answered the request, but this began after it, so it's ours after all.
                if began > asked.addingTimeInterval(-2), Date().timeIntervalSince(asked) < 180 {
                    log("The recording started after all")
                    setRecordingHere(true); recordingUnsure = false
                    if !outputActive && !onAirLatched && lastError == nil { await stopOwnRecording() }
                    return
                }
            }
            if persisted.recordingHere == true, let since = persisted.recordingSince {
                if recordingUnsure {
                    // Anything clearly younger than ours was started by someone else while we weren't looking.
                    if began > since.addingTimeInterval(30) { setRecordingHere(false) }
                } else if abs(began.timeIntervalSince(since)) > 10 {
                    // OBS doesn't count time spent paused, so keep up with it.
                    persisted.recordingSince = began; savePersisted()
                }
            }
            recordingUnsure = false
            return
        }
        // Two in a row: right after it's started, OBS can still say it isn't recording.
        recordingIdlePolls += 1; lastRecordingSeconds = nil
        if recordingIdlePolls >= 2 { recordingRequestedAt = nil } // It didn't start, so whatever comes next isn't ours.
        if !recordingAsked && recordingIdlePolls >= 2 { setRecordingHere(false) }
    }

    /// Never blocks or ends a stream: a failure only becomes a warning.
    private func startRecordingIfWanted() async {
        guard activeProfile?.recordShows == true, !recordingAsked else { return }
        recordingAsked = true
        defer { recordingAsked = false }
        // OBS can be set to record by itself when a stream starts. Let it go first, so there's only ever one recording.
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        guard outputActive else { return }
        await refreshRecording()
        guard !recordingActive else { return }
        let asked = Date()
        do {
            try await obs.request("StartRecord", timeout: 15) // A sleeping disk takes a while.
            setRecordingHere(true)
            recordingActive = true; recordingIdlePolls = 0
            log("Recording started with the show")
            // The show may have ended while OBS was answering.
            if !outputActive && lastError == nil { await stopOwnRecording() }
        } catch {
            if case OBSClient.OBSError.requestFailed = error {} else { recordingRequestedAt = asked; recordingIdlePolls = 0 }
            recordingError = error.localizedDescription
            log("Couldn't start the recording: \(error.localizedDescription)")
        }
    }

    private func stopOwnRecording() async {
        recordingError = nil
        guard persisted.recordingHere == true, obs.isIdentified else { return }
        do {
            let r = try await obs.request("StopRecord", timeout: 15)
            setRecordingHere(false)
            recordingActive = false
            if let path = r["outputPath"] as? String { lastShow?.recording = (path as NSString).lastPathComponent }
            log("Recording stopped")
        } catch { log("Couldn't stop the recording: \(error.localizedDescription)") }
    }

    /// For a recording left rolling after a stream ended by itself. Only ever stops one Streamy started.
    public func stopRecording(confirm: Bool) async throws -> CommandResult {
        guard confirm else { throw StreamyError.refused("Stopping the recording needs confirm: true.") }
        guard !streamState.isOnAir, !onAirLatched else { throw StreamyError.liveLocked }
        guard persisted.recordingHere == true else { throw StreamyError.refused("Streamy isn't recording.") }
        await stopOwnRecording()
        guard persisted.recordingHere != true else { throw StreamyError.obs("OBS couldn't stop the recording. Stop it in OBS.") }
        return CommandResult(ok: true, message: "Recording saved.", stream: streamState.wire)
    }

    private func exclusively<T>(_ body: () async throws -> T) async throws -> T {
        guard !commandInFlight else { throw StreamyError.notReady("Another command is still running. Try again in a moment.") }
        commandInFlight = true
        defer { commandInFlight = false }
        return try await body()
    }

    /// Keeps a start (and a stop waiting on it) that OBS hasn't answered yet: losing the link doesn't cancel either.
    private func resetStreamState() {
        outputActive = false; outputReconnecting = false; liveStartedAt = nil; idlePolls = 0; programScene = nil; obsStartingAt = nil
        if !stopWhenLive { pendingStop = nil }
        telemetry = Telemetry(); lastBytes = nil; frameHistory = []; bitrateHistory = []
    }

    private func handleEvent(_ type: String, _ data: OBSClient.JSON) async {
        if type == "CurrentProgramSceneChanged" || type == "SceneNameChanged" { programScene = nil }
        if type == "ExitStarted" { lateStart = nil; pendingStart = nil } // Nothing it was still trying survives that.
        guard type == "StreamStateChanged" else { return }
        let state = data["outputState"] as? String ?? ""
        log("OBS stream state: \(state)")
        switch state {
        case "OBS_WEBSOCKET_OUTPUT_STARTED":
            confirmLive(); outputReconnecting = false
            if liveStartedAt == nil { liveStartedAt = Date() }
            noteLiveSince(liveStartedAt ?? Date())
        case "OBS_WEBSOCKET_OUTPUT_STOPPED":
            confirmIdle()
        case "OBS_WEBSOCKET_OUTPUT_RECONNECTING":
            outputReconnecting = true
        case "OBS_WEBSOCKET_OUTPUT_RECONNECTED":
            outputReconnecting = false
        case "OBS_WEBSOCKET_OUTPUT_STOPPING":
            if stopRequestedAt != nil { stopAcknowledged = true }
        case "OBS_WEBSOCKET_OUTPUT_STARTING":
            obsStartingAt = Date()
            // Live only counts once it's confirmed. This just tells a new attempt, made in OBS, from the one we gave up on.
            if pendingStart != nil { startSeen = true }
            else if lateStart?.seen == false { lateStart?.seen = true }
            else { lateStart = nil }
        default:
            break
        }
    }

    private func expirePending() {
        // "Not live" is also what OBS answers while it's still connecting, so idle polls alone never release a start.
        // It normally reports a failed connection itself; this is only for when it never says anything.
        if let s = pendingStart, Date().timeIntervalSince(s) > Self.startGiveUp, !outputActive, idlePolls >= 2 {
            let late = persisted.activeClientId.map { (clientID: $0, rehearsal: persisted.rehearsal, at: Date(), stop: stopWhenLive, seen: startSeen) }
            let cancelled = stopWhenLive
            confirmIdle()
            lateStart = late
            if !cancelled { lastError = "OBS never started the stream. Check the destination, then OBS." }
        }
        if let late = lateStart, Date().timeIntervalSince(late.at) > Self.lateWindow { lateStart = nil }
        if let s = pendingStop, !stopWhenLive, Date().timeIntervalSince(s) > (stopAcknowledged ? 120 : 20) {
            pendingStop = nil; stopAcknowledged = false
        }
    }

    private func pollStream() async {
        do {
            let ending = endings
            let s = try await obs.request("GetStreamStatus")
            lastStatusAt = Date()
            guard ending == endings else { return }
            let active = s["outputActive"] as? Bool ?? false
            outputReconnecting = s["outputReconnecting"] as? Bool ?? false
            if active {
                confirmLive()
                if liveStartedAt == nil {
                    let ms = (s["outputDuration"] as? Double) ?? Double(s["outputDuration"] as? Int ?? 0)
                    liveStartedAt = Date().addingTimeInterval(-ms / 1000)
                }
                noteLiveSince(liveStartedAt ?? Date())
                // Often enough that a power cut doesn't turn a one-hour show into a three-day one.
                if Date().timeIntervalSince(persisted.lastLive ?? .distantPast) > 60 { persisted.lastLive = Date(); savePersisted() }
            } else {
                // Two idle answers in a row, so a reply that was already in flight can't end a live show.
                idlePolls += 1
                if pendingStart == nil && idlePolls >= 2 && (outputActive || onAirLatched) { confirmIdle() }
            }

            let now = Date()
            let bytes = (s["outputBytes"] as? Double) ?? Double(s["outputBytes"] as? Int ?? 0)
            if active, let last = lastBytes, now > last.at, bytes >= last.bytes {
                let kbps = (bytes - last.bytes) * 8 / 1000 / now.timeIntervalSince(last.at)
                telemetry.bitrateKbps = kbps
                showBitrate.sum += kbps; showBitrate.count += 1
                bitrateHistory.append((now, kbps))
                bitrateHistory.removeAll { now.timeIntervalSince($0.at) > 600 }
            } else if !active {
                telemetry.bitrateKbps = nil
            }
            lastBytes = active ? (bytes, now) : nil

            let skipped = s["outputSkippedFrames"] as? Int ?? 0
            let total = s["outputTotalFrames"] as? Int ?? 0
            telemetry.congestion = active ? (s["outputCongestion"] as? Double) : nil
            if active {
                // OBS starts counting from zero again after it reconnects, so add up what's new each time.
                let restarted = lastFrames.map { total < $0.total || skipped < $0.skipped } ?? true
                showFrames.skipped += restarted ? skipped : skipped - lastFrames!.skipped
                showFrames.total += restarted ? total : total - lastFrames!.total
                lastFrames = (skipped, total)
                let (skipped, total) = showFrames
                if let s = audio.reading().silentSeconds, s >= 1 { showSilentSeconds += 1 }
                frameHistory.append((now, skipped, total))
                frameHistory.removeAll { now.timeIntervalSince($0.at) > 10 }
                if let first = frameHistory.first, total > first.total {
                    telemetry.recentDroppedPercent = Double(skipped - first.skipped) / Double(total - first.total) * 100
                }
            } else {
                frameHistory = []; telemetry.recentDroppedPercent = nil
            }
            telemetry.droppedFrames = active ? max(showFrames.skipped, relayDropped) : nil
            telemetry.totalFrames = active ? showFrames.total : nil

            let stats = try await obs.request("GetStats")
            telemetry.fps = stats["activeFps"] as? Double
            recordingFreeGB = ((stats["availableDiskSpace"] as? Double) ?? (stats["availableDiskSpace"] as? Int).map(Double.init)).map { $0 / 1000 }
            let n = { (k: String) in stats[k] as? Int ?? 0 }
            let sample = (at: now, renderSkipped: n("renderSkippedFrames"), renderTotal: n("renderTotalFrames"),
                          encodeSkipped: n("outputSkippedFrames"), encodeTotal: n("outputTotalFrames"))
            if let last = renderHistory.last, sample.encodeTotal < last.encodeTotal || sample.renderTotal < last.renderTotal { renderHistory = [] }
            renderHistory.append(sample)
            renderHistory.removeAll { now.timeIntervalSince($0.at) > 10 }
            await refreshRecording()
        } catch {
            if !obs.isIdentified { handleDisconnect(error.localizedDescription) }
        }
    }

    private func refreshAtem(force: Bool) async {
        guard force || Date().timeIntervalSince(lastAtemCheck) >= 2 else { return }
        lastAtemCheck = Date()
        defer { if atem.signal { atemLostAt = nil } else if atemLostAt == nil { atemLostAt = Date() } }
        let usb = !AtemProbe.connectedDevices().isEmpty
        let cards = DeckLinkProbe.devices()
        let connected = usb || cards.contains { $0.signalLocked == true }
        let absent = "No ATEM video over USB or the UltraStudio."
        guard obs.isIdentified else {
            atem = AtemHealth(signal: false, deviceConnected: connected, detail: connected ? "OBS isn't connected." : absent)
            return
        }
        do {
            // Looked up every time, so swapping cables or sources in OBS is picked up without a restart.
            var results: [AtemHealth] = []
            for source in try await findAtemSources() {
                let active = try await obs.request("GetSourceActive", ["sourceName": source.name])
                results.append(health(of: source, inProgram: active["videoActive"] as? Bool ?? false, usb: usb, cards: cards))
            }
            atem = results.first(where: \.signal) ?? results.first(where: \.deviceConnected) ?? results.first
                ?? AtemHealth(signal: false, deviceConnected: connected, detail: connected ? "No OBS source uses the ATEM." : absent)
        } catch {
            atem = AtemHealth(signal: false, deviceConnected: connected, detail: "Couldn't read the ATEM source from OBS.")
        }
    }

    private func health(of source: AtemSource, inProgram: Bool, usb: Bool, cards: [DeckLinkProbe.Device]) -> AtemHealth {
        let outOfProgram = "ATEM source “\(source.name)” isn't in the program scene."
        switch source.path {
        case .usb:
            return AtemHealth(signal: usb && inProgram, deviceConnected: usb, sourceName: source.name, connection: "USB",
                              detail: !usb ? "ATEM isn't connected over USB." : (inProgram ? nil : outOfProgram))
        case .deckLink(let device, let hash):
            // OBS keeps passing black frames from a capture card with no input, so the driver has to confirm the signal.
            guard let card = DeckLinkProbe.match(device: device, hash: hash, in: cards) else {
                return AtemHealth(signal: false, deviceConnected: false, sourceName: source.name,
                                  detail: "The capture device for “\(source.name)” isn't connected.")
            }
            let detail: String? = card.signalLocked == nil ? "Couldn't read the input on \(card.name)."
                : card.signalLocked == false ? "No video coming into \(card.name)." : (inProgram ? nil : outOfProgram)
            return AtemHealth(signal: detail == nil, deviceConnected: true, sourceName: source.name, connection: card.name, detail: detail)
        }
    }

    private struct AtemSource {
        enum Path { case usb, deckLink(device: String, hash: String) }
        var name: String
        var path: Path
    }

    /// OBS inputs that can carry the ATEM: USB video capture (by device name, else by an input named "ATEM…") and Blackmagic capture cards.
    private func findAtemSources() async throws -> [AtemSource] {
        let list = try await obs.request("GetInputList")
        var found: [AtemSource] = [], fallback: [AtemSource] = []
        for input in list["inputs"] as? [OBSClient.JSON] ?? [] {
            guard let name = input["inputName"] as? String else { continue }
            let kind = (input["inputKind"] as? String ?? "").lowercased()
            let isCard = kind.hasPrefix("decklink-input")
            let isCamera = kind.contains("av_capture") || kind.contains("avcapture") || kind.contains("capture_card")
            if isCard || isCamera {
                let settings = (try? await obs.request("GetInputSettings", ["inputName": name]))?["inputSettings"] as? OBSClient.JSON ?? [:]
                if isCard {
                    found.append(AtemSource(name: name, path: .deckLink(device: settings["device_name"] as? String ?? "",
                                                                        hash: settings["device_hash"] as? String ?? "")))
                    continue
                }
                let device = [settings["device_name"], settings["device"]].compactMap { $0 as? String }.joined(separator: " ")
                if device.localizedCaseInsensitiveContains("ATEM") { found.append(AtemSource(name: name, path: .usb)); continue }
            }
            if name.localizedCaseInsensitiveContains("ATEM") { fallback.append(AtemSource(name: name, path: .usb)) }
        }
        return found + fallback
    }

    private func refreshServiceSettings() async {
        guard obs.isIdentified else { return }
        do {
            let r = try await obs.request("GetStreamServiceSettings")
            let settings = r["streamServiceSettings"] as? OBSClient.JSON ?? [:]
            obsServiceServer = settings["server"] as? String ?? ""
            obsRelaySession = obsServiceServer == RelayPlan.server ? settings["key"] as? String : nil
            if let client = activeProfile, let primary = client.primaryDestination, let key = keys.key(for: primary.id) {
                obsServiceKeyFor = (settings["key"] as? String) == key ? primary.id : nil
            } else {
                obsServiceKeyFor = nil
            }
        } catch {
            obsServiceServer = nil; obsServiceKeyFor = nil; obsRelaySession = nil
        }
    }

    // MARK: relay

    /// Asked once a second, and only for a client that has somewhere extra to go.
    private func pollRelay() async {
        guard let client = activeProfile, outputs(for: client).count > 1 || viaRelay(client) else { relay = nil; relayMisses = 0; multistream.relay = false; return }
        let answer = await RelayClient.status(session: plan?.session ?? "none")
        let was = multistream.relay
        if let answer { relay = answer; relayMisses = 0; multistream.relay = true } else {
            relayMisses += 1
            if relayMisses >= 3 { relay = nil; multistream.relay = false }
        }
        if was != multistream.relay {
            log(multistream.relay ? "The relay is answering" : "The relay isn't answering")
            needsDestinationLoad = true // Off air only, and then to all the destinations or to just the first.
        }
        guard outputActive, let relay else { return }
        let now = Date()
        for o in relay.outputs {
            var h = relayHistory[o.id] ?? []
            if let last = h.last, o.totalFrames < last.total { h = [] }
            h.append((now, o.droppedFrames, o.totalFrames))
            h.removeAll { now.timeIntervalSince($0.at) > 10 }
            relayHistory[o.id] = h
            relayDropped = max(relayDropped, o.droppedFrames)
        }
    }

    /// The share of a destination's frames left out in the last ten seconds, in percent.
    private func relayDropPercent(_ id: String) -> Double {
        guard let h = relayHistory[id], let a = h.first, let b = h.last, b.total > a.total else { return 0 }
        return Double(b.dropped - a.dropped) / Double(b.total - a.total) * 100
    }

    /// What stops a destination from being streamed to, whatever the relay or OBS are doing.
    private func fault(_ d: Destination, shared: Set<String>) -> String? {
        if shared.contains(d.id) { return Self.sharedIDMessage(d) }
        guard let key = keys.key(for: d.id) else { return "\(d.platform) has no stream key." }
        if persisted.rehearsal == true, isShowKey(key) { return Self.rehearsalKeyMessage }
        if d.rtmpURL.isEmpty { return "\(d.platform) has no RTMP URL." }
        return nil
    }

    /// The 16:9 destinations that can be streamed to, the first one first. The program is never sent to a 9:16 one.
    private func outputs(for client: ClientProfile) -> [Destination] {
        let shared = profiles.sharedDestinationIDs()
        var used = Set<String>()
        return client.destinations.filter { d in
            // A platform takes one stream per key, so the same one twice would have the two throw each other off.
            d.aspect == .landscape && fault(d, shared: shared) == nil && used.insert(d.rtmpURL + "\n" + (keys.key(for: d.id) ?? "")).inserted
        }
    }

    /// OBS is pointed at the relay, and the relay's plan is exactly this client.
    private func viaRelay(_ client: ClientProfile) -> Bool {
        guard let plan, obsRelaySession == plan.session else { return false }
        return plan.covers(client, rehearsal: persisted.rehearsal == true, outputs: outputs(for: client))
    }

    /// Where OBS's stream would go right now, by destination id.
    private func reaching(_ client: ClientProfile) -> [String] {
        if viaRelay(client) { return plan?.outputs.map(\.id) ?? [] }
        return client.primaryDestination.map { primaryLoaded($0) ? [$0.id] : [] } ?? []
    }

    /// Whether what OBS holds is the best that's possible: every destination when the relay is there, else the first.
    private func loadedAsWanted(_ client: ClientProfile, _ primary: Destination) -> Bool {
        multistream.relay && outputs(for: client).count > 1 ? viaRelay(client) : !viaRelay(client) && primaryLoaded(primary)
    }

    // MARK: derived state

    private var activeProfile: ClientProfile? {
        guard let p = persisted.activeClientId.flatMap({ profiles.get($0) }) else { return nil }
        guard persisted.rehearsal == true else { return p }
        // If the rehearsal stream was removed, load nothing rather than quietly falling back to the public one.
        return p.rehearsing ?? ClientProfile(id: p.id, clientName: p.clientName, showTitle: p.showTitle, destinations: [])
    }

    public var streamState: StreamState {
        if !obs.isIdentified {
            // OBS quitting mid-show is the news, not that it's now disconnected.
            if keepError, let e = lastError { return .error(reason: e) }
            return .disconnected
        }
        if pendingStop != nil { return .stopping }
        if outputActive { return .live(startedAt: liveStartedAt ?? Date()) }
        if onAirLatched && pendingStart == nil { return .connecting } // reconnected; waiting for OBS to say
        if pendingStart != nil { return .connecting }
        if let e = lastError { return .error(reason: e) }
        return .standby
    }

    private static func sharedIDMessage(_ d: Destination) -> String {
        "\(d.platform) has the same id as another destination, so their stream keys would mix. Remove it and add it again in Profiles."
    }

    private static let rehearsalKeyMessage = "The rehearsal stream uses a real show's stream key. Give it a key of its own in Profiles."

    /// A rehearsal on a show's key would go out to that show's audience.
    private func isShowKey(_ key: String) -> Bool {
        profiles.list().flatMap(\.destinations).contains { keys.key(for: $0.id) == key }
    }

    private func primaryLoaded(_ primary: Destination) -> Bool {
        if let client = activeProfile, client.primaryDestination?.id == primary.id, viaRelay(client) { return true }
        return obsServiceServer == primary.rtmpURL && obsServiceKeyFor == primary.id
    }

    private func destinationStatuses(for client: ClientProfile?) -> [DestinationStatus] {
        guard let client else { return [] }
        let primaryID = client.primaryDestination?.id
        let shared = profiles.sharedDestinationIDs()
        let relayed = viaRelay(client), usable = Set(outputs(for: client).map(\.id))
        return client.destinations.map { d in
            func status(_ s: DestinationState, _ detail: String? = nil, _ reason: UnavailableReason? = nil) -> DestinationStatus {
                DestinationStatus(id: d.id, platform: d.platform, aspect: d.aspect, status: s, detail: detail, reason: reason)
            }
            if let fault = fault(d, shared: shared) { return status(.error, fault) }
            if !obs.isIdentified, d.aspect == .landscape { return status(.unavailable, "OBS isn't connected.", .offline) }
            if relayed, let i = plan?.outputs.firstIndex(where: { $0.id == d.id }) {
                guard outputActive else { return status(.ready) }
                // OBS is live, but the relay may have only just restarted, or may be gone.
                guard let o = relay?.outputs.first(where: { $0.id == plan?.outputs[i].id }), relay?.receiving == true else {
                    return status(.reconnecting, "\(d.platform) is waiting for Streamy's relay.")
                }
                switch o.phase {
                case .live: return status(.live)
                case .idle, .connecting: return status(.connecting, "Connecting to \(d.platform)…")
                case .reconnecting: return status(.reconnecting, o.detail ?? "\(d.platform) is reconnecting.")
                case .refused: return status(.error, o.detail ?? "\(d.platform) refused the stream.")
                }
            }
            if d.id == primaryID {
                if outputActive {
                    if obsServiceServer != nil && !primaryLoaded(d) {
                        return status(.error, "OBS is live, but not to \(client.clientName)'s \(d.platform)")
                    }
                    return status(outputReconnecting ? .reconnecting : .live)
                }
                if !primaryLoaded(d) { return status(.error, startingBlock ?? "\(d.platform) isn't loaded in OBS. Reload the client.") }
                return status(.ready)
            }
            if d.aspect == .vertical {
                return multistream.aitumVertical
                    ? status(.unavailable, "Aitum Vertical output is set up in OBS, not by this app yet.", .setUpInOBS)
                    : status(.unavailable, "9:16 needs the Aitum Vertical plugin.", .needsPlugin)
            }
            if !usable.contains(d.id) { return status(.error, "\(d.platform) has the same server and stream key as another destination. Give it its own in Profiles.") }
            if !multistream.relay { return status(.unavailable, "Streamy's relay isn't running, so only the first destination can be reached. Run the installer again.", .relayOff) }
            return outputActive ? status(.unavailable, "This show was started without \(d.platform).", .notInShow)
                : status(.error, startingBlock ?? "\(d.platform) isn't loaded in OBS. Reload the client.")
        }
    }

    public func snapshot() -> StatusSnapshot {
        let client = activeProfile
        let dests = destinationStatuses(for: client)
        var telemetry = telemetry
        let sound = audio.reading()
        telemetry.audioPeakDb = sound.peakDb
        telemetry.audioSilentSeconds = sound.silentSeconds
        let problems = currentProblems(client: client, destinations: dests, sound: sound, telemetry: &telemetry)
        let reasons = problems.map(\.text)
        return StatusSnapshot(
            obsConnected: obs.isIdentified, obsDetail: obs.isIdentified ? nil : obsDetail, atem: atem,
            activeClientId: client?.id, activeClientName: client?.clientName, showTitle: client?.showTitle,
            stream: streamState.wire, telemetry: telemetry, destinations: dests,
            degraded: !reasons.isEmpty, degradedReasons: reasons, multistream: multistream, updatedAt: Date(),
            onAirUnverified: onAirLatched && !obs.isIdentified, lastShow: lastShow,
            problems: problems, recording: obs.isIdentified ? recordingStatus : nil, rehearsal: persisted.rehearsal == true)
    }

    private var recordingStatus: RecordingStatus {
        RecordingStatus(active: recordingActive, wanted: activeProfile?.recordShows == true,
                        startedHere: persisted.recordingHere == true, freeGB: recordingFreeGB)
    }

    /// Everything wrong right now, worst first: the first one is what the menu bar and the Stream Deck have room for.
    private func currentProblems(client: ClientProfile?, destinations: [DestinationStatus], sound: AudioMonitor.Reading,
                                 telemetry: inout Telemetry) -> [Problem] {
        var out: [Problem] = []
        func add(_ id: String, _ text: String, _ hint: String) { out.append(Problem(id: id, text: text, hint: hint)) }
        let internet = "Check this Mac's internet connection."
        let now = Date()
        let primary = client?.primaryDestination?.id
        // Nothing is worse than a show in the wrong place, so it comes before everything else.
        let relayed = client.map(viaRelay) ?? false
        if outputActive, !relayed, let wrong = destinations.first(where: { $0.id == primary && $0.status == .error }) {
            add("wrong-place", wrong.detail ?? "The stream isn't going to the right place", "End the stream, load the client again, then go live.")
        }
        if outputActive, let client, primary == nil {
            add("wrong-place", "OBS is live, but \(client.clientName) has nowhere to stream in 16:9", "Check in OBS where the stream is going.")
        }
        if outputActive && obs.isIdentified {
            let quiet = now.timeIntervalSince(lastStatusAt)
            let hung = quiet > 6
            if hung {
                // Old numbers would look like a healthy stream.
                telemetry.bitrateKbps = nil; telemetry.recentDroppedPercent = nil; telemetry.congestion = nil; telemetry.fps = nil
                add("obs-hung", "OBS hasn't answered for \(Int(quiet)) s", "Look at OBS. It may have frozen.")
            }
            if relayed {
                let sent = destinations.filter { d in plan?.outputs.contains { $0.id == d.id } == true }
                let down = sent.filter { $0.status == .reconnecting || $0.status == .error }
                if outputReconnecting || relay?.receiving != true {
                    add("relay", "Streamy's relay stopped", "It restarts by itself, and OBS reconnects to it.")
                } else if down.count == sent.count {
                    add("reconnecting", "No destination is receiving the stream", internet)
                } else {
                    for d in down {
                        // The words match the destination's own line, so the app shows them once.
                        add("dest-\(d.id)", d.detail ?? "\(d.platform) isn't receiving the stream",
                            d.status == .error ? "Check its stream key, and that the event is still open there. The others are fine." : "The others are fine. It's retried until it works.")
                    }
                }
            } else if outputReconnecting { add("reconnecting", "Stream is reconnecting", internet) }
            if let s = sound.silentSeconds, s >= Self.silenceWarningAfter {
                add("silence", "No sound for \(Int(s)) s", "Check the sound desk and the audio source in OBS.")
            }
            if !hung, let lost = atemLostAt, now.timeIntervalSince(lost) >= 3 {
                add("atem", "No ATEM video", atem.detail ?? "Check the cable from the ATEM.")
            }
            if relayed {
                for o in plan?.outputs ?? [] where relayDropPercent(o.id) >= 1 && destinations.contains(where: { $0.id == o.id && $0.status == .live }) {
                    telemetry.recentDroppedPercent = max(telemetry.recentDroppedPercent ?? 0, relayDropPercent(o.id))
                    add("dropping-\(o.id)", String(format: "%@ is missing %.0f%% of frames", o.platform, max(1, relayDropPercent(o.id))),
                        "This Mac's upload may be too slow for \(plan?.outputs.count ?? 2) destinations at once.")
                }
            } else if let p = telemetry.recentDroppedPercent, p >= 1 { add("dropping", String(format: "Dropping %.1f%% of frames", p), internet) }
            // Judged on the last few seconds against the best of the last ten minutes, so a collapse that lasts still counts.
            let recent = bitrateHistory.suffix(3).map(\.kbps)
            if telemetry.bitrateKbps != nil, let start = liveStartedAt, now.timeIntervalSince(start) > 15, recent.count == 3,
               let peak = bitrateHistory.map(\.kbps).max(), recent.reduce(0, +) / 3 < peak * 0.6 {
                telemetry.bitrateLow = true
                add("bitrate", String(format: "Bitrate dropped to %.1f Mbps", recent.reduce(0, +) / 3000), internet)
            }
            if let c = telemetry.congestion, c >= 0.5 { add("congestion", "Network congestion", internet) }
            if !hung, let a = renderHistory.first, let b = renderHistory.last, b.at.timeIntervalSince(a.at) >= 5 {
                let share = { (skipped: Int, total: Int) in total > 0 ? Double(skipped) / Double(total) : 0 }
                if share(b.encodeSkipped - a.encodeSkipped, b.encodeTotal - a.encodeTotal) >= 0.02
                    || share(b.renderSkipped - a.renderSkipped, b.renderTotal - a.renderTotal) >= 0.02 {
                    add("overload", "This Mac can't keep up", "Close other apps, or lower the output size in OBS.")
                }
            }
            if let start = liveStartedAt, now.timeIntervalSince(start) > 8, !recordingActive, activeProfile?.recordShows == true {
                add("recording", "Not recording", recordingError ?? "Start a recording in OBS.")
            }
            if recordingPaused, activeProfile?.recordShows == true { add("recording", "Recording is paused", "Resume it in OBS.") }
            if recordingActive && recordingStatus.lowSpace {
                add("disk", String(format: "Only %.0f GB left to record", recordingFreeGB ?? 0), "Free up space on the recording disk.")
            }
        }
        if outputActive && client == nil { add("no-client", "OBS is live, but no client is loaded", "The stream was started in OBS.") }
        if let s = pendingStart, pendingStop == nil, now.timeIntervalSince(s) > 20 {
            add("connecting", "OBS is still connecting", "End Stream cancels it.")
        }
        // On air, an extra one that can't run yet isn't news.
        if !outputActive, destinations.contains(where: { $0.status == .error }) {
            add("destination", "A destination has a problem", "See Destinations.")
        }
        return out
    }

    public func clients() -> [ClientSummary] {
        profiles.list().map { ClientSummary(profile: $0, active: $0.id == persisted.activeClientId, keys: keys) }
    }

    // MARK: commands

    public struct SwitchResult: Codable, Sendable {
        public var clientId: String
        public var clientName: String
        public var rehearsal: Bool
        public var loadedIntoOBS: Bool
        public var notes: [String]
    }

    /// Loading a client always loads the show, unless rehearsal is asked for by name.
    public func switchClient(_ id: String, rehearsal: Bool = false) async throws -> SwitchResult {
        try await exclusively { try await performSwitch(id, rehearsal: rehearsal) }
    }

    private func performSwitch(_ id: String, rehearsal: Bool) async throws -> SwitchResult {
        if onAirLatched && !obs.isIdentified {
            throw StreamyError.notReady("Lost contact with OBS and the stream may still be live, so switching is locked. Check OBS.")
        }
        if streamState.isOnAir || onAirLatched { throw StreamyError.liveLocked }
        guard let saved = profiles.get(id) else { throw StreamyError.notFound("No client with id “\(id)”.") }
        guard let profile = rehearsal ? saved.rehearsing : saved else {
            throw StreamyError.validation("\(saved.clientName) has no rehearsal stream. Add one in Profiles.")
        }
        persisted.activeClientId = profile.id
        persisted.rehearsal = rehearsal ? true : nil
        try persisted.save()
        lastError = nil; keepError = false
        log("Active client → \(profile.id)\(rehearsal ? " (rehearsal)" : "")")
        var notes: [String] = []
        var loaded = false
        if obs.isIdentified {
            do {
                try await applyDestinations(profile)
                loaded = true
            } catch {
                notes.append(error.localizedDescription)
            }
        } else {
            notes.append("OBS isn't connected; destinations load when it connects or before Go Live.")
        }
        if loaded {
            let missing = destinationStatuses(for: activeProfile).filter { $0.status != .ready }
            for d in missing { notes.append("Not streaming to \(d.platform): \(d.detail ?? "not ready")") }
        }
        return SwitchResult(clientId: profile.id, clientName: profile.clientName, rehearsal: rehearsal, loadedIntoOBS: loaded, notes: notes)
    }

    /// Points OBS's stream output at the client's destination, or at the relay when there's more than one. Never logs a key.
    private func applyDestinations(_ profile: ClientProfile) async throws {
        guard let primary = profile.primaryDestination else {
            throw StreamyError.validation(profile.destinations.isEmpty ? "\(profile.clientName) has no destinations."
                                         : "\(profile.clientName) only has 9:16 destinations, which need the Aitum Vertical plugin.")
        }
        guard !primary.rtmpURL.isEmpty else { throw StreamyError.validation("\(primary.platform) has no RTMP URL.") }
        if let startingBlock { needsDestinationLoad = true; throw StreamyError.notReady(startingBlock) }
        guard !profiles.sharedDestinationIDs().contains(primary.id) else { throw StreamyError.validation(Self.sharedIDMessage(primary)) }
        guard let key = keys.key(for: primary.id) else { throw StreamyError.validation("\(primary.platform) has no stream key.") }
        if persisted.rehearsal == true, isShowKey(key) { throw StreamyError.validation(Self.rehearsalKeyMessage) }
        let all = outputs(for: profile)
        if all.count > 1 {
            let next = plan.flatMap { $0.covers(profile, rehearsal: persisted.rehearsal == true, outputs: all) ? $0 : nil }
                ?? RelayPlan(clientId: profile.id, rehearsal: persisted.rehearsal == true, outputs: all.map(RelayPlan.Output.init))
            if next != plan { try next.save(); plan = next }
            let answer = await RelayClient.status(session: next.session)
            relay = answer; relayMisses = 0; multistream.relay = answer != nil
            if answer?.known == true {
                try await obs.request("SetStreamServiceSettings", [
                    "streamServiceType": "rtmp_custom",
                    "streamServiceSettings": ["server": RelayPlan.server, "key": next.session, "use_auth": false],
                ])
                await refreshServiceSettings()
                log("Loaded \(profile.id) into OBS: \(all.map(\.platform).joined(separator: ", ")), through the relay")
                return
            }
            log("The relay isn't answering, so only \(primary.platform) can be loaded")
        }
        try await obs.request("SetStreamServiceSettings", [
            "streamServiceType": "rtmp_custom",
            "streamServiceSettings": ["server": primary.rtmpURL, "key": key, "use_auth": false],
        ])
        await refreshServiceSettings()
        log("Loaded \(profile.id) primary destination (\(primary.platform)) into OBS")
    }

    public func preflight() async -> PreflightReport {
        await refreshServiceSettings()
        await refreshAtem(force: true)
        let client = activeProfile
        var checks: [PreflightCheck] = []
        func add(_ id: String, _ label: String, _ r: PreflightCheck.Result, _ d: String) {
            checks.append(PreflightCheck(id: id, label: label, result: r, detail: d))
        }
        add("obs", "OBS connected", obs.isIdentified ? .pass : .fail, obs.isIdentified ? "Connected" : (obsDetail ?? "Not connected"))
        add("atem", "ATEM signal", atem.signal ? .pass : .fail, atem.signal ? "Receiving video from \(atem.sourceName ?? "ATEM")\(atem.connection.map { " (\($0))" } ?? "")" : (atem.detail ?? "No signal"))
        if let client {
            add("client", "Client loaded", .pass, "\(client.clientName) — \(client.showTitle)")
            let dests = destinationStatuses(for: client)
            let ready = dests.filter { $0.status == .ready || $0.status == .live }
            add("destinations", "Destination ready", ready.isEmpty ? .fail : .pass,
                ready.isEmpty ? (dests.first(where: { $0.status == .error })?.detail ?? "No destination ready") : "\(ready.map(\.platform).joined(separator: ", ")) ready")
            let unavailable = dests.filter { $0.status == .unavailable && $0.id != client.primaryDestination?.id }
            if !unavailable.isEmpty {
                add("multistream", "Extra destinations", .warn, unavailable.map { "\($0.platform) (\($0.aspect.rawValue)): \($0.detail ?? "")" }.joined(separator: "; "))
            }
            for d in dests where d.status == .error && d.id != client.primaryDestination?.id {
                add("dest-\(d.id)", d.platform, .warn, d.detail ?? "Problem")
            }
        } else {
            add("client", "Client loaded", .fail, "No client is loaded.")
        }
        // A warning, never a failure: a quiet room before the show is normal.
        let sound = audio.reading()
        if obs.isIdentified {
            if let peak = sound.peakDb, sound.silentSeconds == nil {
                add("audio", "Sound", .pass, String(format: "Sound is arriving (peak %.0f dB)", peak))
            } else if let s = sound.silentSeconds {
                add("audio", "Sound", .warn, "No sound for \(Int(s)) s. Check the audio source in OBS.")
            } else {
                add("audio", "Sound", .warn, "OBS isn't reporting audio levels.")
            }
        }
        if obs.isIdentified, client != nil {
            let r = recordingStatus
            let space = r.freeGB.map { String(format: "%.0f GB free", $0) } ?? "free space unknown"
            if r.lowSpace { add("recording", "Recording", .warn, "The recording disk is nearly full: \(space).") }
            else if r.wanted { add("recording", "Recording", .pass, r.active ? "Already recording, \(space)" : "Starts with the show, \(space)") }
            else { add("recording", "Recording", r.active ? .pass : .warn, r.active ? "OBS is recording, \(space)" : "This show won't be recorded by Streamy.") }
        }
        if persisted.rehearsal == true { add("rehearsal", "Rehearsal", .pass, "Marked as a rehearsal. Streamy can't check that the stream is private.") }
        add("idle", "Not already live", streamState.isOnAir ? .fail : .pass, streamState.isOnAir ? "Already on air" : "Standing by")
        return PreflightReport(clientId: client?.id, clientName: client?.clientName, checks: checks)
    }

    public struct CommandResult: Codable, Sendable {
        public var ok: Bool
        public var message: String
        public var stream: StreamWire
    }

    /// `rehearsal` has to match what's loaded, so nobody goes public thinking it's practice, or the other way round.
    public func startStream(confirm: Bool, clientId: String?, rehearsal: Bool = false) async throws -> CommandResult {
        guard confirm else { throw StreamyError.refused("start_stream needs confirm: true.") }
        guard rehearsal == (persisted.rehearsal == true) else {
            throw StreamyError.refused(rehearsal ? "The real show is loaded, not a rehearsal. Nothing was started."
                                                 : "A rehearsal is loaded, not the real show. Nothing was started.")
        }
        return try await exclusively { try await performStart(clientId: clientId) }
    }

    private func performStart(clientId: String?) async throws -> CommandResult {
        guard let client = activeProfile else { throw StreamyError.notReady("No client is loaded.") }
        guard let clientId, clientId == client.id else {
            throw StreamyError.refused("client_id must match the loaded client (“\(client.id)”). Nothing was started.")
        }
        if streamState.isOnAir || onAirLatched { throw StreamyError.refused("Already on air.") }
        if let startingBlock { throw StreamyError.notReady(startingBlock) }
        startPreparing = true; startCancelled = false
        defer { startPreparing = false }
        // Re-apply right before going live so OBS can't hold a stale destination.
        let promised = reaching(client)
        if obs.isIdentified { try? await applyDestinations(client) }
        let report = await preflight()
        if report.overall == .fail {
            let why = report.checks.filter { $0.result == .fail }.map { "\($0.label): \($0.detail)" }.joined(separator: "; ")
            throw StreamyError.notReady("Preflight failed — \(why)")
        }
        // Last look: OBS must hold exactly this client's destination at the moment we start.
        guard report.clientId == client.id, let primary = client.primaryDestination, primaryLoaded(primary) else {
            throw StreamyError.notReady("OBS isn't holding \(client.clientName)'s destination. Nothing was started.")
        }
        // The relay may have stopped since the sheet was opened. Never start a show that quietly leaves someone out.
        let lost = promised.filter { !reaching(client).contains($0) }
        guard lost.isEmpty else {
            let names = client.destinations.filter { lost.contains($0.id) }.map(\.platform).joined(separator: ", ")
            throw StreamyError.notReady("\(names) can't be reached right now. Nothing was started. Check Destinations, then go live again.")
        }
        guard !startCancelled else { throw StreamyError.refused("Stopped before it started. Nothing was sent.") }
        startPreparing = false // Nothing suspends between here and pendingStart, so a stop always lands on one side or the other.
        lastError = nil; keepError = false; stopRequestedAt = nil; idlePolls = 0
        recordingError = nil
        stopWhenLive = false; stopAcknowledged = false; startSeen = false
        let earlier = lateStart
        lateStart = nil
        pendingStart = Date()
        setOnAir(true)
        do {
            try await obs.request("StartStream")
        } catch {
            let message = "OBS couldn't start the stream: \(error.localizedDescription)"
            if case OBSClient.OBSError.requestFailed = error {
                pendingStart = nil; pendingStop = nil; stopWhenLive = false
                setOnAir(false) // OBS answered no, so it isn't live.
                lastError = message
                if !outputActive, let earlier { // It may be why OBS said no. Going live is the newer wish, so an old stop doesn't count.
                    lateStart = (earlier.clientID, earlier.rehearsal, earlier.at, false, earlier.seen)
                }
            } // Otherwise OBS may have started: stay locked until it answers.
            throw StreamyError.obs(message)
        }
        log("StartStream sent for \(client.id)")
        return CommandResult(ok: true, message: "Starting \(client.clientName) \(persisted.rehearsal == true ? "rehearsal" : "stream").", stream: streamState.wire)
    }

    public func stopStream(confirm: Bool) async throws -> CommandResult {
        guard confirm else { throw StreamyError.refused("stop_stream needs confirm: true.") }
        if startPreparing {
            startCancelled = true
            log("Stop arrived while a start was still being checked; start cancelled")
            return CommandResult(ok: true, message: "Cancelled before the stream started.", stream: streamState.wire)
        }
        guard obs.isIdentified else { throw StreamyError.notReady("OBS isn't connected.") }
        guard outputActive || pendingStart != nil || onAirLatched else { throw StreamyError.refused("Not on air.") }
        pendingStop = Date(); stopRequestedAt = Date()
        let starting = pendingStart != nil && !outputActive
        do {
            try await obs.request("StopStream")
        } catch {
            if starting, case OBSClient.OBSError.requestFailed = error {
                // OBS can't stop what isn't live yet. Hold the stop instead of losing it.
                if pendingStart == nil && !outputActive {
                    pendingStop = nil; stopRequestedAt = nil
                    return CommandResult(ok: true, message: "The stream never went live.", stream: streamState.wire)
                }
                if outputActive { sendQueuedStop() } else { stopWhenLive = true }
                log("Stop arrived while OBS was still connecting; it's sent as soon as OBS is live")
                return CommandResult(ok: true, message: "OBS is still connecting. The stream ends as soon as it does.", stream: streamState.wire)
            }
            pendingStop = nil; stopRequestedAt = nil
            throw StreamyError.obs("OBS couldn't stop the stream: \(error.localizedDescription)")
        }
        log("StopStream sent")
        let name = activeProfile?.clientName ?? "the"
        return CommandResult(ok: true, message: "Ending \(name) stream.", stream: streamState.wire)
    }

    /// JPEG of OBS's current program scene, for the app's preview.
    public func programPreviewJPEG(width: Int = 960) async throws -> Data {
        guard obs.isIdentified else { throw StreamyError.notReady("OBS isn't connected.") }
        let name: String
        if let known = programScene, Date().timeIntervalSince(known.at) < 5 { name = known.name } else {
            let scene = try await obs.request("GetCurrentProgramScene")
            guard let found = (scene["sceneName"] as? String) ?? (scene["currentProgramSceneName"] as? String) else {
                throw StreamyError.obs("No program scene")
            }
            name = found
            programScene = (found, Date())
        }
        let shot: OBSClient.JSON
        do {
            shot = try await obs.request("GetSourceScreenshot", [
                "sourceName": name, "imageFormat": "jpg", "imageWidth": width, "imageCompressionQuality": 70,
            ])
        } catch { programScene = nil; throw error }
        guard let uri = shot["imageData"] as? String, let comma = uri.firstIndex(of: ","),
              let data = Data(base64Encoded: String(uri[uri.index(after: comma)...])) else {
            throw StreamyError.obs("OBS returned no image")
        }
        return data
    }
}

private enum OBSSignal: @unchecked Sendable {
    case event(String, OBSClient.JSON), disconnected(String)
}

enum NSWorkspaceProbe {
    static func isOBSRunning() -> Bool {
        // Test hook, so the tests don't depend on whether the real OBS is open.
        if let fake = ProcessInfo.processInfo.environment["STREAMY_FAKE_OBS_RUNNING"] {
            // "pid:123" watches one OBS, for rehearsals beside the one in use.
            if fake.hasPrefix("pid:"), let pid = Int32(fake.dropFirst(4)) { return kill(pid, 0) == 0 }
            return fake == "1"
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        task.arguments = ["-x", "OBS"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run(); task.waitUntilExit(); return task.terminationStatus == 0 } catch { return false }
    }
}
