import Foundation

/// The one source of truth for what the stream is doing. Every surface (app, MCP, Stream Deck)
/// derives its UI from this, so impossible combinations can't be shown.
public enum StreamState: Equatable, Sendable {
    case disconnected
    case standby
    case connecting
    case live(startedAt: Date)
    case stopping
    case error(reason: String)

    public var isOnAir: Bool {
        switch self {
        case .live, .connecting, .stopping: return true
        default: return false
        }
    }

    public var isLive: Bool { if case .live = self { return true } else { return false } }

    public var wire: StreamWire {
        switch self {
        case .disconnected: return StreamWire(state: "disconnected")
        case .standby: return StreamWire(state: "standby")
        case .connecting: return StreamWire(state: "connecting")
        case .live(let d): return StreamWire(state: "live", startedAt: d)
        case .stopping: return StreamWire(state: "stopping")
        case .error(let r): return StreamWire(state: "error", reason: r)
        }
    }
}

public struct StreamWire: Codable, Equatable, Sendable {
    public var state: String
    public var startedAt: Date?
    public var reason: String?

    public init(state: String, startedAt: Date? = nil, reason: String? = nil) {
        self.state = state; self.startedAt = startedAt; self.reason = reason
    }

    public var streamState: StreamState {
        switch state {
        case "standby": return .standby
        case "connecting": return .connecting
        case "live": return .live(startedAt: startedAt ?? Date())
        case "stopping": return .stopping
        case "error": return .error(reason: reason ?? "Unknown error")
        default: return .disconnected
        }
    }
}

public enum DestinationState: String, Codable, Sendable {
    case ready, connecting, live, reconnecting, error, unavailable
}

/// Why a destination is unavailable. `detail` is only for people to read; code must use this.
public enum UnavailableReason: String, Codable, Sendable { case offline, needsPlugin, setUpInOBS, relayOff, notInShow }

public struct DestinationStatus: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var platform: String
    public var aspect: Aspect
    public var status: DestinationState
    public var detail: String?
    public var reason: UnavailableReason?

    public init(id: String, platform: String, aspect: Aspect, status: DestinationState, detail: String? = nil, reason: UnavailableReason? = nil) {
        self.reason = reason
        self.id = id; self.platform = platform; self.aspect = aspect; self.status = status; self.detail = detail
    }
}

public struct Telemetry: Codable, Equatable, Sendable {
    public var bitrateKbps: Double?
    public var fps: Double?
    public var droppedFrames: Int?
    public var totalFrames: Int?
    public var recentDroppedPercent: Double?
    public var congestion: Double?
    /// True when bitrate fell well below its recent peak.
    public var bitrateLow: Bool?
    /// Loudest recent peak in the program audio, in dBFS. Nil when OBS isn't reporting levels.
    public var audioPeakDb: Double?
    /// How long the program audio has been silent, in seconds. Nil when there's sound.
    public var audioSilentSeconds: Double?

    public init(bitrateKbps: Double? = nil, fps: Double? = nil, droppedFrames: Int? = nil, totalFrames: Int? = nil,
                recentDroppedPercent: Double? = nil, congestion: Double? = nil) {
        self.bitrateKbps = bitrateKbps; self.fps = fps; self.droppedFrames = droppedFrames
        self.totalFrames = totalFrames; self.recentDroppedPercent = recentDroppedPercent; self.congestion = congestion
    }
}

public struct AtemHealth: Codable, Equatable, Sendable {
    /// True only when ATEM video is arriving (over USB or a Blackmagic capture device) and its OBS source is in the program.
    public var signal: Bool
    public var deviceConnected: Bool
    public var sourceName: String?
    /// How the video gets here: "USB", or the capture device's name.
    public var connection: String?
    public var detail: String?

    public init(signal: Bool, deviceConnected: Bool, sourceName: String? = nil, connection: String? = nil, detail: String? = nil) {
        self.signal = signal; self.deviceConnected = deviceConnected; self.sourceName = sourceName; self.connection = connection; self.detail = detail
    }
}

/// One thing wrong right now, worst first in a snapshot. `id` stays the same while `text` counts up.
public struct Problem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var text: String
    /// What to check first.
    public var hint: String
    public init(id: String, text: String, hint: String) { self.id = id; self.text = text; self.hint = hint }
}

/// OBS's local recording, which survives when the internet doesn't.
public struct RecordingStatus: Codable, Equatable, Sendable {
    public var active: Bool
    /// The loaded client asks for every show to be recorded.
    public var wanted: Bool
    /// Streamy started this recording, so Streamy may stop it. Anyone else's is left alone.
    public var startedHere: Bool
    /// Free space where OBS records, in GB.
    public var freeGB: Double?
    public static let lowSpaceGB = 20.0
    public var lowSpace: Bool { freeGB.map { $0 < Self.lowSpaceGB } ?? false }
    public init(active: Bool, wanted: Bool, startedHere: Bool, freeGB: Double?) {
        self.active = active; self.wanted = wanted; self.startedHere = startedHere; self.freeGB = freeGB
    }
}

