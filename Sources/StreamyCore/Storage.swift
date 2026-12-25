import Foundation

/// One version for the app, the service and the MCP handshake. scripts/build-app.sh reads it from here.
public enum StreamyInfo {
    public static let version = "1.3.0"
    /// The background service's launchd name. STREAMY_SERVICE_LABEL replaces it in tests only.
    public static var serviceLabel: String {
        ProcessInfo.processInfo.environment["STREAMY_SERVICE_LABEL"] ?? "io.github.asalesage.streamy.service"
    }
}

// MARK: - Paths

public enum StreamyPaths {
    private static var override: URL? {
        guard let path = ProcessInfo.processInfo.environment["STREAMY_HOME"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }
    private static var support: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
    }
    public static var root: URL { override ?? support.appendingPathComponent("Streamy", isDirectory: true) }
    public static var logos: URL { root.appendingPathComponent("logos", isDirectory: true) }
    public static var profiles: URL { root.appendingPathComponent("profiles", isDirectory: true) }
    public static var secrets: URL { root.appendingPathComponent("secrets", isDirectory: true) }
    public static var streamKeysFile: URL { secrets.appendingPathComponent("stream-keys.json") }
    public static var envFile: URL { root.appendingPathComponent(".env") }
    public static var stateFile: URL { root.appendingPathComponent("state.json") }
    public static var logs: URL { root.appendingPathComponent("logs", isDirectory: true) }

    public static func ensure() throws {
        let fm = FileManager.default
        for dir in [root, profiles, logs] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try fm.createDirectory(at: secrets, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: secrets.path)
        // A file copied here by hand can arrive readable by everyone.
        for file in [streamKeysFile, envFile] where fm.fileExists(atPath: file.path) {
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }
}

/// Writes `data` so the file never exists with looser permissions than `mode`.
func writeFile(_ data: Data, to url: URL, mode: Int) throws {
    let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
    guard FileManager.default.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: mode]) else {
        throw StreamyError.storage("Could not write \(url.lastPathComponent)")
    }
    let handle = try FileHandle(forWritingTo: tmp)
    try handle.write(contentsOf: data)
    try handle.close()
    if FileManager.default.fileExists(atPath: url.path) {
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
    } else {
        try FileManager.default.moveItem(at: tmp, to: url)
    }
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
}

// MARK: - Models

public enum Aspect: String, Codable, CaseIterable, Sendable {
    case landscape = "16:9"
    case vertical = "9:16"
}

public struct Destination: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var platform: String
    public var aspect: Aspect
    public var rtmpURL: String

    public init(id: String = Destination.newID(), platform: String, aspect: Aspect, rtmpURL: String) {
        self.id = id; self.platform = platform; self.aspect = aspect; self.rtmpURL = rtmpURL
    }

    public static func newID() -> String { "dst-" + UUID().uuidString.prefix(8).lowercased() }
}

/// One client = one JSON file in profiles/. Stream keys are never stored here.
public struct ClientProfile: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var clientName: String
    public var showTitle: String
    public var destinations: [Destination]
    public var notes: String?
    public var thumbnailPath: String?
    /// A private stream to practise on. Never sent to unless rehearsal is switched on.
    public var rehearsal: Destination?
    /// Start an OBS recording with every show.
    public var recordShows: Bool?

    public init(id: String, clientName: String, showTitle: String, destinations: [Destination],
                notes: String? = nil, thumbnailPath: String? = nil, rehearsal: Destination? = nil, recordShows: Bool? = nil) {
        self.rehearsal = rehearsal; self.recordShows = recordShows
        self.id = id; self.clientName = clientName; self.showTitle = showTitle
        self.destinations = destinations; self.notes = notes; self.thumbnailPath = thumbnailPath
    }

    /// The destination OBS's own stream output carries: the first 16:9 one. Nil for 9:16-only clients,
    /// because OBS's own output is the 16:9 program and must never be sent to a vertical destination.
    public var primaryDestination: Destination? {
        destinations.first { $0.aspect == .landscape }
    }

    /// Every destination that owns a stream key, the rehearsal one included.
    public var allDestinations: [Destination] { destinations + (rehearsal.map { [$0] } ?? []) }

    /// This client with only its rehearsal stream, so every check and safeguard applies to it unchanged.
    public var rehearsing: ClientProfile? {
        guard let rehearsal else { return nil }
        var p = self
        p.destinations = [rehearsal]
        return p
    }

    public static func slug(from name: String) -> String {
        let lowered = name.lowercased()
        var out = ""
        var lastDash = false
        for scalar in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) && scalar.isASCII {
                out.unicodeScalars.append(scalar); lastDash = false
            } else if !lastDash && !out.isEmpty {
                out.append("-"); lastDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "client-" + UUID().uuidString.prefix(6).lowercased() : out
    }

    public static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" }
    }
}

