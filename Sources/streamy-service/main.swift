import Foundation
import StreamyCore

// Streamy's service: the MCP server, Stream Deck triggers and the app's API, all through one OBS controller.

setvbuf(stdout, nil, _IOLBF, 0)
let iso = ISO8601DateFormatter()
let log: @Sendable (String) -> Void = { print("\(iso.string(from: Date())) \($0)") }

do { try StreamyPaths.ensure() } catch { log("Can't create data folder: \(error)"); exit(1) }

let token: String
do { token = try StreamyEnv.loadOrCreateToken() } catch { log("Can't load API key: \(error)"); exit(1) }

let bindHost = ProcessInfo.processInfo.environment["STUDIO_MCP_HOST"] ?? "127.0.0.1"
let port = StreamyEnv.port
let controller = StreamController(log: log)
let serverVersion = StreamyInfo.version

func authorized(_ req: HTTPRequest) -> Bool {
    guard let h = req.header("authorization"), h.hasPrefix("Bearer ") else { return false }
    let given = Array(h.dropFirst(7).utf8)
    let expected = Array(token.utf8)
    guard given.count == expected.count else { return false }
    var diff: UInt8 = 0
    for i in 0..<given.count { diff |= given[i] ^ expected[i] }
    return diff == 0
}

/// Rejects browser pages on other origins (DNS-rebinding guard). Non-browser clients send no Origin.
func originAllowed(_ req: HTTPRequest) -> Bool {
    guard let origin = req.header("origin"), !origin.isEmpty, origin != "null" else { return true }
    guard let host = URL(string: origin)?.host?.lowercased() else { return false }
    return host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".ts.net")
}

/// A web page can point its own domain at this Mac; its requests then carry that domain as the Host.
func hostAllowed(_ req: HTTPRequest) -> Bool {
    guard let raw = req.header("host"), !raw.isEmpty else { return true }
    guard let host = URL(string: "http://\(raw)")?.host?.lowercased() else { return false }
    return ["localhost", "127.0.0.1", "::1", "[::1]", bindHost.lowercased()].contains(host) || host.hasSuffix(".ts.net")
}

/// JSON true only. Foundation would otherwise also read the number 1 as true.
func isTrue(_ v: Any?) -> Bool {
    guard let n = v as? NSNumber else { return false }
    return CFGetTypeID(n) == CFBooleanGetTypeID() && n.boolValue
}

func errorResponse(_ error: Error) -> HTTPResponse {
    switch error {
    case StreamyError.liveLocked: return .error(409, error.localizedDescription)
    case StreamyError.refused(let m): return .error(422, m)
    case StreamyError.notReady(let m): return .error(409, m)
    case StreamyError.notFound(let m): return .error(404, m)
    case StreamyError.validation(let m): return .error(422, m)
    default: return .error(500, error.localizedDescription)
    }
}

func boolParam(_ v: Any?) -> Bool {
    if let b = v as? Bool { return b }
    if let s = v as? String { return ["true", "1", "yes"].contains(s.lowercased()) }
    if let n = v as? Int { return n == 1 }
    return false
}

/// An unclear answer to "is this a rehearsal?" is refused: guessing no could put a rehearsal on the public stream.
func rehearsalArg(_ v: Any?) throws -> Bool {
    guard let v, !(v is NSNull) else { return false }
    guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw StreamyError.validation("rehearsal must be true or false.") }
    return n.boolValue
}

/// The same for plain HTTP, where a query string can only carry text.
func rehearsalParam(_ v: Any?) throws -> Bool {
    if let s = v as? String {
        if ["true", "1", "yes"].contains(s.lowercased()) { return true }
        if ["false", "0", "no"].contains(s.lowercased()) { return false }
        throw StreamyError.validation("rehearsal must be true or false.")
    }
    return try rehearsalArg(v)
}

// MARK: - Router

