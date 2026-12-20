#!/usr/bin/env python3
"""What happens when things go wrong on air, plus recording and rehearsals. Same fake OBS as safety_test.py; nothing is ever streamed.
Usage: python3 tests/trouble_test.py [bin-dir]"""
import urllib.request, urllib.error, os
os.environ.setdefault("RIG_PORT", "3879"); os.environ.setdefault("RIG_OBS", "4486")
from rig import *

ctlfile = tempfile.mktemp(prefix="streamy-ctl-")
def ctl(**v):
    open(ctlfile + ".new", "w").write(json.dumps(v)); os.replace(ctlfile + ".new", ctlfile)
def rig(svc={}, **mock): ctl(); return Rig(svc, MOCK_CTL=ctlfile, **mock)
def ids(r): return [p["id"] for p in r.st()["problems"]]
def problem(r, i): return next((p for p in r.st()["problems"] if p["id"] == i), None)
def edit(r, client, keys={}, **fields):
    f = f"{r.home}/profiles/{client}.json"; p = json.load(open(f)); p.update(fields); json.dump(p, open(f, "w"))
    if keys: json.dump({**KEYS, **keys}, open(r.home + "/secrets/stream-keys.json", "w"))
def ready(r, **fields):
    r.connected(); edit(r, "a", **fields) if fields else None; assert r.switch("a")[0] == 200
def live(r): assert r.go("a")[0] == 200; assert r.live()

print("-- OBS crashes mid-show"); r = rig({"STREAMY_FAKE_OBS_RUNNING": "pid:0"})
r.kill(r.svc); r.svcenv["STREAMY_FAKE_OBS_RUNNING"] = f"pid:{r.mock.pid}"; r.start_service()
ready(r); live(r); wait(lambda: r.st()["telemetry"].get("totalFrames", 0) > 240, 20)
r.kill(r.mock)
check("crash is shown as an ended show, not standby", bool(wait(lambda: r.state() == "error")), r.st()["stream"])
check("and says OBS quit", "OBS quit during the show" in (r.st()["stream"].get("reason") or ""), r.st()["stream"])
show = r.st().get("lastShow") or {}
check("the crashed show is written up", show.get("clientName") == "Client A" and show.get("endedUnexpectedly") is True and show.get("totalFrames", 0) > 60, show)
r.start_mock(MOCK_CTL=ctlfile); r.connected(); time.sleep(2.5)
check("the message is still there after OBS reopens", r.state() == "error", r.st()["stream"])
first = show.get("totalFrames", 0); live(r); wait(lambda: r.st()["telemetry"].get("totalFrames", 0) > 0); r.stop(); show = wait(lambda: (lambda s: s if s and s["endedUnexpectedly"] is False else None)(r.st().get("lastShow"))) or {}
check("nothing from the crashed show counts in the next", 0 < show.get("totalFrames", 9e9) < first, (first, show)); r.close()

print("-- a show that outlives the service"); r = rig(); ready(r); live(r); time.sleep(3)
r.kill(r.svc); r.start_service(); r.live(); time.sleep(2); r.stop(); show = wait(lambda: r.st().get("lastShow")) or {}
t = lambda s: time.mktime(time.strptime(s.split(".")[0].rstrip("Z"), "%Y-%m-%dT%H:%M:%S"))
check("its length counts from the real start", show and "liveSince" not in open(r.home + "/state.json").read() and t(show["endedAt"]) - t(show["startedAt"]) >= 5, show); r.close()

print("-- ATEM lost on air"); r = rig(); ready(r); live(r); ctl(atemOut=True)
check("named as the problem, with what to check", bool(wait(lambda: problem(r, "atem"))) and len(problem(r, "atem")["hint"]) > 10, r.st()["problems"])
check("stream keeps going", r.state() == "live"); ctl()
check("clears when it comes back", bool(wait(lambda: "atem" not in ids(r)))); r.close()

