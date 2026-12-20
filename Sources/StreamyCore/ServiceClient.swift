import Foundation

/// The app's link to the Streamy service (streamy-service). The app never talks to OBS directly for control,
/// so the UI, Stream Deck and AI agents all go through one controller.
public final class ServiceClient: @unchecked Sendable {
    public struct APIError: Error, LocalizedError {
        public var status: Int
        public var message: String
        public var errorDescription: String? { message }
    }

    public let baseURL: URL
    private let session: URLSession

    public init(port: UInt16 = StreamyEnv.port) {
        baseURL = URL(string: "http://127.0.0.1:\(port)")!
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 25
        session = URLSession(configuration: cfg)
    }

    private var token: String? { StreamyEnv.existingToken() }

    private func request(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> Data {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = method
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw APIError(status: status, message: msg ?? "Streamy service error (\(status))")
        }
        return data
    }

    public func status() async throws -> StatusSnapshot {
        try JSONDecoder.studio.decode(StatusSnapshot.self, from: try await request("GET", "api/status"))
    }

    public func preview() async throws -> Data { try await request("GET", "api/preview.jpg") }

    public func switchClient(_ id: String, rehearsal: Bool = false) async throws {
        _ = try await request("POST", "api/switch-client", body: ["client_id": id, "rehearsal": rehearsal])
    }

    public func startStream(clientId: String, rehearsal: Bool = false) async throws {
        _ = try await request("POST", "api/start-stream", body: ["client_id": clientId, "confirm": true, "rehearsal": rehearsal])
    }

    public func stopRecording() async throws {
        _ = try await request("POST", "api/stop-recording", body: ["confirm": true])
    }

    public func stopStream() async throws {
        _ = try await request("POST", "api/stop-stream", body: ["confirm": true])
    }

    public func preflight() async throws -> PreflightReport {
        try JSONDecoder.studio.decode(PreflightReport.self, from: try await request("POST", "api/preflight"))
    }
}
