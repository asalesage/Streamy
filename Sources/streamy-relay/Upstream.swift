import Foundation
import Network
import Security
import StreamyCore

/// Everything a platform has to be told before the first picture, and the pictures since the last whole one,
/// so a platform that joins or comes back late starts at once instead of at the next keyframe.
struct Opening {
    var headers: [String: RTMPMessage] = [:]
    private(set) var recent: [Media] = []
    private var bytes = 0
    private static let maxBytes = 48 << 20

    /// How much show `recent` holds, in milliseconds.
    var length: UInt32 { recent.isEmpty ? 0 : recent.last!.message.time &- recent.first!.message.time }

    mutating func note(_ m: Media) {
        switch m.role {
        case .header: headers[m.isVideo ? "video" : "audio"] = m.message; return
        case .keyframe: recent = []; bytes = 0
        case .frame, .audio: if recent.isEmpty { return }
        }
        recent.append(m); bytes += m.message.body.count
        if bytes > Self.maxBytes { recent = []; bytes = 0 }
    }
}

/// One platform's connection. It has its own queue and its own retries, so a slow or broken one never touches the others.
/// Everything runs on the relay's single queue.
final class Upstream {
    let output: RelayPlan.Output
    private let key: String
    private let target: Target?
    private let queue: DispatchQueue
    private let log: (String) -> Void
    private let opening: () -> Opening
    var onAccepted: (() -> Void)?
    var onFailed: (() -> Void)?

    private enum Step { case idle, connecting, handshake, connect, create, publish, live, waiting, ending, over }
    private var step = Step.idle
    private var conn: NWConnection?
    private var reader = ChunkReader()
    private var writer = ChunkWriter()
    private var streamID: UInt32 = 1
    /// Goes up with every connection, so nothing an old one still reports can touch the new one.
    private var attempt = 0

    // Waiting to be sent.
    private struct Item {
        var message: RTMPMessage
        /// Part of the show, as opposed to a command or a header, which are never left out.
        var media: Bool
        var isPicture: Bool { media && message.kind == RTMPMessage.Kind.video }
    }
    private var pending: [Item] = []
    private var pendingBytes = 0
    private var inFlight = 0
    private var lastProgress = Date()
    private var needsKeyframe = true
    private var base: UInt32?
    private var lagLimit: UInt32 = 8000

    // For the status.
    private(set) var everLive = false
    private var liveSince: Date?
    private(set) var failures = 0
    /// Accepted, then dropped within seconds. Twice in a row and it's the key, not the network.
    private var quickDrops = 0
    private var refused = false
    private var detail: String?
    private var dropped = 0, total = 0
    private var sentBytes = 0, rateFrom = (bytes: 0, at: Date()), kbps: Double?

    static let connectTimeout = 10.0, stallTimeout = 15.0, maxInFlight = 512 << 10, maxPending = 64 << 20

    init(output: RelayPlan.Output, key: String, queue: DispatchQueue, log: @escaping (String) -> Void, opening: @escaping () -> Opening) {
        self.output = output; self.key = key; self.queue = queue; self.log = log; self.opening = opening
        target = Target(output.rtmpURL)
    }

    var status: RelayStatus.Output {
        let steady = liveSince.map { Date().timeIntervalSince($0) > 5 } ?? false
        let phase: RelayStatus.Phase = switch step {
        case .idle, .ending: .idle
        case .over: refused ? .refused : .idle
        case .live where steady || quickDrops < 2: .live
        default: refused || quickDrops >= 2 ? .refused : (everLive || failures > 0 ? .reconnecting : .connecting)
        }
        return .init(id: output.id, phase: phase, detail: phase == .live ? nil : detail, kbps: phase == .live ? kbps : nil, droppedFrames: dropped, totalFrames: total)
    }

    // MARK: lifecycle

