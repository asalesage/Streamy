import Foundation
import Network
import StreamyCore

/// Takes OBS's one stream in and sends it out to every platform in the plan. The video is passed on as it is, never re-encoded.
/// Everything runs on one queue.
final class Relay {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "relay", qos: .userInteractive)
    private let log: (String) -> Void
    private var incoming: [ObjectIdentifier: Incoming] = [:]

    // The show in progress.
    private var show: Show?
    /// Platforms still being told that the last show is over.
    private var leaving: [Upstream] = []

    private final class Show {
        let plan: RelayPlan
        let source: Incoming
        var outputs: [Upstream] = []
        var opening = Opening()
        /// OBS has been told it's live. Until then it counts as still connecting.
        var answered = false
        init(plan: RelayPlan, source: Incoming) { self.plan = plan; self.source = source }
    }

    init(port: UInt16, log: @escaping (String) -> Void) throws {
        let params = NWParameters.tcp
        // This Mac only.
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params)
        self.log = log
    }

    func start(onReady: @escaping (Error?) -> Void) {
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: onReady(nil)
            case .failed(let e): onReady(e)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { return conn.cancel() }
            guard self.incoming.count < 32 else { return conn.forceCancel() }
            let i = Incoming(conn, relay: self, queue: self.queue)
            self.incoming[ObjectIdentifier(i)] = i
            i.start()
        }
        listener.start(queue: queue)
        tick()
    }

    private func tick() {
        show?.outputs.forEach { $0.tick() }
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.tick() }
    }

    // MARK: called by a connection from this Mac

    func status(for session: String) -> RelayStatus {
        if let show, show.plan.session == session {
            return RelayStatus(known: true, receiving: true, outputs: show.outputs.map(\.status))
        }
        guard let plan = RelayPlan.load(), plan.session == session else { return RelayStatus(known: false) }
        return RelayStatus(known: true, outputs: plan.outputs.map { .init(id: $0.id, phase: .idle) })
    }

    /// OBS wants to stream. Returns false when it isn't this plan's session.
    func publish(_ session: String, from source: Incoming) -> Bool {
        guard let plan = RelayPlan.load(), plan.session == session, !plan.outputs.isEmpty else { log("Refused a stream that isn't the loaded client's"); return false }
        let keys = StreamKeyStore()
        // OBS coming back after a dropped connection takes over from its old one.
        if let old = show { log("OBS connected again"); end(old); old.source.close() }
        // A platform allows one stream per key, so the last show's goodbyes can't linger into this one.
        leaving.forEach { $0.cancel() }; leaving = []
        let new = Show(plan: plan, source: source)
        show = new
        log("Sending \(plan.clientId)\(plan.rehearsal ? " (rehearsal)" : "") to \(plan.outputs.count) destinations")
        new.outputs = plan.outputs.map { o in
            let up = Upstream(output: o, key: keys.key(for: o.id) ?? "", queue: queue, log: log, opening: { [weak new] in new?.opening ?? Opening() })
            up.onAccepted = { [weak self, weak new] in if let new { self?.answer(new, live: true) } }
            up.onFailed = { [weak self, weak new] in
                guard let new, new.outputs.allSatisfy({ $0.failures > 0 && !$0.everLive }) else { return }
                self?.answer(new, live: false)
            }
            return up
        }
        new.outputs.forEach { $0.start() }
        queue.asyncAfter(deadline: .now() + 15) { [weak self, weak new] in if let new { self?.answer(new, live: false) } }
        return true
    }

    /// Live means someone is receiving it. If no platform takes the stream, OBS hears no, just as it would from the platform.
    private func answer(_ s: Show, live: Bool) {
        guard s === show, !s.answered else { return }
        s.answered = true
        s.source.answerPublish(live)
        if !live { log("No destination took the stream"); end(s) }
    }

    func media(_ m: RTMPMessage, from source: Incoming) {
        guard let show, show.source === source else { return }
        if m.kind == RTMPMessage.Kind.data {
            show.opening.headers["data"] = m
            show.outputs.forEach { $0.sendHeader(m) }
            return
        }
        guard let media = Media(m) else { return }
        show.opening.note(media)
        show.outputs.forEach { media.role == .header ? $0.sendHeader(m) : $0.send(media) }
    }

    func ended(_ source: Incoming) {
        if let show, show.source === source { end(show) }
    }

    func closed(_ source: Incoming) {
        ended(source)
        incoming[ObjectIdentifier(source)] = nil
    }

    private func end(_ s: Show) {
        guard s === show else { return }
        show = nil
        log("Stream from OBS ended")
        s.outputs.forEach { $0.finish() }
        leaving = s.outputs
        queue.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.leaving.first === s.outputs.first else { return }
            self.leaving = []
        }
    }
}

