#!/usr/bin/env python3
"""Streams from a REAL OBS to a receiver on this Mac, then breaks things on purpose and checks Streamy says so and recovers.
Nothing leaves this Mac: the only server ever used is 127.0.0.1, and that is checked in OBS itself before every start.
Uses its own second copy of OBS with throwaway settings, so the OBS you have open, its settings and its stream key are never touched.
Usage: python3 tests/failure_rehearsal.py [bin-dir]"""
import os, sys
os.environ["RIG_PORT"], os.environ["RIG_OBS"] = "3919", "4519"
sys.path.insert(0, os.path.dirname(__file__))
from real_obs import *
from rtmp_sink import Sink
SERVER, sink = "rtmp://127.0.0.1:19350/live", Sink(19350); atexit.register(sink.down)

class RealRig(Rig):
    def start_mock(self, **_): self.mock = None
    def go(self, c="a"):
        # The last look before anything is sent: OBS itself must be pointed at this Mac.
        assert wait(lambda: self.st()["destinations"][0]["status"] == "ready"), self.st()["destinations"]
        assert loaded_server() == SERVER, "OBS isn't pointed at this Mac; refusing to start"
        return super().go(c)

sink.up(); launch_obs(); say(f"second OBS is running (pid {own.pid})")
r = RealRig(rig_env())
for c in "abv":
    f = f"{r.home}/profiles/{c}.json"; p = json.load(open(f)); p["destinations"][0]["rtmpURL"] = SERVER; p["recordShows"] = True; json.dump(p, open(f, "w"))
ids = lambda: [p["id"] for p in r.st()["problems"]]
check("Streamy connects to the real OBS", bool(r.connected()), r.st()); assert r.switch("a")[0] == 200
say("go live"); t = time.time(); code = r.go()
check("goes live", code[0] == 200 and bool(r.live()), code)
if not all(results): print(open(r.home + "/out.log").read()[-2000:]); sys.exit("Couldn't get on air, so there's nothing to break.")
check("the receiver really gets video", bool(wait(lambda: sink.video > 60, 15)), sink.video); say(f"live after {time.time() - t:.1f}s")
check("the recording starts with it", bool(wait(lambda: r.st()["recording"]["active"], 10)), r.st()["recording"])
check("free space is read from OBS", r.st()["recording"].get("freeGB", 0) > 1, r.st()["recording"])
check("nothing is reported wrong", bool(wait(lambda: not [i for i in ids() if i not in ("silence",)], 10)), r.st()["problems"])

say("internet cut"); t = time.time(); sink.down()
check("says it's reconnecting", bool(wait(lambda: "reconnecting" in ids(), 15)), r.st()["problems"]); say(f"noticed after {time.time() - t:.1f}s")
check("still locked to the client", r.switch("b")[0] == 409); frames = r.st()["telemetry"].get("totalFrames", 0)
time.sleep(max(0, 15 - (time.time() - t))); check("still trying 15 s later, not given up", r.state() == "live" and "reconnecting" in ids(), r.st()["stream"])
check("the recording is still going", r.st()["recording"]["active"])
say("internet back"); n, t = sink.video, time.time(); sink.up()
check("recovers by itself", bool(wait(lambda: sink.video > n + 30 and "reconnecting" not in ids() and r.state() == "live", 40)), (sink.video - n, r.st()["problems"])); say(f"recovered after {time.time() - t:.1f}s")
check("one stream, not two", len(sink.conns) == 1, len(sink.conns)); time.sleep(2)
check("the frame count carries on", r.st()["telemetry"].get("totalFrames", 0) > frames, (frames, r.st()["telemetry"]))

say("internet slows to nothing without disconnecting"); sink.stalled.set(); t = time.time()
saw = wait(lambda: ids() and [i for i in ids() if i in ("congestion", "bitrate", "dropping", "reconnecting")], 40); check("trouble is named", bool(saw), r.st()); say(f"noticed as {saw} after {time.time() - t:.1f}s")
sink.stalled.clear(); check("and clears afterwards", bool(wait(lambda: r.state() == "live" and sink.receiving and not set(ids()) & {"congestion", "dropping", "reconnecting"}, 60)), r.st()["problems"])

say("Streamy's service is killed"); n = sink.video; r.kill(r.svc); time.sleep(3)
check("the stream doesn't notice", sink.video > n + 60 and sink.receiving, sink.video - n); r.start_service()
check("it comes back knowing the show is live", bool(r.live()) and r.st()["activeClientId"] == "a" and r.switch("b")[0] == 409, r.st()["stream"])

say("OBS freezes"); os.kill(own.pid, signal.SIGSTOP); t = time.time()
check("says OBS isn't answering", bool(wait(lambda: "obs-hung" in ids() or r.st().get("onAirUnverified"), 25)), r.st()["problems"]); say(f"noticed after {time.time() - t:.1f}s")
os.kill(own.pid, signal.SIGCONT); check("and recovers", bool(wait(lambda: r.state() == "live" and "obs-hung" not in ids() and sink.receiving, 60)), r.st()["stream"])

say("OBS is killed on air"); t = time.time(); kill_obs()
check("says OBS quit during the show", bool(wait(lambda: "OBS quit during the show" in r.st()["stream"].get("reason", ""), 30)), r.st()["stream"]); say(f"noticed after {time.time() - t:.1f}s")
show = r.st().get("lastShow") or {}; check("the show is written up", show.get("endedUnexpectedly") is True and show.get("totalFrames", 0) > 300, show)
files = glob.glob(movies + "/*.mkv"); check("the recording survives", len(files) == 1 and os.path.getsize(files[0]) > 100_000, [(os.path.basename(f), os.path.getsize(f)) for f in files])

say("OBS is opened again"); launch_obs(); r.kill(r.svc); r.svcenv["STREAMY_FAKE_OBS_RUNNING"] = f"pid:{own.pid}"; r.start_service(); r.connected()
check("nothing starts by itself", r.state() != "live" and not sink.receiving, r.st()["stream"])
n = sink.video; check("goes live again", r.go()[0] == 200 and bool(r.live()) and bool(wait(lambda: sink.video > n + 60, 15)), r.st()["stream"])
wait(lambda: r.st()["recording"]["active"], 10)
say("end stream"); r.stop(); check("ends cleanly", bool(wait(lambda: r.state() == "standby", 20)), r.st()["stream"])
check("the receiver sees it end", bool(wait(lambda: not sink.conns, 10))); check("and the recording stops with it", bool(wait(lambda: not r.st()["recording"]["active"] and (r.st().get("lastShow") or {}).get("recording"), 10)), r.st().get("lastShow"))
p = r.svc; kill_obs(); r.kill(p); text = open(r.home + "/out.log").read()
check("no stream key in Streamy's log", not any(k in text for k in KEYS.values()))
if all(results): shutil.rmtree(r.home); shutil.rmtree(fake)
else: print("kept for a look:", r.home, fake); print(text[-3000:])
print(f"\n{sum(results)}/{len(results)} passed"); sys.exit(0 if all(results) else 1)