    func start() {
        guard step == .idle || step == .waiting else { return }
        attempt += 1
        let mine = attempt
        guard let target, let port = NWEndpoint.Port(rawValue: target.port) else {
            refused = true; detail = "\(output.platform)'s server address isn't valid."; step = .over; failures += 1
            log("\(output.platform): the server address isn't valid"); onFailed?(); return
        }
        step = .connecting
        reader = ChunkReader(); writer = ChunkWriter()
        pending = []; pendingBytes = 0; inFlight = 0; needsKeyframe = true; base = nil; lastProgress = Date()
        let c = NWConnection(host: NWEndpoint.Host(target.host), port: port, using: Self.parameters(tls: target.tls))
        conn = c
        c.stateUpdateHandler = { [weak self] state in
            guard let self, self.attempt == mine else { return }
            switch state {
            case .ready: self.greet()
            case .waiting(let e), .failed(let e): self.fail(self.explain(e))
            default: break
            }
        }
        c.start(queue: queue)
        receive(c, mine)
        queue.asyncAfter(deadline: .now() + Self.connectTimeout) { [weak self] in
            guard let self, self.attempt == mine, ![.live, .waiting, .ending, .over].contains(self.step) else { return }
            self.fail("\(self.output.platform) didn't answer.")
        }
    }

    /// Says goodbye properly once everything queued has gone out, but never holds on for more than a few seconds.
    func finish() {
        guard step == .live else { return cancel() }
        step = .ending
        attempt += 1
        let c = conn
        command("FCUnpublish", [.null, .string(key)])
        command("deleteStream", [.null, .number(Double(streamID))])
        flush()
        queue.asyncAfter(deadline: .now() + 5) { [self] in if step == .ending { c?.forceCancel(); step = .over } }
    }

    func cancel() {
        attempt += 1; step = .over
        conn?.forceCancel(); conn = nil; pending = []; pendingBytes = 0
    }