/// One connection from this Mac: OBS streaming, or the service asking how it's going.
final class Incoming {
    private let conn: NWConnection
    private unowned let relay: Relay
    private let queue: DispatchQueue
    private var reader = ChunkReader()
    private var writer = ChunkWriter()
    private enum Step { case first, question, hello, commands, publishing, closed }
    private var step = Step.first
    private var line = Data()
    private var received = 0, acknowledged = 0
    private static let window = 2_500_000

    init(_ conn: NWConnection, relay: Relay, queue: DispatchQueue) { self.conn = conn; self.relay = relay; self.queue = queue }

    func start() {
        conn.stateUpdateHandler = { [weak self] state in if case .failed = state { self?.close() } }
        conn.start(queue: queue)
        read()
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in if let self, self.step != .publishing { self.close() } }
    }

    func close() {
        guard step != .closed else { return }
        step = .closed
        conn.stateUpdateHandler = nil
        conn.cancel()
        relay.closed(self)
    }

    private func read() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { [weak self] data, _, complete, error in
            guard let self, self.step != .closed else { return }
            if let data, !data.isEmpty { do { try self.take(data) } catch { return self.close() } }
            if complete || error != nil { return self.close() }
            if self.step != .closed { self.read() }
        }
    }

    private func take(_ data: Data) throws {
        // RTMP always opens with a 3; the service opens with "STATUS".
        if step == .first { step = data.first == 3 ? .hello : .question }
        if step == .question {
            line.append(data)
            guard line.count < 200 else { throw RTMPError("too long") }
            guard line.last == 10 else { return }
            let words = String(decoding: line.dropLast(), as: UTF8.self).split(separator: " ")
            guard words.count == 2, words[0] == "STATUS", var reply = try? JSONEncoder().encode(relay.status(for: String(words[1]))) else { throw RTMPError("unknown question") }
            reply.append(10)
            conn.send(content: reply, completion: .contentProcessed { [weak self] _ in self?.close() })
            return
        }
        received += data.count
        reader.append(data)
        if step == .hello {
            guard let hello = reader.take(1537) else { return }
            var reply = Data([3, 0, 0, 0, 0, 0, 0, 0, 0])
            reply.append(contentsOf: (0..<1528).map { _ in UInt8.random(in: 0...255) })
            reply.append(hello.dropFirst())
            conn.send(content: reply, completion: .contentProcessed { _ in })
            step = .commands
            awaitingEcho = true
        }
        if awaitingEcho { guard reader.take(1536) != nil else { return }; awaitingEcho = false }
        while step == .commands || step == .publishing, let m = try reader.next() { try handle(m) }
        if received - acknowledged >= Self.window {
            acknowledged = received
            var d = Data(); d.append(be32: received & 0xffff_ffff)
            send(RTMPMessage(kind: RTMPMessage.Kind.ack, body: d))
        }
    }
    private var awaitingEcho = false

    private func handle(_ m: RTMPMessage) throws {
        switch m.kind {
        case RTMPMessage.Kind.audio, RTMPMessage.Kind.video, RTMPMessage.Kind.data:
            if step == .publishing { relay.media(m, from: self) }
        case RTMPMessage.Kind.command:
            let v = try AMF.decodeAll(m.body)
            guard let name = v.first?.string else { return }
            let id = v.count > 1 ? v[1] : .number(0)
            switch name {
            case "connect":
                guard v.count > 2, v[2]["app"]?.string == "live" else { throw RTMPError("wrong app") }
                var d = Data(); d.append(be32: Self.window)
                send(RTMPMessage(kind: RTMPMessage.Kind.windowAck, body: d))
                send(RTMPMessage(kind: RTMPMessage.Kind.peerBandwidth, body: d + Data([2])))
                send(ChunkWriter.announceSize)
                reply([.string("_result"), id, .object(["fmsVer": .string("FMS/3,0,1,123"), "capabilities": .number(31)]),
                       .object(["level": .string("status"), "code": .string("NetConnection.Connect.Success"), "description": .string("Connected")])])
            case "createStream": reply([.string("_result"), id, .null, .number(1)])
            case "publish":
                guard step == .commands, v.count > 3, let session = v[3].string else { throw RTMPError("nothing to publish") }
                step = .publishing
                if !relay.publish(session, from: self) { answerPublish(false) }
            case "deleteStream", "FCUnpublish", "closeStream": relay.ended(self)
            default: break
            }
        default: break
        }
    }

    func answerPublish(_ ok: Bool) {
        guard step == .publishing else { return }
        reply([.string("onStatus"), .number(0), .null, .object([
            "level": .string(ok ? "status" : "error"), "code": .string(ok ? "NetStream.Publish.Start" : "NetStream.Publish.BadName"),
            "description": .string(ok ? "Streaming" : "No destination took the stream")])], on: 1)
        if !ok { queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.close() } }
    }

    private func reply(_ values: [AMF], on stream: UInt32 = 0) {
        send(RTMPMessage(kind: RTMPMessage.Kind.command, stream: stream, body: AMF.encode(values)))
    }

    private func send(_ m: RTMPMessage) { conn.send(content: writer.encode(m), completion: .contentProcessed { _ in }) }
}