let server = try HTTPServer(host: bindHost, port: port) { req in
    if req.method == "TOO_LARGE" { return .error(413, "Request too large") }
    if req.method == "BAD_REQUEST" { return .error(400, "Bad Content-Length") }
    guard hostAllowed(req) else { return .error(403, "Host not allowed") }
    guard originAllowed(req) else { return .error(403, "Origin not allowed") }

    if req.path == "/health" && req.method == "GET" {
        // Without the key, only "the service is up". Studio details need the key.
        guard authorized(req) else { return .json(200, ["ok": true, "version": serverVersion]) }
        let s = await controller.snapshot()
        return .json(200, [
            "ok": true,
            "version": serverVersion,
            "obsConnected": s.obsConnected,
            "atemSignal": s.atem.signal,
            "activeClient": s.activeClientName as Any? ?? NSNull(),
            "activeClientId": s.activeClientId as Any? ?? NSNull(),
            "streamState": s.stream.state,
        ])
    }

    guard authorized(req) else {
        return .json(401, ["ok": false, "error": "Missing or invalid Bearer token"], headers: ["WWW-Authenticate": "Bearer"])
    }

    // Body fields win, query string is a fallback (handy for simple Companion buttons).
    var params: [String: Any] = req.query
    for (k, v) in req.jsonBody() { params[k] = v }

    switch (req.method, req.path) {
    case ("POST", "/mcp"):
        return await MCPHandler.handle(req)
    case ("GET", "/mcp"):
        return HTTPResponse(status: 405, headers: ["Allow": "POST, DELETE"])
    case ("DELETE", "/mcp"):
        return HTTPResponse(status: 204)

    case ("GET", "/api/status"):
        return .encodable(200, await controller.snapshot())
    case ("GET", "/api/clients"):
        return .encodable(200, await controller.clients())
    case ("POST", "/api/preflight"), ("GET", "/api/preflight"):
        return .encodable(200, await controller.preflight())
    case ("POST", "/api/switch-client"):
        guard let id = params["client_id"] as? String, !id.isEmpty else { return .error(400, "client_id is required") }
        do { return .encodable(200, try await controller.switchClient(id, rehearsal: try rehearsalParam(params["rehearsal"]))) } catch { return errorResponse(error) }
    case ("POST", "/api/start-stream"):
        do {
            return .encodable(200, try await controller.startStream(confirm: boolParam(params["confirm"]),
                                                                    clientId: params["client_id"] as? String,
                                                                    rehearsal: try rehearsalParam(params["rehearsal"])))
        } catch { return errorResponse(error) }
    case ("POST", "/api/stop-stream"):
        do { return .encodable(200, try await controller.stopStream(confirm: boolParam(params["confirm"]))) }
        catch { return errorResponse(error) }
    case ("POST", "/api/stop-recording"):
        do { return .encodable(200, try await controller.stopRecording(confirm: boolParam(params["confirm"]))) }
        catch { return errorResponse(error) }
    case ("GET", "/api/preview.jpg"):
        do {
            let data = try await controller.programPreviewJPEG()
            return HTTPResponse(status: 200, headers: ["Content-Type": "image/jpeg"], body: data)
        } catch { return .error(503, error.localizedDescription) }
    default:
        return .error(404, "Not found")
    }
}

// MARK: - MCP (Streamable HTTP, JSON responses)

enum MCPHandler {
    static let supportedVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    static let tools: [[String: Any]] = [
        tool("list_clients", "List the studio's client profiles (name, show title, destinations with platform and aspect). Never returns RTMP URLs or stream keys.",
             [:], readOnly: true),
        tool("get_status", "Live studio status: OBS and ATEM health, the loaded client, stream state (disconnected/standby/connecting/live/stopping/error), bitrate, FPS, dropped frames and per-destination status.",
             [:], readOnly: true),
        tool("preflight", "Readiness checklist (pass/warn/fail) for going live with the loaded client. Changes nothing.",
             [:], readOnly: true),
        tool("switch_client", "Load a client profile and point OBS at its destinations. Refused while on air.",
             ["client_id": ["type": "string", "description": "Client id from list_clients"],
              "rehearsal": ["type": "boolean", "description": "Load the client's private rehearsal stream instead of the real show. Default false."]], required: ["client_id"]),
        tool("start_stream", "GO LIVE for the loaded client. Only runs with confirm: true AND client_id equal to the loaded client's id, and only if preflight has no failures. Confirm the client with the operator first.",
             ["confirm": ["type": "boolean", "const": true, "description": "Must be true"],
              "client_id": ["type": "string", "description": "Must equal the loaded client's id"],
              "rehearsal": ["type": "boolean", "description": "Must be true if a rehearsal is loaded (get_status: rehearsal), false or absent for the real show"]],
             required: ["confirm", "client_id"], destructive: true),
        tool("stop_stream", "END the live stream. Only runs with confirm: true. Confirm with the operator first.",
             ["confirm": ["type": "boolean", "const": true, "description": "Must be true"]],
             required: ["confirm"], destructive: true),
    ]