print("-- OBS freezes on air"); r = rig(); ready(r); live(r); wait(lambda: r.st()["telemetry"].get("bitrateKbps")); ctl(hang=True)
check("says OBS isn't answering", bool(wait(lambda: problem(r, "obs-hung"), 20)), r.st()["problems"])
check("it's the first problem", ids(r)[:1] == ["obs-hung"], ids(r))
check("old numbers are taken away", "bitrateKbps" not in r.st()["telemetry"], r.st()["telemetry"])
check("still locked to the client", r.switch("b")[0] == 409); ctl()
check("recovers by itself", bool(wait(lambda: r.state() == "live" and "obs-hung" not in ids(r), 20)), r.st()["problems"]); r.close()

print("-- Mac can't keep up"); r = rig(); ready(r); live(r); ctl(overload=True)
check("overload is named", bool(wait(lambda: problem(r, "overload"), 15)), r.st()["problems"]); ctl()
check("and clears", bool(wait(lambda: "overload" not in ids(r), 20)), r.st()["problems"]); r.close()

print("-- worst first, and the network"); r = rig(); ready(r); live(r); ctl(reconnecting=True, overload=True, atemOut=True)
wait(lambda: len(ids(r)) >= 3, 15); check("ordered by how much viewers lose", ids(r) == ["reconnecting", "atem", "overload"], ids(r))
check("text list matches for older buttons", r.st()["degradedReasons"] == [p["text"] for p in r.st()["problems"]]); r.close()

print("-- dropped frames across a reconnect"); r = rig(); ready(r); live(r); n = wait(lambda: (lambda v: v if v > 90 else 0)(r.st()["telemetry"].get("totalFrames", 0)))
ctl(frameReset=True); time.sleep(3); m = r.st()["telemetry"].get("totalFrames", 0)
check("the count carries on when OBS starts again from zero", m > n, (n, m)); r.close()

print("-- recording"); r = rig(); ready(r, recordShows=True)
rec = lambda: r.st().get("recording") or {}
wait(lambda: rec().get("freeGB")); check("free space is reported", rec().get("freeGB") == 500 and rec().get("wanted") is True and rec().get("active") is False, rec())
live(r); check("starts with the show", bool(wait(lambda: rec().get("active") and rec().get("startedHere"))), rec())
check("no warning while recording", "recording" not in ids(r))
r.stop(); check("stops with the show", bool(wait(lambda: r.logged("StopRecord"))) and bool(wait(lambda: not rec().get("active"))), rec())
check("summary names the file", bool(wait(lambda: (r.st().get("lastShow") or {}).get("recording", "").endswith(".mkv"))), r.st().get("lastShow"))
check("only one recording was started", len(r.logged("StartRecord")) == 1); r.close()

r = rig(); ready(r, recordShows=True); ctl(recordFails=True); live(r)
check("a recording that won't start is a warning", bool(wait(lambda: problem(r, "recording"), 15)), r.st()["problems"])
check("and never stops the stream", r.state() == "live")
r.stop(); wait(lambda: r.state() == "standby"); check("show still ends cleanly", r.state() == "standby"); r.close()

r = rig(); ready(r); live(r); time.sleep(3)
check("client that doesn't ask isn't recorded", not r.logged("StartRecord") and "recording" not in ids(r)); r.close()

r = rig(MOCK_DIE_AFTER_MS="5000"); ready(r, recordShows=True); live(r); wait(lambda: rec().get("active")); wait(lambda: r.state() == "error"); time.sleep(2)
check("stream dies: the recording keeps going", rec().get("active") is True and not r.logged("StopRecord"), rec())
check("stopping it needs confirm", r.call("POST", "/api/stop-recording", {})[0] == 422 and not r.logged("StopRecord"))
check("then it can be stopped", r.call("POST", "/api/stop-recording", {"confirm": True})[0] == 200 and bool(r.logged("StopRecord")), rec())
check("a recording Streamy didn't start is refused", r.call("POST", "/api/stop-recording", {"confirm": True})[0] == 422); r.close()

