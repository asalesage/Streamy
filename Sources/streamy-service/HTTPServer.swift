import Foundation
import Network

struct HTTPRequest {
    var method: String
    var path: String
    var query: [String: String]
    var headers: [String: String] // lowercased names
    var body: Data

    func header(_ name: String) -> String? { headers[name.lowercased()] }

    func jsonBody() -> [String: Any] {
        guard !body.isEmpty, let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return [:] }
        return obj
    }
}

struct HTTPResponse {
    var status: Int
    var headers: [String: String] = [:]
    var body: Data = Data()

    static func json(_ status: Int, _ obj: Any, headers: [String: String] = [:]) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
        var h = headers
        h["Content-Type"] = "application/json"
        return HTTPResponse(status: status, headers: h, body: data)
    }

    static func encodable<T: Encodable>(_ status: Int, _ value: T) -> HTTPResponse {
        let data = (try? JSONEncoder.studioAPI.encode(value)) ?? Data("{}".utf8)
        return HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: data)
    }

    static func error(_ status: Int, _ message: String) -> HTTPResponse { .json(status, ["ok": false, "error": message]) }
}

extension JSONEncoder {
    static var studioAPI: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }
}

/// Small HTTP/1.1 server on Network.framework: one request per connection, bounded sizes.
final class HTTPServer: @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse

    private let listener: NWListener
    private let handler: Handler
    private let queue = DispatchQueue(label: "http", attributes: .concurrent)
    private let maxBody = 1 << 20

    init(host: String, port: UInt16, handler: @escaping Handler) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params)
        self.handler = handler
    }

    func start(onReady: @escaping @Sendable (Result<Void, Error>) -> Void) {
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: onReady(.success(()))
            case .failed(let err): onReady(.failure(err))
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.start(queue: queue)
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        read(conn, buffer: Data())
        queue.asyncAfter(deadline: .now() + 30) { conn.cancel() }
    }

    private func read(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let req = self.parse(buf) {
                Task {
                    let resp = await self.handler(req)
                    self.send(resp, on: conn)
                }
                return
            }
            if error != nil || isComplete || buf.count > self.maxBody + 65536 {
                if buf.count > self.maxBody + 65536 { self.send(.error(413, "Request too large"), on: conn) } else { conn.cancel() }
                return
            }
            self.read(conn, buffer: buf)
        }
    }

    private func parse(_ buf: Data) -> HTTPRequest? {
        guard let sep = buf.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: buf[buf.startIndex..<sep.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let c = line.firstIndex(of: ":") else { continue }
            headers[line[..<c].lowercased()] = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        guard let length = Int(headers["content-length"] ?? "0"), length >= 0 else {
            return HTTPRequest(method: "BAD_REQUEST", path: "/", query: [:], headers: headers, body: Data())
        }
        guard length <= maxBody else { return HTTPRequest(method: "TOO_LARGE", path: "/", query: [:], headers: headers, body: Data()) }
        let bodyStart = sep.upperBound
        guard buf.count - bodyStart >= length else { return nil }
        let body = buf[bodyStart..<(bodyStart + length)]
        let target = String(requestLine[1])
        let comps = URLComponents(string: target)
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        return HTTPRequest(method: String(requestLine[0]).uppercased(), path: comps?.path ?? target,
                           query: query, headers: headers, body: Data(body))
    }

    private func send(_ resp: HTTPResponse, on conn: NWConnection) {
        var head = "HTTP/1.1 \(resp.status) \(Self.reason(resp.status))\r\n"
        var headers = resp.headers
        headers["Content-Length"] = "\(resp.body.count)"
        headers["Connection"] = "close"
        headers["Cache-Control"] = "no-store"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var out = Data(head.utf8)
        out.append(resp.body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    static func reason(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 422: return "Unprocessable Entity"
        case 503: return "Service Unavailable"
        default: return code < 400 ? "OK" : "Error"
        }
    }
}
