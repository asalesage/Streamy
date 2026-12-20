import Foundation
import Network
import StreamyCore

// Test double for OBS WebSocket v5. Never streams anywhere: StartStream only flips a flag.
// Usage: mock-obs [port] [password]

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let port = UInt16(args.count > 1 ? args[1] : "4466") ?? 4466
let password = args.count > 2 ? args[2] : "mockpass"
let salt = "c2FsdHNhbHQ="
let challenge = "Y2hhbGxlbmdl"

final class MockState: @unchecked Sendable {
    let lock = NSLock()
    var streaming = false
    var connecting = false
    var reconnecting = false
    var startedAt: Date?
    var bytes = 0.0
    var frames = 0
    var skipped = 0
    var recording = false
    var recordingSince = Date()
    var didReset = false
    var rendered = 0
    var pausedMs: Int?
    var presses = 0
    var exits = 0
    var recordRestarts = 0
    var scene = "Program"
    var shown = ""
    var lagged = 0
    var service: [String: Any] = ["server": "", "key": ""]
    var connections: [NWConnection] = []
}
let state = MockState()
let env = ProcessInfo.processInfo.environment
/// Test hooks: start already streaming (simulates the link dropping while OBS keeps going), and slow ATEM checks.
if env["MOCK_RECORDING"] == "1" { state.recording = true }
if env["MOCK_STREAMING"] == "1" { state.streaming = true; state.startedAt = Date().addingTimeInterval(-60) }
/// MOCK_CTL names a JSON file read on every request, so a test can break things while running:
/// hang, atemOut, reconnecting, overload (true/false), bytes (per poll), frameReset (true once), diskGB, recordFails,
/// recordSilent (records but never answers), recordPaused, recordedMs (added), statusDelayMs, scene, renamed (the old name is gone and OBS doesn't say), presses (count of Start Streaming presses in OBS), pressFails, pressMs,
/// exits (OBS says it's quitting), recordRestarts (someone stops the recording and starts another).
func ctl() -> [String: Any] {
    guard let f = env["MOCK_CTL"], let d = FileManager.default.contents(atPath: f) else { return [:] }
    return (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
}
let slowMs = Int(env["MOCK_SLOW_MS"] ?? "0") ?? 0

func send(_ conn: NWConnection, _ obj: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
    let meta = NWProtocolWebSocket.Metadata(opcode: .text)
    let ctx = NWConnection.ContentContext(identifier: "msg", metadata: [meta])
    conn.send(content: data, contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in })
}

func broadcast(_ type: String, _ data: [String: Any]) {
    let conns = state.lock.withLock { state.connections }
    for c in conns { send(c, ["op": 5, "d": ["eventType": type, "eventIntent": 64, "eventData": data]]) }
}

/// A real photo to send as the preview, for measuring what the app costs.
let picture = env["MOCK_PICTURE"].flatMap { FileManager.default.contents(atPath: $0)?.base64EncodedString() }

func scene(_ c: [String: Any]) -> String { c["scene"] as? String ?? "Program" }