    private func fail(_ why: String, refused no: Bool = false) {
        guard ![.waiting, .ending, .over].contains(step) else { return }
        let lasted = liveSince.map { Date().timeIntervalSince($0) }
        if let lasted { if lasted < 10 { quickDrops += 1 } else { quickDrops = 0; failures = 0 } }
        attempt += 1; failures += 1; liveSince = nil; kbps = nil
        refused = no
        detail = quickDrops >= 2 ? "\(output.platform) keeps closing the connection." : why
        step = .waiting
        conn?.forceCancel(); conn = nil; pending = []; pendingBytes = 0
        let delay = [1, 2, 4, 8, 15][min(failures - 1, 4)]
        log("\(detail ?? why) Trying again in \(delay) s")
        let mine = attempt
        queue.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self] in
            guard let self, self.attempt == mine, self.step == .waiting else { return }
            self.start()
        }
        onFailed?()
    }

    /// Plain words only: the system's own message can hold the address.
    private func explain(_ e: NWError) -> String {
        switch e {
        case .dns: return "Can't find \(output.platform)'s server."
        case .tls: return "Couldn't make a secure connection to \(output.platform)."
        default: return "Can't reach \(output.platform)."
        }
    }

    /// Once a second.
    func tick() {
        guard step == .live else { return }
        let now = Date()
        if inFlight > 0, now.timeIntervalSince(lastProgress) > Self.stallTimeout { return fail("\(output.platform) stopped taking the stream.") }
        let span = now.timeIntervalSince(rateFrom.at)
        if span >= 2 { kbps = Double(sentBytes - rateFrom.bytes) * 8 / 1000 / span; rateFrom = (sentBytes, now) }
        if quickDrops > 0, let l = liveSince, now.timeIntervalSince(l) > 10 { quickDrops = 0; failures = 0 }
    }

    // MARK: talking to the platform

    private func greet() {
        guard step == .connecting else { return }
        step = .handshake
        var hello = Data([3, 0, 0, 0, 0, 0, 0, 0, 0])
        hello.append(contentsOf: (0..<1528).map { _ in UInt8.random(in: 0...255) })
        raw(hello)
    }

    private func receive(_ c: NWConnection, _ mine: Int) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self, self.attempt == mine else { return }
            if let data, !data.isEmpty {
                self.reader.append(data)
                do { try self.read() } catch { return self.fail("\(self.output.platform) sent something that isn't RTMP.") }
            }
            guard self.attempt == mine else { return }
            if complete || error != nil { return self.fail("\(self.output.platform) closed the connection.") }
            self.receive(c, mine)
        }
    }

    private func read() throws {
        if step == .handshake {
            guard let reply = reader.take(3073) else { return }
            guard reply.first == 3 else { throw RTMPError("not RTMP") }
            raw(reply[1..<1537])
            step = .connect
            message(ChunkWriter.announceSize)
            // The same few facts OBS gives a server.
            command("connect", [.object(["app": .string(target!.app), "type": .string("nonprivate"), "flashVer": .string("FMLE/3.0 (compatible; FMSc/1.0)"),
                                         "swfUrl": .string(target!.address), "tcUrl": .string(target!.address)])], id: 1)
        }
        let mine = attempt
        while attempt == mine, step != .connecting, step != .handshake, let m = try reader.next() { try handle(m) }
    }

    private func handle(_ m: RTMPMessage) throws {
        switch m.kind {
        case RTMPMessage.Kind.control where m.body.count >= 6 && m.body[1] == 6: // a ping, answered or they hang up
            message(RTMPMessage(kind: RTMPMessage.Kind.control, body: Data([0, 7]) + m.body[2..<6]))
        case RTMPMessage.Kind.command:
            let v = try AMF.decodeAll(m.body)
            guard let name = v.first?.string else { return }
            let info = v.last
            switch name {
            case "_result":
                if step == .connect, v.count > 1, v[1].number == 1 {
                    step = .create
                    command("releaseStream", [.null, .string(key)], id: 2)
                    command("FCPublish", [.null, .string(key)], id: 3)
                    command("createStream", [.null], id: 4)
                } else if step == .create, v.count > 3, v[1].number == 4, let id = v[3].number, id >= 0, id < 0xffffffff {
                    step = .publish
                    streamID = UInt32(id)
                    command("publish", [.null, .string(key), .string("live")], id: 5, on: streamID)
                }
            case "_error":
                // Many servers answer releaseStream or FCPublish with an error. Only these two matter.
                if v.count > 1, let id = v[1].number, id == 1 || id == 4 { refuse() }
            case "onStatus":
                let code = info?["code"]?.string ?? "", level = info?["level"]?.string ?? ""
                if step == .publish, code == "NetStream.Publish.Start" { accepted() }
                else if level == "error" || code == "NetStream.Unpublish.Success" { refuse() }
            case "close": fail("\(output.platform) ended the stream.")
            default: break
            }
        default: break
        }
    }

    private func refuse() { fail("\(output.platform) refused the stream.", refused: true) }

    private func accepted() {
        step = .live
        let first = !everLive
        everLive = true; refused = false; liveSince = Date(); lastProgress = Date(); rateFrom = (sentBytes, Date())
        log("\(output.platform): \(first ? "live" : "live again")")
        let start = opening()
        lagLimit = max(8000, start.length &+ start.length / 2 &+ 3000)
        for part in ["data", "video", "audio"] {
            guard var m = start.headers[part] else { continue }
            m.time = 0
            put(m, media: false)
        }
        start.recent.forEach(send)
        onAccepted?()
    }

    // MARK: media

    /// A header that changed mid-show, such as after OBS's output was restarted.
    func sendHeader(_ m: RTMPMessage) {
        guard step == .live else { return }
        var m = m
        m.time = base.map { m.time &- $0 } ?? 0
        put(m, media: false)
        flush()
    }

    func send(_ m: Media) {
        guard step == .live else { return }
        if m.isVideo { total += 1 }
        if needsKeyframe {
            guard m.role == .keyframe else {
                if m.isVideo, base != nil { dropped += 1; return }
                if base == nil { return }
                return queueMedia(m) // Sound carries on while the picture catches up.
            }
            needsKeyframe = false
        }
        queueMedia(m)
    }

    private func queueMedia(_ m: Media) {
        // Every connection starts its own clock at zero, as OBS's own do.
        if base == nil { base = m.message.time }
        var out = m.message
        let t = out.time &- base!
        out.time = t < 0x8000_0000 ? t : 0
        put(out, media: true)
        if let oldest = pending.first(where: \.media), out.time > oldest.message.time, out.time - oldest.message.time > lagLimit || pendingBytes > Self.maxPending { skipAhead() }
        flush()
    }

    /// Too far behind to catch up. Leave out the waiting pictures and go on from the next whole one; the sound stays.
    private func skipAhead() {
        let before = pending.count, last = pending.count - 1
        let fresh = pending.last.map { $0.isPicture && Media($0.message)?.role == .keyframe } ?? false
        pending = pending.enumerated().filter { !$1.isPicture || (fresh && $0 == last) }.map(\.element)
        dropped += before - pending.count
        pendingBytes = pending.reduce(0) { $0 + $1.message.body.count }
        if before > pending.count { log("\(output.platform) can't keep up; skipping ahead") }
        needsKeyframe = !fresh
    }

    private func put(_ m: RTMPMessage, media: Bool) {
        var m = m
        m.stream = streamID
        pending.append(Item(message: m, media: media)); pendingBytes += m.body.count
    }

    private func command(_ name: String, _ values: [AMF], id: Double = 0, on stream: UInt32 = 0) {
        message(RTMPMessage(kind: RTMPMessage.Kind.command, stream: stream, body: AMF.encode([.string(name), .number(id)] + values)))
    }

    private func message(_ m: RTMPMessage) {
        pending.append(Item(message: m, media: false)); pendingBytes += m.body.count
        flush()
    }

    /// Before any message has been sent, so nothing can overtake it.
    private func raw(_ d: Data) { conn?.send(content: d, completion: .contentProcessed { _ in }) }

    /// Hands the system a little at a time. What waits here can still be left out; what's been handed over can't.
    private func flush() {
        guard let c = conn else { return }
        while inFlight < Self.maxInFlight, !pending.isEmpty {
            let item = pending.removeFirst()
            pendingBytes -= item.message.body.count
            // Encoded only now: each message's time is written as the difference from the one sent before it.
            let data = writer.encode(item.message)
            if inFlight == 0 { lastProgress = Date() }
            inFlight += data.count
            c.send(content: data, completion: .contentProcessed { [weak self] error in
                guard let self, self.conn === c else { return }
                self.inFlight -= data.count
                if error == nil { self.sentBytes += data.count; self.lastProgress = Date() }
                self.flush()
            })
        }
        if step == .ending, pending.isEmpty, inFlight == 0 { step = .over; c.cancel(); conn = nil }
    }

    // MARK: addresses

    /// An RTMP address, split the way OBS splits it.
    struct Target {
        var host: String, port: UInt16, tls: Bool, app: String, address: String

        init?(_ url: String) {
            let parts = url.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "://")
            guard parts.count == 2, ["rtmp", "rtmps"].contains(parts[0].lowercased()) else { return nil }
            tls = parts[0].lowercased() == "rtmps"
            let slash = parts[1].firstIndex(of: "/") ?? parts[1].endIndex
            guard let place = URLComponents(string: "rtmp://" + parts[1][..<slash]), let h = place.host, !h.isEmpty else { return nil }
            guard let p = UInt16(exactly: place.port ?? (tls ? 443 : 1935)), p > 0 else { return nil }
            var path = String(parts[1][slash...].dropFirst())
            if path.hasSuffix("/") { path.removeLast() }
            guard !path.isEmpty else { return nil }
            host = h.trimmingCharacters(in: CharacterSet(charactersIn: "[]")); port = p; app = path
            address = "\(tls ? "rtmps" : "rtmp")://\(parts[1][..<slash])/\(path)"
        }
    }

    private static func parameters(tls: Bool) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true; tcp.keepaliveIdle = 10; tcp.keepaliveInterval = 5; tcp.keepaliveCount = 3
        guard tls else { return NWParameters(tls: nil, tcp: tcp) }
        let options = NWProtocolTLS.Options()
        trustTestCertificate(options)
        return NWParameters(tls: options, tcp: tcp)
    }

    /// STREAMY_TEST_CERT=<file.der> trusts that one certificate as well, so the tests can try encrypted streaming on this Mac.
    private static func trustTestCertificate(_ options: NWProtocolTLS.Options) {
        guard let path = ProcessInfo.processInfo.environment["STREAMY_TEST_CERT"], let data = FileManager.default.contents(atPath: path),
              let extra = SecCertificateCreateWithData(nil, data as CFData) else { return }
        sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, done in
            let trust = sec_trust_copy_ref(trust).takeRetainedValue()
            SecTrustSetAnchorCertificates(trust, [extra] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, false)
            done(SecTrustEvaluateWithError(trust, nil))
        }, DispatchQueue.global())
    }
}
