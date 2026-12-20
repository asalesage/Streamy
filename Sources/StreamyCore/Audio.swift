import Foundation

/// Listens to OBS's audio meters and answers one question: is sound reaching the program?
/// OBS sends levels about 20 times a second, so this takes them directly and keeps only a short summary.
public final class AudioMonitor: @unchecked Sendable {
    /// Quieter than this counts as silence. Room noise on an open mic sits well above it.
    public static let silenceFloorDb = -50.0

    public struct Reading: Equatable, Sendable {
        /// Loudest peak over the last second and a half, in dBFS. Nil when OBS isn't reporting levels.
        public var peakDb: Double?
        /// How long it has been silent. Nil when there's sound, or no levels at all.
        public var silentSeconds: Double?
    }

    private let lock = NSLock()
    private var recent: [(at: Date, db: Double)] = []
    private var lastEventAt: Date?
    private var silentSince: Date?

    public init() {}

    /// `data` is the eventData of an InputVolumeMeters event.
    public func ingest(_ data: [String: Any], now: Date = Date()) {
        var peak = 0.0
        for input in data["inputs"] as? [[String: Any]] ?? [] {
            for channel in input["inputLevelsMul"] as? [[Any]] ?? [] where channel.count > 1 {
                // [magnitude, peak, input peak]: the middle one is after the fader and mute, which is what goes out.
                if let v = (channel[1] as? Double) ?? (channel[1] as? Int).map(Double.init) { peak = max(peak, v) }
            }
        }
        let db = peak > 0 ? max(-100, 20 * log10(peak)) : -100
        lock.withLock {
            lastEventAt = now
            recent.append((now, db))
            recent.removeAll { now.timeIntervalSince($0.at) > 1.5 }
            if db > Self.silenceFloorDb { silentSince = nil } else if silentSince == nil { silentSince = now }
        }
    }

    public func reset() {
        lock.withLock { recent = []; lastEventAt = nil; silentSince = nil }
    }

    public func reading(now: Date = Date()) -> Reading {
        lock.withLock {
            guard let last = lastEventAt, now.timeIntervalSince(last) < 3 else { return Reading() }
            let peak = recent.filter { now.timeIntervalSince($0.at) <= 1.5 }.map(\.db).max()
            return Reading(peakDb: peak, silentSeconds: silentSince.map { now.timeIntervalSince($0) })
        }
    }
}

/// What the last show looked like, kept after it ends.
public struct ShowSummary: Codable, Equatable, Sendable {
    public var clientName: String?
    public var startedAt: Date
    public var endedAt: Date
    public var averageBitrateKbps: Double?
    public var droppedFrames: Int
    public var totalFrames: Int
    /// Seconds with no sound while on air.
    public var silentSeconds: Int
    /// It ended without a stop from Streamy.
    public var endedUnexpectedly: Bool
    public var rehearsal: Bool?
    /// File name of the recording Streamy made of it.
    public var recording: String?

    public init(clientName: String?, startedAt: Date, endedAt: Date, averageBitrateKbps: Double?, droppedFrames: Int,
                totalFrames: Int, silentSeconds: Int, endedUnexpectedly: Bool, rehearsal: Bool = false) {
        self.rehearsal = rehearsal
        self.clientName = clientName; self.startedAt = startedAt; self.endedAt = endedAt
        self.averageBitrateKbps = averageBitrateKbps; self.droppedFrames = droppedFrames; self.totalFrames = totalFrames
        self.silentSeconds = silentSeconds; self.endedUnexpectedly = endedUnexpectedly
    }

    public var duration: TimeInterval { endedAt.timeIntervalSince(startedAt) }
    public var droppedPercent: Double { totalFrames > 0 ? Double(droppedFrames) / Double(totalFrames) * 100 : 0 }
}