func respond(_ type: String, _ data: [String: Any]) -> (Bool, Int, [String: Any]) {
    state.lock.lock(); defer { state.lock.unlock() }
    let c = ctl()
    switch type {
    case "GetRecordStatus":
        if let n = c["recordRestarts"] as? Int, n > state.recordRestarts { state.recordRestarts = n; state.recordingSince = Date() }
        // Like OBS, time spent paused isn't counted.
        let ms = Int(Date().timeIntervalSince(state.recordingSince) * 1000), paused = c["recordPaused"] as? Bool == true
        if paused { let held = state.pausedMs ?? ms; state.pausedMs = held; state.recordingSince = Date().addingTimeInterval(-Double(held) / 1000) } else { state.pausedMs = nil }
        return (true, 100, ["outputActive": state.recording, "outputPaused": paused, "outputDuration": (state.pausedMs ?? ms) + (c["recordedMs"] as? Int ?? 0), "outputBytes": 0])
    case "StartRecord":
        if c["recordFails"] as? Bool == true || state.recording { return (false, 500, ["comment": "mock can't record"]) }
        state.recording = true; state.recordingSince = Date(); print("StartRecord (mock)")
        return (true, 100, [:])
    case "StopRecord":
        if !state.recording { return (false, 501, ["comment": "not recording"]) }
        state.recording = false; print("StopRecord (mock)")
        return (true, 100, ["outputPath": "/tmp/mock/2026-01-01 10-00-00.mkv"])
    case "GetStreamStatus":
        if scene(c) != state.scene {
            state.scene = scene(c); let name = state.scene
            if c["renamed"] as? Bool != true { DispatchQueue.global().async { broadcast("CurrentProgramSceneChanged", ["sceneName": name]) } }
        }
        if let n = c["exits"] as? Int, n > state.exits { state.exits = n; DispatchQueue.global().async { broadcast("ExitStarted", [:]) } }
        // Someone presses Start Streaming in OBS itself.
        if let n = c["presses"] as? Int, n > state.presses {
            state.presses = n; state.connecting = false
            let ok = c["pressFails"] as? Bool != true
            DispatchQueue.global().async { broadcast("StreamStateChanged", ["outputActive": false, "outputState": "OBS_WEBSOCKET_OUTPUT_STARTING"]) }
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(c["pressMs"] as? Int ?? 400)) {
                state.lock.withLock { state.streaming = ok; state.startedAt = ok ? Date() : nil }
                print("PRESS over")
                broadcast("StreamStateChanged", ["outputActive": ok, "outputState": ok ? "OBS_WEBSOCKET_OUTPUT_STARTED" : "OBS_WEBSOCKET_OUTPUT_STOPPED"])
            }
        }
        if state.streaming {
            if c["frameReset"] as? Bool == true, !state.didReset { state.didReset = true; state.frames = 0; state.skipped = 0; state.bytes = 0 }
            state.bytes += (c["bytes"] as? Double) ?? (c["bytes"] as? Int).map(Double.init) ?? 750_000 // ~6 Mbps per 1 s poll
            state.frames += 30
            if ProcessInfo.processInfo.environment["MOCK_DROP"] == "1" { state.skipped += 3 }
        }
        let ms = state.startedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
        return (true, 100, ["outputActive": state.streaming, "outputReconnecting": c["reconnecting"] as? Bool ?? state.reconnecting,
                            "outputDuration": ms, "outputBytes": Int(state.bytes), "outputSkippedFrames": state.skipped,
                            "outputTotalFrames": state.frames, "outputCongestion": 0.0, "outputTimecode": "00:00:00.000"])
    case "GetStats":
        state.rendered += 30
        if c["overload"] as? Bool == true { state.lagged += 5 }
        return (true, 100, ["activeFps": 30.0, "renderSkippedFrames": 0, "renderTotalFrames": state.rendered, "outputSkippedFrames": state.lagged,
                            "outputTotalFrames": state.rendered, "availableDiskSpace": (c["diskGB"] as? Double ?? 500) * 1000])
    case "GetInputList":
        // MOCK_INPUTS: usb (default), ultrastudio, both or none.
        let kinds = env["MOCK_INPUTS"] ?? "usb"
        var inputs = [["inputName": "Mic", "inputKind": "coreaudio_input_capture"]]
        if kinds == "usb" || kinds == "both" { inputs.append(["inputName": "ATEM Program", "inputKind": "macos-avcapture"]) }
        if kinds == "ultrastudio" || kinds == "both" { inputs.append(["inputName": "Program In", "inputKind": "decklink-input"]) }
        return (true, 100, ["inputs": inputs])
    case "GetInputSettings" where data["inputName"] as? String == "Program In":
        return (true, 100, ["inputKind": "decklink-input", "inputSettings": ["device_name": env["MOCK_CARD"] ?? "UltraStudio HD Mini", "device_hash": "1_UltraStudio HD Mini"]])
    case "GetInputSettings":
        return (true, 100, ["inputKind": "macos-avcapture", "inputSettings": ["device_name": "Blackmagic Design ATEM Mini Extreme ISO"]])
    case "GetSourceActive":
        return (true, 100, ["videoActive": env["MOCK_OUT_OF_PROGRAM"] != "1" && c["atemOut"] as? Bool != true, "videoShowing": true])
    case "GetStreamServiceSettings":
        return (true, 100, ["streamServiceType": "rtmp_custom", "streamServiceSettings": state.service])
    case "SetStreamServiceSettings":
        print("SET asked")
        if state.streaming { return (false, 500, ["comment": "Cannot change while streaming"]) }
        state.service = data["streamServiceSettings"] as? [String: Any] ?? [:]
        print("SetStreamServiceSettings server=\(state.service["server"] ?? "") key=<redacted> ends=\((state.service["key"] as? String ?? "").suffix(1))")
        return (true, 100, [:])
    case "StartStream":
        if state.streaming || state.connecting { return (false, 500, ["comment": "already active"]) }
        print("StartStream (mock — nothing is sent anywhere)")
        DispatchQueue.global().async { broadcast("StreamStateChanged", ["outputActive": false, "outputState": "OBS_WEBSOCKET_OUTPUT_STARTING"]) }
        let server = state.service["server"] as? String ?? "" // Where it's going is settled now, whatever is loaded later.
        // Like OBS on a slow connection: says yes, answers "not active" until connected. Negative never connects and never says so.
        if let ms = Int(env["MOCK_CONNECT_MS"] ?? "") {
            state.connecting = ms >= 0
            if ms >= 0 {
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(ms)) {
                    let ok = env["MOCK_CONNECT_FAILS"] != "1"
                    state.lock.withLock { state.connecting = false; state.streaming = ok; state.startedAt = ok ? Date() : nil }
                    if ok { print("LIVE server=\(server)") }
                    broadcast("StreamStateChanged", ["outputActive": ok, "outputState": ok ? "OBS_WEBSOCKET_OUTPUT_STARTED" : "OBS_WEBSOCKET_OUTPUT_STOPPED"])
                }
            }
            return (true, 100, [:])
        }
        state.streaming = true; state.startedAt = Date(); state.bytes = 0; state.frames = 0; state.skipped = 0
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            broadcast("StreamStateChanged", ["outputActive": true, "outputState": "OBS_WEBSOCKET_OUTPUT_STARTED"])
        }
        if let die = Int(env["MOCK_DIE_AFTER_MS"] ?? "") {
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(die)) {
                state.lock.withLock { state.streaming = false; state.startedAt = nil }
                broadcast("StreamStateChanged", ["outputActive": false, "outputState": "OBS_WEBSOCKET_OUTPUT_STOPPED"])
            }
        }
        return (true, 100, [:])
    case "StopStream":
        if !state.streaming { return (false, 501, ["comment": "not active"]) }
        if env["MOCK_IGNORE_STOP"] == "1" { return (true, 100, [:]) }
        if let ms = Int(env["MOCK_STOP_MS"] ?? "") {
            DispatchQueue.global().async { broadcast("StreamStateChanged", ["outputActive": true, "outputState": "OBS_WEBSOCKET_OUTPUT_STOPPING"]) }
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(ms)) {
                state.lock.withLock { state.streaming = false; state.startedAt = nil }
                broadcast("StreamStateChanged", ["outputActive": false, "outputState": "OBS_WEBSOCKET_OUTPUT_STOPPED"])
            }
            return (true, 100, [:])
        }
        state.streaming = false; state.startedAt = nil
        print("StopStream (mock)")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            broadcast("StreamStateChanged", ["outputActive": false, "outputState": "OBS_WEBSOCKET_OUTPUT_STOPPED"])
        }
        return (true, 100, [:])
    case "GetCurrentProgramScene":
        return (true, 100, ["sceneName": scene(c), "currentProgramSceneName": scene(c)])
    case "GetSourceScreenshot":
        let asked = data["sourceName"] as? String ?? ""
        if c["renamed"] as? Bool == true, asked != scene(c) { return (false, 600, ["comment": "no such source"]) }
        if asked != state.shown || env["MOCK_SHOTS"] == "1" { state.shown = asked; print("SHOT \(asked)") }
        // 1x1 grey JPEG
        let jpg = "/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP//////////////////////////////////////////////////////////////////////////////////////wgALCAABAAEBAREA/8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPxA="
        return (true, 100, ["imageData": "data:image/jpg;base64,\(picture ?? jpg)"])
    default:
        return (false, 204, ["comment": "Unknown request type"])
    }
}

