import Foundation
import Network

// OBS has one stream output. For a client with more than one 16:9 destination it streams to streamy-relay on this Mac,
// which passes the same video on to each platform. This file is what the service and the relay agree on.

/// Where the relay sends the show. Written by the service while off air. It holds no stream keys: the relay looks those up itself.
public struct RelayPlan: Codable, Equatable, Sendable {
    public struct Output: Codable, Equatable, Sendable {
        public var id: String
        public var platform: String
        public var rtmpURL: String
        public init(_ d: Destination) { id = d.id; platform = d.platform; rtmpURL = d.rtmpURL }
    }
    /// Stands in for a stream key in OBS. Random, so nothing else on this Mac can stream through the relay.
    public var session: String
    public var clientId: String
    public var rehearsal: Bool
    public var outputs: [Output]

    public init(clientId: String, rehearsal: Bool, outputs: [Output]) {
        session = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        self.clientId = clientId; self.rehearsal = rehearsal; self.outputs = outputs
    }

    public func covers(_ client: ClientProfile, rehearsal: Bool, outputs: [Destination]) -> Bool {
        clientId == client.id && self.rehearsal == rehearsal && self.outputs == outputs.map(Output.init)
    }

    /// The server address OBS is given.
    public static var server: String { "rtmp://127.0.0.1:\(StreamyEnv.relayPort)/live" }
    static var file: URL { StreamyPaths.secrets.appendingPathComponent("relay-plan.json") }

    public static func load() -> RelayPlan? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(RelayPlan.self, from: $0) }
    }

    public func save() throws {
        try StreamyPaths.ensure()
        try writeFile(try JSONEncoder().encode(self), to: Self.file, mode: 0o600)
    }
}

public struct RelayStatus: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable { case idle, connecting, live, reconnecting, refused }
    public struct Output: Codable, Equatable, Sendable {
        public var id: String
        public var phase: Phase
        /// What went wrong, for people to read. Never an address or a key.
        public var detail: String?
        public var kbps: Double?
        /// Frames left out because this platform's connection couldn't keep up.
        public var droppedFrames: Int
        public var totalFrames: Int
        public init(id: String, phase: Phase, detail: String? = nil, kbps: Double? = nil, droppedFrames: Int = 0, totalFrames: Int = 0) {
            self.id = id; self.phase = phase; self.detail = detail; self.kbps = kbps
            self.droppedFrames = droppedFrames; self.totalFrames = totalFrames
        }
    }
    /// The relay has the plan that was asked about.
    public var known: Bool
    /// OBS is streaming to it right now.
    public var receiving: Bool
    public var outputs: [Output]
    public init(known: Bool, receiving: Bool = false, outputs: [Output] = []) {
        self.known = known; self.receiving = receiving; self.outputs = outputs
    }
}

public enum RelayClient {
    /// Asks the relay how the plan with this session is doing. Nil when the relay isn't answering.
    public static func status(session: String, timeout: TimeInterval = 1.5) async -> RelayStatus? {
        guard let port = NWEndpoint.Port(rawValue: StreamyEnv.relayPort) else { return nil }
        let ask = Ask(NWConnection(host: "127.0.0.1", port: port, using: .tcp))
        return await withCheckedContinuation { c in ask.run(session, timeout) { c.resume(returning: $0) } }
    }

    private final class Ask: @unchecked Sendable {
        let conn: NWConnection
        let queue = DispatchQueue(label: "relay-status")
        var buffer = Data()
        var done: ((RelayStatus?) -> Void)?
        init(_ conn: NWConnection) { self.conn = conn }

        func run(_ session: String, _ timeout: TimeInterval, _ done: @escaping (RelayStatus?) -> Void) {
            queue.async { [self] in
                self.done = done
                conn.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .waiting, .failed: self?.finish(nil) // Nothing is listening.
                    default: break
                    }
                }
                conn.start(queue: queue)
                conn.send(content: Data("STATUS \(session)\n".utf8), completion: .contentProcessed { _ in })
                read()
                queue.asyncAfter(deadline: .now() + timeout) { self.finish(nil) }
            }
        }

        private func read() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, complete, error in
                if let data { buffer.append(data) }
                if buffer.last == 10 { return finish(try? JSONDecoder().decode(RelayStatus.self, from: buffer)) }
                if complete || error != nil || buffer.count > 1 << 20 { return finish(nil) }
                read()
            }
        }

        private func finish(_ status: RelayStatus?) {
            guard let done else { return }
            self.done = nil
            conn.stateUpdateHandler = nil
            conn.cancel()
            done(status)
        }
    }
}
