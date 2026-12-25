import Foundation
import StreamyCore

// Streamy's relay: OBS streams here once, and this sends the same video to every platform the loaded client has.
// It's a process of its own so that restarting Streamy's service can't interrupt a show.

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)
let iso = ISO8601DateFormatter()
let log: (String) -> Void = { print("\(iso.string(from: Date())) \($0)") }

do {
    let relay = try Relay(port: StreamyEnv.relayPort, log: log)
    relay.start { error in
        if let error { log("Can't listen on port \(StreamyEnv.relayPort): \(error)"); exit(1) }
        log("Streamy relay \(StreamyInfo.version) ready on port \(StreamyEnv.relayPort)")
    }
    withExtendedLifetime(relay) { dispatchMain() }
} catch { log("Can't start the relay: \(error)"); exit(1) }