r = rig(MOCK_RECORDING="1"); ready(r, recordShows=True); wait(lambda: rec().get("active")); live(r); time.sleep(3); r.stop(); wait(lambda: r.state() == "standby"); time.sleep(1)
check("someone else's recording is left alone", not r.logged("StartRecord") and not r.logged("StopRecord") and rec().get("active") is True, rec())
check("and can't be stopped from here", r.call("POST", "/api/stop-recording", {"confirm": True})[0] == 422); r.close()

r = rig(); ctl(diskGB=5.0); ready(r, recordShows=True)
pre = lambda: {c["id"]: c for c in r.call("POST", "/api/preflight")[1]["checks"]}
wait(lambda: rec().get("freeGB") == 5); check("nearly full disk warns before the show", pre()["recording"]["result"] == "warn", pre()["recording"])
live(r); check("and on air", bool(wait(lambda: problem(r, "disk"), 15)), r.st()["problems"]); r.close()

r = rig(); ready(r, recordShows=True); live(r); wait(lambda: rec().get("active"))
state = json.load(open(r.home + "/state.json")); r.kill(r.svc); state["recordingSince"] -= 3600; json.dump(state, open(r.home + "/state.json", "w")); r.start_service(); r.live()
check("a younger recording found after a restart isn't ours", bool(wait(lambda: rec().get("active") and not rec().get("startedHere"))) and r.st()["activeClientId"] == "a", r.st())
r.stop(); wait(lambda: r.state() == "standby"); time.sleep(1); check("so it's left running", not r.logged("StopRecord") and rec().get("active") is True, rec()); r.close()

# OBS doesn't count paused time, so a recording that was paused looks younger than it is.
r = rig(); ready(r, recordShows=True); live(r); wait(lambda: rec().get("startedHere")); ctl(recordPaused=True)
check("a paused recording is a warning", bool(wait(lambda: (problem(r, "recording") or {}).get("text") == "Recording is paused")), r.st()["problems"]); time.sleep(36); ctl()
check("and clears", bool(wait(lambda: "recording" not in ids(r))), r.st()["problems"]); time.sleep(2); r.kill(r.svc); r.start_service(); r.live(); wait(lambda: rec().get("active")); time.sleep(2)
check("it's still ours after a pause and a restart", rec().get("startedHere") is True, rec()); r.stop(); check("so it stops with the show", bool(wait(lambda: r.logged("StopRecord"))), rec()); r.close()

r = rig(); ready(r, recordShows=True); ctl(recordSilent=True); live(r)
check("a recording OBS never confirmed is still found to be ours", bool(wait(lambda: rec().get("startedHere") and "recording" not in ids(r), 25)), (rec(), ids(r)))
r.stop(); check("and stops with the show", bool(wait(lambda: r.logged("StopRecord"))), rec()); r.close()

r = rig(); ready(r, recordShows=True); live(r); wait(lambda: rec().get("startedHere")); time.sleep(4); ctl(recordRestarts=1)
check("a recording someone swapped for their own isn't ours", bool(wait(lambda: rec().get("active") and not rec().get("startedHere"), 5)), rec())
r.stop(); wait(lambda: r.state() == "standby"); time.sleep(1); check("so theirs keeps running", not r.logged("StopRecord"), rec()); r.close()