func handle(_ conn: NWConnection, _ text: String) {
    guard let data = text.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let op = obj["op"] as? Int else { return }
    let d = obj["d"] as? [String: Any] ?? [:]
    switch op {
    case 1:
        let expected = OBSClient.authString(password: password, salt: salt, challenge: challenge)
        if (d["authentication"] as? String) != expected {
            print("auth failed"); conn.cancel(); return
        }
        state.lock.withLock { state.connections.append(conn) }
        send(conn, ["op": 2, "d": ["negotiatedRpcVersion": 1]])
    case 6:
        let type = d["requestType"] as? String ?? ""
        if ctl()["hang"] as? Bool == true { return }
        if type == "GetSourceActive", slowMs > 0, d["_delayed"] == nil {
            var again = d; again["_delayed"] = true
            let text = String(data: (try? JSONSerialization.data(withJSONObject: ["op": 6, "d": again])) ?? Data(), encoding: .utf8) ?? ""
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(slowMs)) { handle(conn, text) }
            return
        }
        if type == "StartStream" { print("START server=\(state.lock.withLock { state.service["server"] as? String ?? "" })") }
        let (ok, code, resp) = respond(type, d["requestData"] as? [String: Any] ?? [:])
        var out: [String: Any] = ["requestType": type, "requestId": d["requestId"] ?? "",
                                  "requestStatus": ["result": ok, "code": code, "comment": ok ? NSNull() : (resp["comment"] ?? NSNull())]]
        if ok { out["responseData"] = resp }
        // The answer is true when it's made and late when it arrives.
        if type == "GetStreamStatus", let ms = ctl()["statusDelayMs"] as? Int {
            let text = out
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(ms)) { send(conn, ["op": 7, "d": text]) }
            return
        }
        if type == "StartRecord", ctl()["recordSilent"] as? Bool == true { return }
        send(conn, ["op": 7, "d": out])
    default: break
    }
}