public enum StreamyError: Error, LocalizedError, Equatable {
    case storage(String)
    case validation(String)
    case notFound(String)
    case liveLocked
    case notReady(String)
    case obs(String)
    case refused(String)

    public var errorDescription: String? {
        switch self {
        case .storage(let m), .validation(let m), .notFound(let m), .notReady(let m), .obs(let m), .refused(let m): return m
        case .liveLocked: return "Blocked while on air. Stop the stream first."
        }
    }
}

// MARK: - Profile store

public struct ProfileStore: Sendable {
    public init() {}

    public func list() -> [ClientProfile] {
        let dir = StreamyPaths.profiles
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        let decoder = JSONDecoder()
        return files
            .filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url),
                      let profile = try? decoder.decode(ClientProfile.self, from: data),
                      ClientProfile.isValidID(profile.id) else { return nil }
                return profile
            }
            .sorted { $0.clientName.localizedCaseInsensitiveCompare($1.clientName) == .orderedAscending }
    }

    public func get(_ id: String) -> ClientProfile? { list().first { $0.id == id } }

    /// Stream keys are filed by destination id, so an id used twice would send one client's show with another's key.
    /// Only hand-written profiles can cause this; the app makes a new id for every destination.
    public func sharedDestinationIDs() -> Set<String> {
        var seen = Set<String>(), shared = Set<String>()
        for d in list().flatMap(\.allDestinations) where !seen.insert(d.id).inserted { shared.insert(d.id) }
        return shared
    }

    public func save(_ profile: ClientProfile) throws {
        guard ClientProfile.isValidID(profile.id) else { throw StreamyError.validation("Invalid client id") }
        try StreamyPaths.ensure()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try writeFile(try encoder.encode(profile), to: url(for: profile.id), mode: 0o644)
    }

    public func delete(_ id: String) throws {
        guard ClientProfile.isValidID(id) else { return }
        let url = url(for: id)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    private func url(for id: String) -> URL { StreamyPaths.profiles.appendingPathComponent("\(id).json") }
}

// MARK: - Logos

/// Keeps its own copy of each client's logo, so moving or deleting the original file doesn't lose it.
public struct LogoStore: Sendable {
    public init() {}
    private var folder: URL { StreamyPaths.logos }

    /// Where a profile's logo is now. A path into a logos folder is looked up by file name, so logos survive the data folder moving.
    public static func url(for path: String) -> URL? {
        guard !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        if !FileManager.default.fileExists(atPath: url.path), url.deletingLastPathComponent().lastPathComponent == "logos" {
            return StreamyPaths.logos.appendingPathComponent(url.lastPathComponent)
        }
        return url
    }

    /// Saves under a new name each time and returns the path to store in the profile.
    public func save(_ png: Data, for clientID: String) throws -> String {
        guard ClientProfile.isValidID(clientID) else { throw StreamyError.validation("Invalid client id") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(clientID)-\(UUID().uuidString.prefix(8).lowercased()).png")
        try writeFile(png, to: url, mode: 0o644)
        return url.path
    }

    /// Only ever removes this store's own copies, never someone's original.
    public func remove(_ path: String) {
        guard let url = Self.url(for: path)?.standardizedFileURL,
              url.deletingLastPathComponent().path == folder.standardizedFileURL.path else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - Stream keys (0600 secrets file, never logged, never sent over the API)

public struct StreamKeyStore: Sendable {
    public init() {}

    /// Throws if the file exists but can't be read. Treating that as empty would let the next save erase every client's key.
    private func load() throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: StreamyPaths.streamKeysFile.path) else { return [:] }
        guard let data = try? Data(contentsOf: StreamyPaths.streamKeysFile),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            throw StreamyError.storage("The saved stream keys can't be read, so nothing was changed. Check secrets/stream-keys.json.")
        }
        return dict
    }