    static func tool(_ name: String, _ desc: String, _ props: [String: Any], required: [String] = [],
                     readOnly: Bool = false, destructive: Bool = false) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": props, "additionalProperties": false]
        if !required.isEmpty { schema["required"] = required }
        return ["name": name, "description": desc, "inputSchema": schema,
                "annotations": ["readOnlyHint": readOnly, "destructiveHint": destructive, "openWorldHint": true]]
    }

    static func handle(_ req: HTTPRequest) async -> HTTPResponse {
        guard let parsed = try? JSONSerialization.jsonObject(with: req.body) else {
            return .json(400, rpcError(nil, -32700, "Parse error"))
        }
        if let batch = parsed as? [[String: Any]] {
            var out: [[String: Any]] = []
            for msg in batch { if let r = await dispatch(msg) { out.append(r.body) } }
            return out.isEmpty ? HTTPResponse(status: 202) : .json(200, out)
        }
        guard let msg = parsed as? [String: Any] else { return .json(400, rpcError(nil, -32600, "Invalid request")) }
        guard let result = await dispatch(msg) else { return HTTPResponse(status: 202) }
        return .json(200, result.body, headers: result.headers)
    }

    /// Returns nil for notifications and client responses.
    static func dispatch(_ msg: [String: Any]) async -> (body: [String: Any], headers: [String: String])? {
        guard let method = msg["method"] as? String else { return nil }
        guard let id = msg["id"] else { return nil }
        let params = msg["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? supportedVersions[0]
            let version = supportedVersions.contains(requested) ? requested : supportedVersions[0]
            return (ok(id, [
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "streamy", "title": "Streamy", "version": serverVersion],
                "instructions": "Streamy controls this studio's OBS stream. Call get_status or preflight before acting. start_stream and stop_stream affect a real broadcast: confirm the client name with the operator, then pass confirm: true (and the loaded client_id for start_stream).",
            ]), ["Mcp-Session-Id": UUID().uuidString])
        case "ping":
            return (ok(id, [:]), [:])
        case "tools/list":
            return (ok(id, ["tools": tools]), [:])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: Any] ?? [:]
            return (ok(id, await call(name, args)), [:])
        default:
            return (rpcError(id, -32601, "Method not found: \(method)"), [:])
        }
    }

    static func call(_ name: String, _ args: [String: Any]) async -> [String: Any] {
        do {
            switch name {
            case "list_clients": return result(["clients": await controller.clients()])
            case "get_status": return result(await controller.snapshot())
            case "preflight": return result(await controller.preflight())
            case "switch_client":
                guard let id = args["client_id"] as? String else { throw StreamyError.validation("client_id is required") }
                return result(try await controller.switchClient(id, rehearsal: try rehearsalArg(args["rehearsal"])))
            case "start_stream":
                return result(try await controller.startStream(confirm: isTrue(args["confirm"]),
                                                              clientId: args["client_id"] as? String,
                                                              rehearsal: try rehearsalArg(args["rehearsal"])))
            case "stop_stream":
                return result(try await controller.stopStream(confirm: isTrue(args["confirm"])))
            default:
                return toolError("Unknown tool: \(name)")
            }
        } catch {
            return toolError(error.localizedDescription)
        }
    }

    struct Wrap<T: Encodable>: Encodable { let value: T }

    static func result<T: Encodable>(_ value: T) -> [String: Any] {
        let data = (try? JSONEncoder.studioAPI.encode(value)) ?? Data("{}".utf8)
        let text = String(data: data, encoding: .utf8) ?? "{}"
        var out: [String: Any] = ["content": [["type": "text", "text": text]], "isError": false]
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { out["structuredContent"] = obj }
        return out
    }

    static func toolError(_ message: String) -> [String: Any] {
        ["content": [["type": "text", "text": message]], "isError": true]
    }

    static func ok(_ id: Any, _ result: [String: Any]) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": result] }

    static func rpcError(_ id: Any?, _ code: Int, _ message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]]
    }
}

// MARK: - Start

Task { await controller.start() }
server.start { result in
    switch result {
    case .success: log("Streamy service listening on http://\(bindHost):\(port) (MCP at /mcp)")
    case .failure(let err): log("Can't listen on \(bindHost):\(port): \(err)"); exit(1)
    }
}
signal(SIGPIPE, SIG_IGN)
dispatchMain()