public struct MultistreamSupport: Codable, Equatable, Sendable {
    /// Streamy's own relay is answering, so more than one 16:9 destination can be reached. Only checked for a client that has more than one.
    public var relay: Bool
    public var aitumVertical: Bool
    public init(relay: Bool, aitumVertical: Bool) {
        self.relay = relay; self.aitumVertical = aitumVertical
    }
}

public struct StatusSnapshot: Codable, Equatable, Sendable {
    public var obsConnected: Bool
    public var obsDetail: String?
    public var atem: AtemHealth
    public var activeClientId: String?
    public var activeClientName: String?
    public var showTitle: String?
    public var stream: StreamWire
    /// True when OBS was on air and the link dropped: the show may still be live, so everything stays locked.
    public var onAirUnverified: Bool
    public var telemetry: Telemetry
    public var destinations: [DestinationStatus]
    public var degraded: Bool
    public var degradedReasons: [String]
    public var multistream: MultistreamSupport
    /// The most recent show that ended since the service started.
    public var lastShow: ShowSummary?
    /// The same problems as `degradedReasons`, with what to do about each.
    public var problems: [Problem]?
    public var recording: RecordingStatus?
    /// The client's private rehearsal stream is loaded instead of the show.
    public var rehearsal: Bool?
    public var updatedAt: Date

    public init(obsConnected: Bool, obsDetail: String?, atem: AtemHealth, activeClientId: String?,
                activeClientName: String?, showTitle: String?, stream: StreamWire, telemetry: Telemetry,
                destinations: [DestinationStatus], degraded: Bool, degradedReasons: [String],
                multistream: MultistreamSupport, updatedAt: Date, onAirUnverified: Bool = false, lastShow: ShowSummary? = nil,
                problems: [Problem] = [], recording: RecordingStatus? = nil, rehearsal: Bool = false) {
        self.lastShow = lastShow; self.problems = problems; self.recording = recording; self.rehearsal = rehearsal
        self.obsConnected = obsConnected; self.obsDetail = obsDetail; self.atem = atem
        self.activeClientId = activeClientId; self.activeClientName = activeClientName; self.showTitle = showTitle
        self.stream = stream; self.telemetry = telemetry; self.destinations = destinations
        self.degraded = degraded; self.degradedReasons = degradedReasons; self.multistream = multistream
        self.updatedAt = updatedAt; self.onAirUnverified = onAirUnverified
    }

    public var streamState: StreamState { stream.streamState }

    /// One-line reason Go Live is unavailable, or nil when it may be offered.
    public var goLiveBlocker: String? {
        if onAirUnverified { return "Lost contact with OBS. The stream may still be live, so check OBS." }
        if !obsConnected { return obsDetail ?? "OBS isn't connected." }
        if !atem.signal { return atem.detail ?? "No ATEM signal." }
        if activeClientId == nil { return "Load a client first." }
        if !destinations.contains(where: { $0.status == .ready || $0.status == .live }) {
            return destinations.first(where: { $0.status == .error })?.detail ?? "No destination is ready."
        }
        return nil
    }
}

public struct PreflightCheck: Codable, Equatable, Sendable {
    public enum Result: String, Codable, Sendable { case pass, warn, fail }
    public var id: String
    public var label: String
    public var result: Result
    public var detail: String

    public init(id: String, label: String, result: Result, detail: String) {
        self.id = id; self.label = label; self.result = result; self.detail = detail
    }
}

public struct PreflightReport: Codable, Equatable, Sendable {
    public var overall: PreflightCheck.Result
    public var clientId: String?
    public var clientName: String?
    public var checks: [PreflightCheck]

    public init(clientId: String?, clientName: String?, checks: [PreflightCheck]) {
        self.clientId = clientId; self.clientName = clientName; self.checks = checks
        if checks.contains(where: { $0.result == .fail }) { overall = .fail }
        else if checks.contains(where: { $0.result == .warn }) { overall = .warn }
        else { overall = .pass }
    }
}

/// Client info safe to send over the API (no RTMP URLs or keys).
public struct ClientSummary: Codable, Equatable, Sendable {
    public struct Dest: Codable, Equatable, Sendable {
        public var id: String
        public var platform: String
        public var aspect: Aspect
        public var hasStreamKey: Bool
    }
    public var id: String
    public var clientName: String
    public var showTitle: String
    public var active: Bool
    public var hasRehearsal: Bool
    public var recordsShows: Bool
    public var destinations: [Dest]

    public init(profile: ClientProfile, active: Bool, keys: StreamKeyStore) {
        id = profile.id; clientName = profile.clientName; showTitle = profile.showTitle; self.active = active
        hasRehearsal = profile.rehearsal != nil; recordsShows = profile.recordShows == true
        destinations = profile.destinations.map { Dest(id: $0.id, platform: $0.platform, aspect: $0.aspect, hasStreamKey: keys.hasKey(for: $0.id)) }
    }
}

public extension JSONEncoder {
    static var studio: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }
}

public extension JSONDecoder {
    static var studio: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
