#!/usr/bin/env python3
"""Safety-gate tests. Runs streamy-service against mock-obs in a temp data folder. Nothing is ever streamed.
Usage: python3 tests/safety_test.py [bin-dir]"""
from rig import *

print("-- gates"); r = Rig(); r.connected()
check("401 without token", r.call("GET", "/api/status", auth=False)[0] == 401)
r.switch("a"); check("refused without confirm", r.go("a", False)[0] == 422)
check("refused for wrong client", r.go("b")[0] == 422)
check("nothing started", r.started_on() == [])
check("starts with confirm + matching client", r.go("a")[0] == 200 and bool(r.live()))
check("switch refused while live", r.switch("b")[0] == 409)
check("clean stop returns to standby", r.stop()[0] == 200 and bool(wait(lambda: r.state() == "standby")), r.state())
wait(lambda: "OUTPUT_STOPPED" in open(r.home + "/out.log").read())
check("clean stop shows no error afterwards", r.state() == "standby", r.st()["stream"])
check("switch allowed after stop", r.switch("b")[0] == 200); r.close()

print("-- race: switch lands while start is in preflight"); r = Rig(MOCK_SLOW_MS="900"); r.connected(); r.switch("a")
out = {}; t = threading.Thread(target=lambda: out.update(go=r.go("a"))); t.start(); time.sleep(0.4); sw = r.switch("b"); t.join(); time.sleep(1)
on = r.started_on(); check("starts exactly once, on the right client's server", len(on) == 1 and "//a.invalid" in on[0], (on, sw, out))
check("loaded client matches what was started", not on or r.st()["activeClientId"] == "a", (sw, out, r.st()["activeClientId"])); r.close()

print("-- race: two starts at once"); r = Rig(MOCK_SLOW_MS="600"); r.connected(); r.switch("a"); codes = []
ts = [threading.Thread(target=lambda: codes.append(r.go("a")[0])) for _ in range(2)]
[t.start() for t in ts]; [t.join() for t in ts]
check("only one start reaches OBS", len(r.started_on()) == 1 and sorted(codes)[0] == 200 and sorted(codes)[1] >= 400, (codes, r.started_on())); r.close()

print("-- stop lands while start is still checking"); r = Rig(MOCK_SLOW_MS="900"); r.connected(); r.switch("a")
out = {}; t = threading.Thread(target=lambda: out.update(go=r.go("a"))); t.start(); time.sleep(0.4); s = r.stop(); t.join(); time.sleep(1)
check("stop cancels the start", s[0] == 200 and out["go"][0] >= 400 and r.started_on() == [], (s, out, r.started_on()))
check("and leaves it in standby", r.state() == "standby", r.st()["stream"]); r.close()

print("-- client picked while OBS is closed"); r = Rig(); r.connected(); r.switch("a"); r.kill(r.mock); wait(lambda: not r.st()["obsConnected"])
check("switch allowed while OBS is closed", r.switch("b")[0] == 200); r.start_mock()
check("its destination loads when OBS connects", bool(wait(lambda: r.st()["destinations"][0]["status"] == "ready")), r.st()["destinations"])
check("and nothing starts by itself", r.started_on() == []); r.close()

print("-- stream started inside OBS, to somewhere else"); r = Rig(); r.connected(); r.switch("a"); r.kill(r.svc); r.kill(r.mock)
asked = len(r.logged("SET asked")); r.start_mock(MOCK_STREAMING="1"); r.start_service(); r.live()
check("says it isn't this client's destination", bool(wait(lambda: r.st()["destinations"][0]["status"] == "error")) and r.st()["degraded"], r.st())
check("and leaves OBS's destination alone", asked > 0 and len(r.logged("SET asked")) == asked); r.close()

print("-- OBS takes its time"); slow = Rig(n=1, MOCK_CONNECT_MS="29000"); ending = Rig(n=2, MOCK_STOP_MS="28000")
for x in (slow, ending): x.connected(); x.switch("a"); x.go("a")
ending.live(); ending.stop(); t0 = time.time(); locked = True; held = True
while time.time() - t0 < 26:
    locked &= slow.switch("b")[0] == 409; held &= ending.state() == "stopping"; time.sleep(0.5)
check("slow connect: switching stays locked the whole time", locked and slow.logged("LIVE ") == [], slow.st()["stream"])
check("slow connect: goes live as the right client", bool(slow.live()) and slow.st()["activeClientId"] == "a" and "//a.invalid" in slow.logged("LIVE ")[0], slow.st())
check("slow stop: stays on Ending", held, ending.st()["stream"])
check("slow stop: ends without a false alarm", bool(wait(lambda: ending.state() == "standby")), ending.st()["stream"]); slow.close(); ending.close()