print("-- someone uses OBS itself"); r = rig(MOCK_DIE_AFTER_MS="5000"); ready(r, recordShows=True); live(r); wait(lambda: rec().get("active")); wait(lambda: r.state() == "error"); ctl(presses=1, pressFails=True); time.sleep(4)
check("a failed retry in OBS doesn't end the recording of a show that died", rec().get("active") is True and not r.logged("StopRecord"), rec()); r.close()
r = rig({"STREAMY_START_GIVE_UP_S": "3"}, MOCK_CONNECT_MS="-1"); ready(r); r.go("a"); r.stop(); wait(lambda: r.state() != "stopping", 15); ctl(presses=1); r.live(); time.sleep(3)
check("a stop meant for a start that never came doesn't end a new show", r.state() == "live" and not r.logged("StopStream"), r.st()["stream"]); r.close()
r = rig(); r.connected(); r.switch("a"); r.switch("v"); ctl(presses=1); r.live()
check("live under a client with nowhere to stream is called out", bool(wait(lambda: ids(r)[:1] == ["wrong-place"])), r.st()["problems"]); r.close()

print("-- preview"); r = rig(); r.connected()
def shot():
    h = {"Authorization": "Bearer " + [l.split("=", 1)[1].strip() for l in open(r.home + "/.env") if l.startswith("STUDIO_MCP_API_KEY=")][0]}
    try: return urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{r.port}/api/preview.jpg", headers=h), timeout=5).status
    except urllib.error.HTTPError as e: return e.code
def follows(name, secs): return bool(wait(lambda: shot() == 200 and r.logged("SHOT")[-1].strip() == "SHOT " + name, secs))
check("shows the program scene", follows("Program", 5)); ctl(scene="Interview")
check("follows a scene change at once", follows("Interview", 2.5), r.logged("SHOT")); ctl(scene="Renamed", renamed=True)
check("and a renamed scene", follows("Renamed", 2.5), r.logged("SHOT")); r.close()

print("-- rehearsal")
PRACTICE = {"rehearsal": {"id": "d-r", "platform": "YouTube", "aspect": "16:9", "rtmpURL": "rtmp://a.invalid/live"}, "keys": {"d-r": "SECRETKEY-RRRR"}}
reh = lambda c, on=True: r.call("POST", "/api/switch-client", {"client_id": c, "rehearsal": on})
def goreh(on=True): return r.call("POST", "/api/start-stream", {"client_id": "a", "confirm": True, "rehearsal": on})
def holds(r): return (r.logged("SetStreamServiceSettings") or ["?"])[-1].strip()[-1]  # last letter of the key OBS was given
r = rig(); ready(r, **PRACTICE)
for v in ("true", 1, "on"):
    check(f"MCP rehearsal={v!r} is refused, not read as no", r.mcp("switch_client", client_id="b", rehearsal=v).get("isError") and r.mcp("start_stream", client_id="a", confirm=True, rehearsal=v).get("isError") and r.st()["activeClientId"] == "a" and r.started_on() == [])
for q in ("rehearsal", "rehearsal="):
    check(f"HTTP ?{q} is refused, not read as no", r.call("POST", "/api/start-stream?client_id=a&confirm=true&" + q)[0] == 422 and r.call("POST", "/api/switch-client?client_id=b&" + q)[0] == 422 and r.st()["activeClientId"] == "a" and r.started_on() == [], r.st()["stream"])
