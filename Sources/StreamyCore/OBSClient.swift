import Foundation
import CryptoKit

/// Minimal OBS WebSocket v5 client (rpcVersion 1). Thread-safe; one connection at a time.
public final class OBSClient: @unchecked Sendable {
    public struct Config: Sendable {
        public var host: String
        public var port: Int
        public var password: String?
        public var serverEnabledInOBS: Bool?

        public init(host: String = "127.0.0.1", port: Int = 4455, password: String? = nil, serverEnabledInOBS: Bool? = nil) {
            self.host = host; self.port = port; self.password = password; self.serverEnabledInOBS = serverEnabledInOBS
        }

        /// Env overrides (OBS_WS_HOST/PORT/PASSWORD) win; otherwise read OBS's own obs-websocket config.
        public static func local() -> Config {
            let env = ProcessInfo.processInfo.environment
            var cfg = Config()
            let path = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/obs-studio/plugin_config/obs-websocket/config.json")
            if let data = try? Data(contentsOf: path),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let p = obj["server_port"] as? Int { cfg.port = p }
                if (obj["auth_required"] as? Bool) ?? true, let pw = obj["server_password"] as? String, !pw.isEmpty { cfg.password = pw }
                cfg.serverEnabledInOBS = obj["server_enabled"] as? Bool
            }
            if let h = env["OBS_WS_HOST"], !h.isEmpty { cfg.host = h }
            if let p = env["OBS_WS_PORT"].flatMap(Int.init) { cfg.port = p; cfg.serverEnabledInOBS = nil }
            if let pw = env["OBS_WS_PASSWORD"] { cfg.password = pw.isEmpty ? nil : pw }
            return cfg
        }
    }

    public enum OBSError: Error, LocalizedError {
        case notConnected
        case timeout(String)
        case authFailed
        case requestFailed(type: String, code: Int, comment: String?)
        case closed(String)

        public var errorDescription: String? {
            switch self {
            case .notConnected: return "Not connected to OBS"
            case .timeout(let what): return "OBS did not answer (\(what))"
            case .authFailed: return "OBS rejected the WebSocket password"
            case .requestFailed(let t, let c, let m): return "OBS \(t) failed (\(c))\(m.map { ": \($0)" } ?? "")"
            case .closed(let why): return "OBS connection closed: \(why)"
            }
        }
    }

    public typealias JSON = [String: Any]

    public var config: Config
    public var onEvent: ((String, JSON) -> Void)?
    public var onDisconnect: ((String) -> Void)?

    private let lock = NSLock()
    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private var identified = false
    private var identifyContinuation: CheckedContinuation<Void, Error>?
    private var pending: [String: CheckedContinuation<JSON, Error>] = [:]
    private var pendingTypes: [String: String] = [:]

    public init(config: Config) {
        self.config = config
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        session = URLSession(configuration: cfg)
    }

    public var isIdentified: Bool { lock.withLock { identified } }

    public func connect(timeout: TimeInterval = 5) async throws {
        disconnect(reason: "reconnecting", notify: false)
        guard let url = URL(string: "ws://\(config.host):\(config.port)") else { throw OBSError.notConnected }
        let t = session.webSocketTask(with: url, protocols: ["obswebsocket.json"])
        lock.withLock { task = t; identified = false }
        t.resume()
        receive(on: t)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            lock.withLock { identifyContinuation = c }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                let cont: CheckedContinuation<Void, Error>? = self.lock.withLock {
                    let c = self.identifyContinuation; self.identifyContinuation = nil; return c
                }
                if cont != nil {
                    cont?.resume(throwing: OBSError.timeout("connect"))
                    self.disconnect(reason: "connect timeout", notify: false)
                }
            }
        }
    }

    public func disconnect(reason: String = "closed", notify: Bool = true) {
        let (t, conts, idCont, wasIdentified): (URLSessionWebSocketTask?, [CheckedContinuation<JSON, Error>], CheckedContinuation<Void, Error>?, Bool) = lock.withLock {
            let t = task; task = nil
            let wasId = identified; identified = false
            let c = Array(pending.values); pending.removeAll(); pendingTypes.removeAll()
            let ic = identifyContinuation; identifyContinuation = nil
            return (t, c, ic, wasId)
        }
        t?.cancel(with: .goingAway, reason: nil)
        conts.forEach { $0.resume(throwing: OBSError.closed(reason)) }
        idCont?.resume(throwing: OBSError.closed(reason))
        if notify && wasIdentified { onDisconnect?(reason) }
    }

    @discardableResult
    public func request(_ type: String, _ data: JSON = [:], timeout: TimeInterval = 5) async throws -> JSON {
        let (t, ok): (URLSessionWebSocketTask?, Bool) = lock.withLock { (task, identified) }
        guard let t, ok else { throw OBSError.notConnected }
        let id = UUID().uuidString
        var d: JSON = ["requestType": type, "requestId": id]
        if !data.isEmpty { d["requestData"] = data }
        let msg = try Self.encode(["op": 6, "d": d])
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<JSON, Error>) in
            lock.withLock { pending[id] = c; pendingTypes[id] = type }
            t.send(.string(msg)) { [weak self] err in
                if let err { self?.finish(id, .failure(err)) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.finish(id, .failure(OBSError.timeout(type)))
            }
        }
    }

    // MARK: private

    private func finish(_ id: String, _ result: Result<JSON, Error>) {
        let c: CheckedContinuation<JSON, Error>? = lock.withLock {
            pendingTypes.removeValue(forKey: id)
            return pending.removeValue(forKey: id)
        }
        c?.resume(with: result)
    }

    private func receive(on t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self else { return }
            let current = self.lock.withLock { self.task === t }
            guard current else { return }
            switch result {
            case .failure(let err):
                self.disconnect(reason: err.localizedDescription)
            case .success(let message):
                var text: String?
                switch message {
                case .string(let s): text = s
                case .data(let d): text = String(data: d, encoding: .utf8)
                @unknown default: break
                }
                if let text { self.handle(text, on: t) }
                self.receive(on: t)
            }
        }
    }

    private func handle(_ text: String, on t: URLSessionWebSocketTask) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? JSON,
              let op = obj["op"] as? Int else { return }
        let d = obj["d"] as? JSON ?? [:]
        switch op {
        case 0: // Hello
            var identify: JSON = ["rpcVersion": 1, "eventSubscriptions": (1 << 0) | (1 << 2) | (1 << 6) | (1 << 16)]   // general, scenes, outputs, audio meters
            if let auth = d["authentication"] as? JSON,
               let challenge = auth["challenge"] as? String, let salt = auth["salt"] as? String {
                guard let pw = config.password else {
                    failIdentify(OBSError.authFailed); return
                }
                identify["authentication"] = Self.authString(password: pw, salt: salt, challenge: challenge)
            }
            if let msg = try? Self.encode(["op": 1, "d": identify]) {
                t.send(.string(msg)) { _ in }
            }
        case 2: // Identified
            let c: CheckedContinuation<Void, Error>? = lock.withLock {
                identified = true
                let c = identifyContinuation; identifyContinuation = nil; return c
            }
            c?.resume()
        case 5: // Event
            if let type = d["eventType"] as? String { onEvent?(type, d["eventData"] as? JSON ?? [:]) }
        case 7: // RequestResponse
            guard let id = d["requestId"] as? String else { return }
            let status = d["requestStatus"] as? JSON ?? [:]
            if (status["result"] as? Bool) == true {
                finish(id, .success(d["responseData"] as? JSON ?? [:]))
            } else {
                let type = lock.withLock { pendingTypes[id] } ?? (d["requestType"] as? String ?? "request")
                finish(id, .failure(OBSError.requestFailed(type: type, code: status["code"] as? Int ?? -1,
                                                           comment: status["comment"] as? String)))
            }
        default:
            break
        }
    }

    private func failIdentify(_ error: Error) {
        let c: CheckedContinuation<Void, Error>? = lock.withLock {
            let c = identifyContinuation; identifyContinuation = nil; return c
        }
        c?.resume(throwing: error)
        disconnect(reason: error.localizedDescription, notify: false)
    }

    public static func authString(password: String, salt: String, challenge: String) -> String {
        let secret = Data(SHA256.hash(data: Data((password + salt).utf8))).base64EncodedString()
        return Data(SHA256.hash(data: Data((secret + challenge).utf8))).base64EncodedString()
    }

    static func encode(_ obj: JSON) throws -> String {
        String(data: try JSONSerialization.data(withJSONObject: obj), encoding: .utf8) ?? "{}"
    }
}
