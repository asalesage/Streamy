import Foundation

// The part of RTMP that live publishing uses: AMF0 commands, and messages cut into chunks.

struct RTMPError: Error { let what: String; init(_ what: String) { self.what = what } }

struct RTMPMessage {
    enum Kind { static let chunkSize: UInt8 = 1, ack: UInt8 = 3, control: UInt8 = 4, windowAck: UInt8 = 5, peerBandwidth: UInt8 = 6
        static let audio: UInt8 = 8, video: UInt8 = 9, data: UInt8 = 18, command: UInt8 = 20 }
    var kind: UInt8
    var stream: UInt32 = 0
    var time: UInt32 = 0
    var body: Data
}

// MARK: - AMF0

enum AMF: Equatable {
    case number(Double), bool(Bool), string(String), object([String: AMF]), null, array([AMF])

    var string: String? { if case .string(let s) = self { return s } else { return nil } }
    var number: Double? { if case .number(let n) = self { return n } else { return nil } }
    subscript(key: String) -> AMF? { if case .object(let o) = self { return o[key] } else { return nil } }

    func encode(into d: inout Data) {
        func text(_ s: String) { let u = Data(s.utf8.prefix(0xffff)); d.append(be16: u.count); d.append(u) }
        switch self {
        case .number(let n): d.append(0); d.append(contentsOf: withUnsafeBytes(of: n.bitPattern.bigEndian, Array.init))
        case .bool(let b): d.append(1); d.append(b ? 1 : 0)
        case .string(let s): d.append(2); text(s)
        case .object(let o):
            d.append(3)
            for k in o.keys.sorted() { text(k); o[k]!.encode(into: &d) }
            d.append(contentsOf: [0, 0, 9])
        case .null: d.append(5)
        case .array(let a): d.append(10); d.append(be32: a.count); a.forEach { $0.encode(into: &d) }
        }
    }

    static func encode(_ values: [AMF]) -> Data { var d = Data(); values.forEach { $0.encode(into: &d) }; return d }

    static func decodeAll(_ data: Data) throws -> [AMF] {
        var r = Reader(bytes: [UInt8](data)), out: [AMF] = []
        while r.pos < r.bytes.count { out.append(try r.value(depth: 0)) }
        return out
    }

    private struct Reader {
        let bytes: [UInt8]
        var pos = 0
        mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
            guard n >= 0, bytes.count - pos >= n else { throw RTMPError("cut-off command") }
            defer { pos += n }
            return bytes[pos..<pos + n]
        }
        mutating func int(_ n: Int) throws -> Int { try take(n).reduce(0) { $0 << 8 | Int($1) } }
        mutating func text(_ width: Int) throws -> String { String(decoding: try take(try int(width)), as: UTF8.self) }
        mutating func pairs(_ depth: Int) throws -> AMF {
            var o: [String: AMF] = [:]
            while true {
                let key = try text(2)
                if key.isEmpty, pos < bytes.count, bytes[pos] == 9 { pos += 1; return .object(o) }
                o[key] = try value(depth: depth + 1)
            }
        }
        mutating func value(depth: Int) throws -> AMF {
            guard depth < 16 else { throw RTMPError("command nested too deep") }
            switch try int(1) {
            case 0: return .number(Double(bitPattern: try take(8).reduce(0) { $0 << 8 | UInt64($1) }))
            case 1: return .bool(try int(1) != 0)
            case 2: return .string(try text(2))
            case 3: return try pairs(depth)
            case 5, 6: return .null
            case 8: _ = try take(4); return try pairs(depth)
            case 10:
                var a: [AMF] = []
                for _ in 0..<(try int(4)) { a.append(try value(depth: depth + 1)) }
                return .array(a)
            case 11: _ = try take(10); return .null // a date
            case 12: return .string(try text(4))
            default: throw RTMPError("unknown command value")
            }
        }
    }
}

extension Data {
    mutating func append(be16 v: Int) { append(contentsOf: [UInt8(v >> 8 & 255), UInt8(v & 255)]) }
    mutating func append(be24 v: Int) { append(contentsOf: [UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)]) }
    mutating func append(be32 v: Int) { append(be16: v >> 16 & 0xffff); append(be16: v & 0xffff) }
    var be32: Int { prefix(4).reduce(0) { $0 << 8 | Int($1) } }
}

// MARK: - Chunks

/// Puts messages back together from whatever pieces the network delivers.
struct ChunkReader {
    private struct Line { var time: UInt32 = 0, delta: UInt32 = 0, length = 0, kind: UInt8 = 0, stream: UInt32 = 0, extended = false, body = Data() }
    private var size = 128
    private var lines: [Int: Line] = [:]
    private var buffer: [UInt8] = []
    private var start = 0

    mutating func append(_ data: Data) {
        if start > 0 { buffer.removeFirst(start); start = 0 }
        buffer.append(contentsOf: data)
    }

    /// Raw bytes, for the handshake that comes before any chunk.
    mutating func take(_ n: Int) -> Data? {
        guard buffer.count - start >= n else { return nil }
        defer { start += n }
        return Data(buffer[start..<start + n])
    }