check("HTTP rehearsal=maybe is refused too", r.call("POST", "/api/start-stream", {"client_id": "a", "confirm": True, "rehearsal": "maybe"})[0] == 422 and r.started_on() == [])
check("off unless asked for", r.st()["rehearsal"] is False)
check("refused for a client without one", reh("b")[0] == 422 and r.st()["activeClientId"] == "a" and r.st()["rehearsal"] is False)
check("starting a rehearsal with the show loaded is refused", goreh()[0] == 422 and r.started_on() == [])
check("loads only the rehearsal stream", reh("a")[0] == 200 and r.st()["rehearsal"] is True and [d["id"] for d in r.st()["destinations"]] == ["d-r"], r.st()["destinations"])
check("a plain Go Live is refused while it's loaded", goreh(False)[0] == 422 and r.mcp("start_stream", client_id="a", confirm=True).get("isError") and r.started_on() == [])
check("still needs confirm and the right client", r.call("POST", "/api/start-stream", {"client_id": "a", "rehearsal": True})[0] == 422 and r.call("POST", "/api/start-stream", {"client_id": "b", "confirm": True, "rehearsal": True})[0] == 422 and r.started_on() == [])
check("goes to the practice server only", goreh()[0] == 200 and bool(r.live()) and len(r.started_on()) == 1 and holds(r) == "R", (r.started_on(), holds(r)))
said = json.dumps([r.st(), r.call("GET", "/api/clients")[1], r.mcp("list_clients"), r.mcp("preflight")]); check("no rehearsal key or address in any answer", "SECRETKEY" not in said and ".invalid" not in said and "d-r" in said)
check("can't swap to the show while live", reh("a", False)[0] == 409)
r.stop(); check("goes back to the real show afterwards", bool(wait(lambda: r.st()["rehearsal"] is False and r.st()["destinations"][0]["id"] == "d-a" and r.st()["destinations"][0]["status"] == "ready")) and holds(r) == "A", (holds(r), r.st()))
check("written up as a rehearsal", (r.st().get("lastShow") or {}).get("rehearsal") is True, r.st().get("lastShow"))
check("then the show goes to the show's server", r.go("a")[0] == 200 and bool(r.live()) and holds(r) == "A" and len(r.started_on()) == 2, holds(r))
r.stop(); wait(lambda: r.state() == "standby")
reh("a"); r.kill(r.svc); r.start_service(); r.connected(); check("still a rehearsal after a restart", r.st()["rehearsal"] is True)
edit(r, "a", rehearsal=None); check("removing it never falls back to the show", goreh()[0] >= 400 and goreh(False)[0] >= 400 and len(r.started_on()) == 2, r.started_on())
r.close()
r = rig(); r.connected(); edit(r, "a", {"d-r": KEYS["d-a"]}, rehearsal=PRACTICE["rehearsal"])
check("a rehearsal on a show's own key is refused", reh("a")[0] >= 400 or goreh()[0] >= 400, r.st()["destinations"]); check("and never starts", goreh()[0] >= 400 and r.started_on() == []); r.close()

# The show's start arrives late, after someone switched to a rehearsal.
r = rig({"STREAMY_START_GIVE_UP_S": "3"}, MOCK_CONNECT_MS="9000"); ready(r, **PRACTICE); r.go("a"); wait(lambda: r.state() == "error"); sw = reh("a"); early = goreh()
check("nothing else starts while OBS may still start the show", early[0] >= 400 and "Client A" in json.dumps(early[1]) and len(r.started_on()) == 1 and holds(r) == "A", (early, holds(r)))
check("a late start of the real show is never labelled a rehearsal", sw[0] == 200 and sw[1]["rehearsal"] is True and bool(r.live()) and r.st()["rehearsal"] is False, (sw, r.st()))
time.sleep(2); check("and isn't called the wrong place", "wrong-place" not in ids(r), r.st()["problems"]); r.close()
# Someone presses Start Streaming in OBS: it's already going where its settings said, so they stay as they are until it's over.
asked = lambda: len(r.logged("SET asked"))
r = rig({"STREAMY_START_GIVE_UP_S": "3"}, MOCK_CONNECT_MS="-1"); ready(r, **PRACTICE); r.go("a"); wait(lambda: r.state() == "error"); reh("a"); n = asked(); ctl(presses=1, pressFails=True, pressMs=2800); time.sleep(2)
check("OBS's settings aren't touched while it's starting", asked() == n and not r.logged("PRESS over") and goreh()[0] >= 400, (n, asked()))
check("the block lifts by itself when OBS stops trying", bool(wait(lambda: r.logged("PRESS over") and holds(r) == "R" and r.st()["destinations"][0]["status"] == "ready")), r.st()["destinations"]); r.close()
r = rig({"STREAMY_START_GIVE_UP_S": "3"}, MOCK_CONNECT_MS="-1"); ready(r, **PRACTICE); r.go("a"); wait(lambda: r.state() == "error"); reh("a"); ctl(presses=1, pressMs=2800); r.live()
check("the show going out under a rehearsal's name is called out", bool(wait(lambda: ids(r)[:1] == ["wrong-place"])) and holds(r) == "A", (r.st()["problems"], holds(r))); r.close()
r = rig({"STREAMY_START_GIVE_UP_S": "3"}, MOCK_CONNECT_MS="-1"); ready(r, **PRACTICE); r.go("a"); wait(lambda: r.state() == "error"); reh("a"); time.sleep(2); before = holds(r); ctl(exits=1)
check("quitting OBS lifts the block at once", before == "A" and bool(wait(lambda: holds(r) == "R", 5)), (before, holds(r))); r.close()
r = rig(MOCK_CONNECT_MS="-1"); ready(r); r.go("a"); wait(lambda: r.state() == "connecting"); ctl(exits=1)
check("quitting OBS during a start unlocks within seconds, with a reason", bool(wait(lambda: r.state() == "error", 8)) and r.switch("b")[0] == 200 and bool(wait(lambda: holds(r) == "B", 5)), r.st()["stream"]); r.close()
# OBS quits before it says the rehearsal stopped.
r = rig(MOCK_STOP_MS="20000"); ready(r, **PRACTICE); r.kill(r.svc); r.svcenv["STREAMY_FAKE_OBS_RUNNING"] = f"pid:{r.mock.pid}"; r.start_service(); r.connected(); reh("a"); goreh(); r.live(); r.stop(); r.kill(r.mock)
check("stopping a rehearsal and quitting OBS still goes back to the show", bool(wait(lambda: r.st()["rehearsal"] is False)) and r.state() == "disconnected", r.st()); r.close()