func receive(_ conn: NWConnection) {
    conn.receiveMessage { data, _, _, error in
        if let data, let text = String(data: data, encoding: .utf8) { handle(conn, text) }
        if error == nil { receive(conn) } else {
            state.lock.withLock { state.connections.removeAll { $0 === conn } }
        }
    }
}

let ws = NWProtocolWebSocket.Options()
ws.autoReplyPing = true
let params = NWParameters.tcp
params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
let listener = try NWListener(using: params)
listener.newConnectionHandler = { conn in
    conn.stateUpdateHandler = { st in
        if case .ready = st {
            send(conn, ["op": 0, "d": ["obsWebSocketVersion": "5.5.0-mock", "rpcVersion": 1,
                                        "authentication": ["challenge": challenge, "salt": salt]]])
        }
    }
    conn.start(queue: .global())
    receive(conn)
}
// Audio meters, as OBS sends them. MOCK_AUDIO: on (default), silent or none. A file named by MOCK_AUDIO_FILE overrides it while running.
let meters = DispatchSource.makeTimerSource(queue: .global())
meters.schedule(deadline: .now() + 0.1, repeating: 0.1)
meters.setEventHandler {
    var mode = env["MOCK_AUDIO"] ?? "on"
    if let f = env["MOCK_AUDIO_FILE"], let s = try? String(contentsOfFile: f, encoding: .utf8) { mode = s.trimmingCharacters(in: .whitespacesAndNewlines) }
    guard mode != "none" else { return }
    let level = mode == "silent" ? 0.0 : 0.25
    broadcast("InputVolumeMeters", ["inputs": [["inputName": "Mic/Aux", "inputLevelsMul": [[level * 0.6, level, level], [level * 0.6, level, level]]]]])
}
meters.resume()
listener.stateUpdateHandler = { if case .ready = $0 { print("mock-obs listening on ws://127.0.0.1:\(port)") } }
listener.start(queue: .global())
dispatchMain()
