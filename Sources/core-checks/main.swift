import Foundation
import StreamyCore

// Checks StreamKeyStore through its public interface. tests/safety_test.py runs this in a temp folder.
guard ProcessInfo.processInfo.environment["STREAMY_HOME"]?.isEmpty == false else {
    fputs("Set STREAMY_HOME to a temp folder first.\n", stderr); exit(2)
}
func check(_ name: String, _ ok: Bool) { print((ok ? "ok   " : "BAD  ") + name) }

let store = StreamKeyStore()
try store.setKey("one", for: "d-1")
try store.setKey("two", for: "d-2")
check("saving one key keeps the others", store.key(for: "d-1") == "one" && store.key(for: "d-2") == "two")
let mode = try FileManager.default.attributesOfItem(atPath: StreamyPaths.streamKeysFile.path)[.posixPermissions] as? Int
check("key file is private (0600)", mode == 0o600)

let damaged = Data("{ not json".utf8)
try damaged.write(to: StreamyPaths.streamKeysFile)
var refused = false
do { try store.setKey("three", for: "d-3") } catch { refused = true }
check("a damaged key file refuses the save", refused)
check("and is left exactly as it was", try Data(contentsOf: StreamyPaths.streamKeysFile) == damaged)

let logos = LogoStore()
let outside = StreamyPaths.root.appendingPathComponent("original.png")
try Data([1]).write(to: outside)
let saved = try logos.save(Data([2]), for: "client-a")
logos.remove(outside.path)
check("removing a logo never touches the original file", FileManager.default.fileExists(atPath: outside.path))
logos.remove(saved)
check("a replaced logo's copy is cleaned up", !FileManager.default.fileExists(atPath: saved))

let moved = try logos.save(Data([4]), for: "client-b")
let stale = "/somewhere/that/moved/logos/" + URL(fileURLWithPath: moved).lastPathComponent
check("a logo is still found after the data folder moves", LogoStore.url(for: stale)?.path == moved)
check("a logo outside any logos folder is used where it is", LogoStore.url(for: outside.path)?.path == outside.path)