print("-- an answer from before the end arrives after it"); r = rig(); ready(r, recordShows=True); live(r); wait(lambda: r.st()["recording"]["active"])
ctl(statusDelayMs=1500); time.sleep(1.2); r.stop(); wait(lambda: r.state() == "standby"); seen = set(); end = time.time() + 5
while time.time() < end: seen.add(r.state()); time.sleep(0.1)
check("a clean end stays clean", seen == {"standby"} and r.st()["lastShow"]["endedUnexpectedly"] is False, (seen, r.st()["lastShow"])); r.close()

# OBS restarts already streaming somewhere that isn't this client's.
print("-- live to the wrong place"); r = rig(); ready(r); r.kill(r.mock); r.start_mock(MOCK_STREAMING="1", MOCK_CTL=ctlfile); r.live(); ctl(atemOut=True)
check("is the first thing said", bool(wait(lambda: problem(r, "atem") and ids(r)[0] == "wrong-place")), r.st()["problems"])
check("and names the client, without the address", "Client A" in r.st()["problems"][0]["text"] and "invalid" not in json.dumps(r.st()), r.st()["problems"]); r.close()

print("-- an extra destination that can't run yet"); r = rig(); r.connected()
edit(r, "a", destinations=[{"id": "d-a", "platform": "YouTube", "aspect": "16:9", "rtmpURL": "rtmp://a.invalid/live"}, {"id": "d-x", "platform": "Facebook", "aspect": "16:9", "rtmpURL": "rtmp://x.invalid/live"}])
r.switch("a"); live(r); time.sleep(3); check("doesn't nag through the whole show", "destination" not in ids(r), r.st()["problems"]); r.close()

print("-- bitrate collapse that lasts"); r = rig(); ready(r); live(r); time.sleep(16); ctl(bytes=150000)
check("is noticed", bool(wait(lambda: problem(r, "bitrate"), 12)), r.st()["telemetry"]); time.sleep(65)
check("and still there a minute later", problem(r, "bitrate") is not None, r.st()["telemetry"]); r.close()
os.remove(ctlfile)
print(f"\n{sum(results)}/{len(results)} passed"); sys.exit(0 if all(results) else 1)