    private func store(_ dict: [String: String]) throws {
        try StreamyPaths.ensure()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try writeFile(try encoder.encode(dict), to: StreamyPaths.streamKeysFile, mode: 0o600)
    }

    public func key(for destinationID: String) -> String? {
        let k = (try? load())?[destinationID]
        return (k?.isEmpty ?? true) ? nil : k
    }

    public func hasKey(for destinationID: String) -> Bool { key(for: destinationID) != nil }

    public func setKey(_ key: String?, for destinationID: String) throws {
        var dict = try load()
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty { dict.removeValue(forKey: destinationID) } else { dict[destinationID] = trimmed }
        try store(dict)
    }

    public func removeKeys(except keep: Set<String>, among candidates: [String]) throws {
        var dict = try load()
        for id in candidates where !keep.contains(id) { dict.removeValue(forKey: id) }
        try store(dict)
    }
}

// MARK: - Persisted daemon state

public struct PersistedState: Codable, Sendable {
    public var activeClientId: String?
    /// Set before StartStream is sent and cleared only once OBS confirms it's idle (or has quit).
    /// Persisted so a dropped link or a service restart can't release the on-air lock.
    public var onAir: Bool?
    /// When a start was sent that OBS hasn't confirmed yet.
    public var startingAt: Date?
    /// When the show in progress began, so its record survives a lost link or a restart.
    public var liveSince: Date?
    public var rehearsal: Bool?
    /// The recording now running in OBS was started by Streamy.
    public var recordingHere: Bool?
    public var recordingSince: Date?
    /// About once a minute on air: the last moment the show was known to be running.
    public var lastLive: Date?
    public init(activeClientId: String? = nil) { self.activeClientId = activeClientId }

    public static func load() -> PersistedState {
        guard let data = try? Data(contentsOf: StreamyPaths.stateFile),
              let s = try? JSONDecoder().decode(PersistedState.self, from: data) else { return PersistedState() }
        return s
    }

    public func save() throws {
        try StreamyPaths.ensure()
        try writeFile(try JSONEncoder().encode(self), to: StreamyPaths.stateFile, mode: 0o644)
    }
}

// MARK: - API token (.env)

public enum StreamyEnv {
    public static let tokenKey = "STUDIO_MCP_API_KEY"
    public static let portKey = "STUDIO_MCP_PORT"
    public static let defaultPort: UInt16 = 3848

    public static func read() -> [String: String] {
        guard let text = try? String(contentsOf: StreamyPaths.envFile, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let k = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            var v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if v.count >= 2, v.hasPrefix("\""), v.hasSuffix("\"") { v = String(v.dropFirst().dropLast()) }
            out[k] = v
        }
        return out
    }

    public static var port: UInt16 {
        if let p = ProcessInfo.processInfo.environment[portKey].flatMap(UInt16.init) { return p }
        return read()[portKey].flatMap(UInt16.init) ?? defaultPort
    }

    public static let relayPortKey = "STREAMY_RELAY_PORT"
    public static let defaultRelayPort: UInt16 = 3849
    public static var relayPort: UInt16 {
        if let p = ProcessInfo.processInfo.environment[relayPortKey].flatMap(UInt16.init) { return p }
        return read()[relayPortKey].flatMap(UInt16.init) ?? defaultRelayPort
    }

    /// Returns the token, generating one (32 random bytes) into a 0600 .env on first run.
    public static func loadOrCreateToken() throws -> String {
        if let t = read()[tokenKey], t.count >= 32 { return t }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw StreamyError.storage("Could not generate an API key")
        }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        var lines = (try? String(contentsOf: StreamyPaths.envFile, encoding: .utf8))?
            .split(whereSeparator: \.isNewline).map(String.init)
            .filter { !$0.hasPrefix(tokenKey + "=") } ?? ["# Streamy — keep this file private (0600)."]
        lines.append("\(tokenKey)=\(token)")
        try StreamyPaths.ensure()
        try writeFile(Data((lines.joined(separator: "\n") + "\n").utf8), to: StreamyPaths.envFile, mode: 0o600)
        return token
    }

    public static func existingToken() -> String? {
        guard let t = read()[tokenKey], t.count >= 32 else { return nil }
        return t
    }
}