print("-- stop pressed while OBS is still connecting"); r = Rig(MOCK_CONNECT_MS="4000"); r.connected(); r.switch("a"); r.go("a"); s = r.stop()
check("stop is accepted and shows Ending", s[0] == 200 and r.state() == "stopping", (s, r.st()["stream"]))
check("still locked while it waits", r.switch("b")[0] == 409)
check("stream ends as soon as it connects", bool(wait(lambda: r.logged("LIVE ") and r.logged("StopStream"), 8)) and bool(wait(lambda: r.state() == "standby")), r.st()["stream"])
time.sleep(2); check("and stays ended", r.state() == "standby", r.st()["stream"]); r.close()

print("-- OBS can't connect"); r = Rig(MOCK_CONNECT_MS="1500", MOCK_CONNECT_FAILS="1"); r.connected(); r.switch("a"); r.go("a")
check("failed connection is reported", bool(wait(lambda: r.state() == "error")), r.st()["stream"]); check("and unlocks", r.switch("b")[0] == 200); r.close()
r = Rig({"STREAMY_START_GIVE_UP_S": "4"}, MOCK_CONNECT_MS="-1"); r.connected(); r.switch("a"); r.go("a"); time.sleep(2.5)
check("OBS silent: locked at first", r.switch("b")[0] == 409); check("OBS silent: gives up with a reason, then unlocks", bool(wait(lambda: r.state() == "error")) and r.switch("b")[0] == 200, r.st()["stream"]); r.close()
r = Rig({"STREAMY_START_GIVE_UP_S": "3"}, MOCK_CONNECT_MS="9000"); r.connected(); r.switch("a"); r.go("a"); wait(lambda: r.state() == "error"); sw = r.switch("b")
check("live after giving up: shows who is really on air", sw[0] == 200 and bool(r.live()) and r.st()["activeClientId"] == "a" and "wrong-place" not in [p["id"] for p in r.st()["problems"]], (sw, r.st())); r.close()
r = Rig(MOCK_CONNECT_MS="9000"); r.connected(); r.switch("a"); r.go("a"); r.kill(r.svc); r.start_service(); r.connected(); time.sleep(3.5)
check("service restart while connecting: still locked", r.state() == "connecting" and r.switch("b")[0] == 409, r.st()["stream"])
check("then live as the right client", bool(r.live()) and r.st()["activeClientId"] == "a"); r.close()

print("-- two profiles share a destination id"); r = Rig(); r.connected(); r.switch("a")
p = json.load(open(r.home + "/profiles/b.json")); p["destinations"][0]["id"] = "d-a"; json.dump(p, open(r.home + "/profiles/b.json", "w"))
check("refused instead of mixing keys", r.go("a")[0] >= 400 and r.started_on() == [] and "same id" in r.st()["destinations"][0]["detail"], r.st()["destinations"]); r.close()

print("-- web and MCP"); r = Rig(); r.connected(); r.switch("a")
mode = lambda f: stat.S_IMODE(os.stat(r.home + f).st_mode)
check("loose key file is made private", mode("/secrets/stream-keys.json") == 0o600 and mode("/.env") == 0o600)
check("negative Content-Length is refused", " 400 " in r.raw("GET /health HTTP/1.1\r\nHost: localhost\r\nContent-Length: -1\r\n\r\n") and r.svc.poll() is None and r.call("GET", "/health", auth=False)[0] == 200)
check("another site's Host is refused", " 403 " in r.raw("GET /health HTTP/1.1\r\nHost: evil.example\r\n\r\n"))
check("Tailscale Host works", " 200 " in r.raw("GET /health HTTP/1.1\r\nHost: studio.tail1234.ts.net:8448\r\n\r\n"))
check("another site's Origin is refused", " 403 " in r.raw("GET /health HTTP/1.1\r\nHost: localhost\r\nOrigin: https://evil.example\r\n\r\n"))
pub, full = r.call("GET", "/health", auth=False)[1], r.call("GET", "/health")[1]
check("health hides studio details without the key", sorted(pub) == ["ok", "version"] and full.get("activeClientId") == "a", (pub, full))
check("MCP needs the token", r.call("POST", "/mcp", {}, auth=False)[0] == 401)
tools = r.call("POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/list"})[1]["result"]["tools"]
check("MCP lists the six tools", sorted(x["name"] for x in tools) == ["get_status", "list_clients", "preflight", "start_stream", "stop_stream", "switch_client"])
check("MCP start needs a real true and the right client", all(r.mcp("start_stream", **a).get("isError") for a in ({"client_id": "a"}, {"client_id": "a", "confirm": 1}, {"client_id": "a", "confirm": "true"}, {"client_id": "b", "confirm": True})) and r.started_on() == [])
said = json.dumps([r.st(), r.call("GET", "/api/clients")[1], r.call("GET", "/api/preflight")[1], r.mcp("get_status"), r.mcp("list_clients"), r.mcp("preflight")])
check("no key, server address or token in any answer", not any(x in said for x in [*KEYS.values(), "rtmp:", ".invalid", open(r.home + "/.env").read().split("STUDIO_MCP_API_KEY=")[1].strip()]))
check("MCP start works when confirmed", not r.mcp("start_stream", client_id="a", confirm=True).get("isError") and bool(r.live()))
check("stop needs confirm too", r.call("POST", "/api/stop-stream", {})[0] == 422 and all(r.mcp("stop_stream", **a).get("isError") for a in ({}, {"confirm": 1})) and r.state() == "live")
check("MCP stop works when confirmed", not r.mcp("stop_stream", confirm=True).get("isError") and bool(wait(lambda: r.state() == "standby"))); r.close()