    /// The next whole message, or nil until more arrives.
    mutating func next() throws -> RTMPMessage? {
        while true {
            var p = start
            let end = buffer.count
            func int(_ at: Int, _ n: Int) -> Int { buffer[at..<at + n].reduce(0) { $0 << 8 | Int($1) } }
            guard end - p >= 1 else { return nil }
            let format = Int(buffer[p] >> 6)
            var id = Int(buffer[p] & 63)
            p += 1
            if id < 2 {
                guard end - p >= id + 1 else { return nil }
                id = id == 0 ? 64 + Int(buffer[p]) : 64 + Int(buffer[p]) + Int(buffer[p + 1]) << 8
                p += buffer[start] & 63 == 0 ? 1 : 2
            }
            guard lines[id] != nil || (format == 0 && lines.count < 64) else { throw RTMPError("unexpected chunk") }
            var line = lines[id] ?? Line()
            let header = [11, 7, 3, 0][format]
            guard end - p >= header else { return nil }
            let fresh = line.body.isEmpty
            if format < 3 {
                guard fresh else { throw RTMPError("message cut short") }
                line.extended = int(p, 3) == 0xffffff
                line.delta = UInt32(int(p, 3))
                if format < 2 { line.length = int(p + 3, 3); line.kind = buffer[p + 6] }
                if format == 0 { line.stream = UInt32(buffer[p + 7]) | UInt32(buffer[p + 8]) << 8 | UInt32(buffer[p + 9]) << 16 | UInt32(buffer[p + 10]) << 24 }
            }
            p += header
            if line.extended {
                guard end - p >= 4 else { return nil }
                if format < 3 { line.delta = UInt32(int(p, 4)) }
                p += 4
            }
            let part = min(size, line.length - line.body.count)
            guard end - p >= part else { return nil }
            if fresh {
                if format == 0 { line.time = line.delta; line.delta = 0 } else { line.time = line.time &+ line.delta }
            }
            line.body.append(contentsOf: buffer[p..<p + part])
            start = p + part
            guard line.body.count >= line.length else { lines[id] = line; continue }
            let message = RTMPMessage(kind: line.kind, stream: line.stream, time: line.time, body: line.body)
            line.body = Data()
            lines[id] = line
            if message.kind == RTMPMessage.Kind.chunkSize {
                guard message.body.count >= 4, (1...0xffffff).contains(message.body.be32) else { throw RTMPError("bad chunk size") }
                size = message.body.be32
                continue
            }
            return message
        }
    }
}

/// Cuts messages into chunks. After the first on each line only time differences are sent, as OBS does,
/// so a show longer than 4.6 hours never needs the extended timestamps some servers get wrong.
struct ChunkWriter {
    static let size = 4096
    private var last: [UInt8: UInt32] = [:]

    static var announceSize: RTMPMessage {
        var d = Data(); d.append(be32: size)
        return RTMPMessage(kind: RTMPMessage.Kind.chunkSize, body: d)
    }

    mutating func encode(_ m: RTMPMessage, chunk: Int = ChunkWriter.size) -> Data {
        let line: UInt8 = switch m.kind {
        case RTMPMessage.Kind.audio: 4
        case RTMPMessage.Kind.video: 6
        case RTMPMessage.Kind.data: 5
        case RTMPMessage.Kind.command: 3
        default: 2
        }
        var out = Data(capacity: m.body.count + 16 + m.body.count / chunk)
        // The short header has no stream id, so it's only for the media lines, which never change stream.
        let previous = line >= 4 ? last[line] : nil
        let short = previous.map { m.time >= $0 && m.time - $0 < 0xffffff } ?? false
        let time = short ? m.time - previous! : m.time
        last[line] = m.time
        out.append(short ? 0x40 | line : line)
        out.append(be24: Int(min(time, 0xffffff)))
        out.append(be24: m.body.count)
        out.append(m.kind)
        if !short { out.append(contentsOf: withUnsafeBytes(of: m.stream.littleEndian, Array.init)) }
        let extended = time >= 0xffffff
        if extended { out.append(be32: Int(time)) }
        var at = m.body.startIndex
        while true {
            let next = min(at + chunk, m.body.endIndex)
            out.append(m.body[at..<next])
            at = next
            guard at < m.body.endIndex else { return out }
            out.append(0xc0 | line)
            if extended { out.append(be32: Int(time)) }
        }
    }
}

// MARK: - Media

/// One audio or video message, with the few facts the relay needs about it.
struct Media {
    enum Role { case header, keyframe, frame, audio }
    var message: RTMPMessage
    var role: Role

    init?(_ m: RTMPMessage) {
        guard let first = m.body.first else { return nil }
        message = m
        if m.kind == RTMPMessage.Kind.audio {
            // AAC says what it is in the second byte; the newer formats say it in the first.
            let second = m.body.dropFirst().first
            role = (first >> 4 == 10 && second == 0) || (first >> 4 == 9 && first & 15 == 0) ? .header : .audio
        } else if first & 0x80 != 0 { // HEVC and AV1
            let packet = first & 15
            role = packet == 0 || packet == 4 ? .header : (first >> 4 & 7 == 1 ? .keyframe : .frame)
        } else {
            role = first & 15 == 7 && m.body.dropFirst().first == 0 ? .header : (first >> 4 == 1 ? .keyframe : .frame)
        }
    }

    var isVideo: Bool { message.kind == RTMPMessage.Kind.video }
}