print("-- OBS quits mid-show"); r = Rig(); r.connected(); r.switch("a"); r.go("a"); r.live()
r.svcenv = {"STREAMY_FAKE_OBS_RUNNING": "0"}; r.kill(r.svc); r.kill(r.mock); r.start_service()
check("lock releases once OBS itself has quit", bool(wait(lambda: not r.st()["onAirUnverified"])) and r.switch("b")[0] == 200, r.st()); r.close()

print("-- OBS ignores a stop, then the stream dies later"); r = Rig(MOCK_IGNORE_STOP="1", MOCK_DIE_AFTER_MS="26000"); r.connected(); r.switch("a"); r.go("a"); r.live(); r.stop()
check("goes back to live when the stop didn't work", bool(wait(lambda: r.state() == "stopping", 3)) and bool(wait(lambda: r.state() == "live", 23)), r.state())
check("the later end is reported, not hidden", bool(wait(lambda: r.state() == "error", 10)), r.st()["stream"]); r.close()

print("-- stream key file and logos"); h = tempfile.mkdtemp(prefix="streamy-test-")
p = subprocess.run([f"{BIN}/core-checks"], env={**os.environ, "STREAMY_HOME": h}, capture_output=True, text=True)
for line in p.stdout.splitlines(): check(line[5:], line.startswith("ok"), line)
check("key file checks ran", p.returncode == 0 and p.stdout.count("\n") == 8, p.stderr); shutil.rmtree(h)

print("-- OBS link drops mid-show"); r = Rig(); r.connected(); r.switch("a"); r.go("a"); r.live(); r.kill(r.mock)
wait(lambda: not r.st()["obsConnected"]); check("switch still refused while link is down", r.switch("b")[0] == 409, r.st()["activeClientId"])
check("status flags that it may still be live", r.st().get("onAirUnverified") is True)
r.start_mock(MOCK_STREAMING="1"); check("back to live after reconnect", bool(r.live()), r.st()["stream"])
check("still client A", r.st()["activeClientId"] == "a")
r.kill(r.svc); r.kill(r.mock); r.start_service()
check("status still flagged after service restart", r.st().get("onAirUnverified") is True)
check("switch refused after service restart mid-show", r.switch("b")[0] == 409, "lock lost on restart")
r.start_mock(); wait(lambda: r.st()["obsConnected"])
check("show that died off-link is reported", bool(wait(lambda: r.state() == "error")), r.st()["stream"])
check("unlocks once OBS confirms it's idle", r.switch("b")[0] == 200); r.close()

print("-- 9:16-only client without Aitum Vertical"); r = Rig(); r.connected(); r.switch("v")
check("16:9 program is never sent to a 9:16 destination", r.go("v")[0] >= 400 and r.started_on() == [], r.started_on()); r.close()

print("-- start fails / stream ends by itself"); r = Rig(MOCK_DIE_AFTER_MS="1500"); r.connected(); r.switch("a"); r.go("a"); r.live()
check("stream that ends by itself shows an error", bool(wait(lambda: r.state() == "error")), r.st()["stream"])
check("can switch again afterwards", r.switch("b")[0] == 200); r.close()
print("-- ATEM through the UltraStudio")
card = tempfile.mktemp(prefix="streamy-card-")
def feed(v): open(card, "w").write(v)
def atem(r): return r.st()["atem"]
def settles(r, signal, text=""): return bool(wait(lambda: atem(r)["signal"] is signal and text in (atem(r).get("detail") or ""), 6))
def refused(r): return r.go("a")[0] >= 400 and r.started_on() == []
ULTRA = {"STREAMY_FAKE_ATEM": "0", "STREAMY_FAKE_ULTRASTUDIO": card}

feed("none"); r = Rig(ULTRA, MOCK_INPUTS="ultrastudio"); r.connected(); r.switch("a")
check("no input: light is off and says why", settles(r, False, "No video coming into UltraStudio HD Mini"), atem(r))
check("no input: Go Live refused", refused(r), r.started_on())
feed("unknown"); check("driver can't answer: counts as no signal", settles(r, False, "Couldn't read the input") and refused(r), atem(r))
feed("locked"); check("video arrives: light turns on by itself", settles(r, True) and atem(r)["connection"] == "UltraStudio HD Mini", atem(r))
check("video arrives: Go Live works", r.go("a")[0] == 200 and bool(r.live()))
feed("none"); check("cable pulled mid-show: light goes off, stream keeps going", settles(r, False, "No video") and r.state() == "live", r.st())
r.close()

feed("locked"); r = Rig(ULTRA, MOCK_INPUTS="ultrastudio", MOCK_OUT_OF_PROGRAM="1"); r.connected(); r.switch("a")
check("source not in the program scene: refused", settles(r, False, "isn't in the program scene") and refused(r), atem(r)); r.close()
r = Rig(ULTRA, MOCK_INPUTS="ultrastudio", MOCK_CARD="Some Other Card"); r.connected(); r.switch("a")
check("source set to a different card: refused", settles(r, False, "isn't connected") and refused(r), atem(r)); r.close()
r = Rig(ULTRA, MOCK_INPUTS="none"); r.connected(); r.switch("a")
check("video but no OBS source: refused", settles(r, False, "No OBS source") and refused(r), atem(r)); r.close()

print("-- both cable paths set up in OBS")
r = Rig(ULTRA, MOCK_INPUTS="both"); r.connected()
check("UltraStudio used when USB is unplugged", settles(r, True) and atem(r)["connection"] == "UltraStudio HD Mini", atem(r)); r.close()
feed("none"); r = Rig({**ULTRA, "STREAMY_FAKE_ATEM": "1"}, MOCK_INPUTS="both"); r.connected()
check("USB used when the UltraStudio has no input", settles(r, True) and atem(r)["connection"] == "USB", atem(r)); r.close()
r = Rig({"STREAMY_FAKE_ATEM": "0"}); r.connected(); r.switch("a")
check("USB unplugged: refused", settles(r, False, "isn't connected over USB") and refused(r), atem(r)); r.close()
os.remove(card)
print("-- sound")
audio = tempfile.mktemp(prefix="streamy-audio-"); open(audio, "w").write("on")
r = Rig(MOCK_AUDIO_FILE=audio); r.connected(); r.switch("a")
tel = lambda: r.st()["telemetry"]
pre = lambda: {c["id"]: c for c in r.call("POST", "/api/preflight")[1]["checks"]}.get("audio", {})
check("sound level reported", wait(lambda: -13 < tel().get("audioPeakDb", 0) < -11) and "audioSilentSeconds" not in tel(), tel())
check("preflight passes sound", pre().get("result") == "pass", pre())
r.go("a"); r.live(); open(audio, "w").write("silent")
check("silence on air becomes a warning", wait(lambda: any("No sound" in x for x in r.st()["degradedReasons"]), 16), r.st()["degradedReasons"])
check("silence never ends the stream", r.state() == "live")
check("preflight warns about silence", pre().get("result") == "warn", pre())
open(audio, "w").write("on")
check("warning clears when sound returns", wait(lambda: not any("No sound" in x for x in r.st()["degradedReasons"])), r.st()["degradedReasons"])
r.stop(); show = wait(lambda: r.st().get("lastShow")) or {}
check("show summary after a stop", show.get("clientName") == "Client A" and show.get("silentSeconds", 0) >= 8 and show.get("endedUnexpectedly") is False and show.get("totalFrames", 0) > 0, show)
r.close(); os.remove(audio)
r = Rig(MOCK_AUDIO="silent"); r.connected(); r.switch("a")
check("a silent room doesn't block Go Live", wait(lambda: tel().get("audioSilentSeconds", 0) > 1) and r.go("a")[0] == 200, tel()); r.close()
r = Rig(MOCK_AUDIO="none"); r.connected(); r.switch("a"); time.sleep(1.5)
check("no levels from OBS: reported as unknown, not silent", "audioPeakDb" not in tel() and "audioSilentSeconds" not in tel() and pre().get("result") == "warn", tel()); r.close()
r = Rig(MOCK_DIE_AFTER_MS="2500"); r.connected(); r.switch("a"); r.go("a"); r.live()
show = wait(lambda: r.st().get("lastShow")) or {}
check("show summary marks an unexpected end", show.get("endedUnexpectedly") is True, show); r.close()
print(f"\n{sum(results)}/{len(results)} passed"); sys.exit(0 if all(results) else 1)
