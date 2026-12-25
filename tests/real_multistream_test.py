#!/usr/bin/env python3
"""One show from a REAL OBS, through the real relay, to three receivers on this Mac, with one of them cut off and brought back.
Nothing leaves this Mac, and that is checked in OBS and in the relay's plan before the start. Uses its own second copy of OBS.
Usage: python3 tests/real_multistream_test.py [bin-dir]"""
import os, sys
os.environ["RIG_PORT"], os.environ["RIG_OBS"] = "3929", "4529"
sys.path.insert(0, os.path.dirname(__file__))
from real_obs import *
from rtmp_sink import Sink
NAMES = ["YouTube", "Facebook", "Twitch"]; sinks = [Sink(19650 + i) for i in range(3)]
for s in sinks: s.up(); atexit.register(s.down)

class RealRig(Rig):
    def start_mock(self, **_): self.mock = None
    def start_service(self):
        if not hasattr(self, "relay"):
            f = self.home + "/profiles/a.json"; p = json.load(open(f))
            p["destinations"] = [{"id": f"m-{i}", "platform": n, "aspect": "16:9", "rtmpURL": f"rtmp://127.0.0.1:{19650 + i}/live"} for i, n in enumerate(NAMES)]
            json.dump(p, open(f, "w")); json.dump({f"m-{i}": f"SECRETKEY-{i}" for i in range(3)}, open(self.home + "/secrets/stream-keys.json", "w"))
            self.relaylog = open(self.home + "/relay.log", "a+")
            self.relay = subprocess.Popen([f"{BIN}/streamy-relay"], stdout=self.relaylog, stderr=self.relaylog, env={**os.environ, "STREAMY_HOME": self.home, "STREAMY_RELAY_PORT": str(self.port + 1000)}); started.append(self.relay)
            assert wait(lambda: socket.create_connection(("127.0.0.1", self.port + 1000), 1).close() or True)
        super().start_service()

launch_obs(); say(f"second OBS is running (pid {own.pid})"); r = RealRig(rig_env())
dests = lambda: [d["status"] for d in r.st()["destinations"]]; ids = lambda: [p["id"] for p in r.st()["problems"] if p["id"] != "silence"]
check("Streamy connects to the real OBS", bool(r.connected()), r.st()); assert r.switch("a")[0] == 200
check("all three are ready", bool(wait(lambda: dests() == ["ready"] * 3)), r.st()["destinations"])
# The last look before anything is sent.
assert loaded_server() == f"rtmp://127.0.0.1:{r.port + 1000}/live", "OBS isn't pointed at this Mac; refusing to start"
assert all(o["rtmpURL"].startswith("rtmp://127.0.0.1:") for o in json.load(open(r.home + "/secrets/relay-plan.json"))["outputs"]), "The relay isn't pointed at this Mac; refusing to start"
say("go live"); t = time.time(); code = r.go("a"); check("goes live", code[0] == 200 and bool(r.live()), (code, r.st()["stream"]))
check("all three get the video", bool(wait(lambda: all(s.video > 90 for s in sinks), 20)), [s.video for s in sinks]); say(f"after {time.time() - t:.1f}s")
check("each with its own key", [s.keys for s in sinks] == [[f"SECRETKEY-{i}"] for i in range(3)])
check("all three show live and nothing is wrong", bool(wait(lambda: dests() == ["live"] * 3 and not ids())), (dests(), ids()))
v = [s.video for s in sinks]; time.sleep(5); got = [s.video - n for s, n in zip(sinks, v)]; check("at 30 frames a second each", all(130 <= g <= 170 for g in got), got)
say("one is cut off"); sinks[1].down(); check("only that one is named", bool(wait(lambda: ids() == ["dest-m-1"] and dests() == ["live", "reconnecting", "live"], 15)), (dests(), ids()))
v = sinks[0].video, sinks[2].video; time.sleep(3); check("the others don't notice", sinks[0].video > v[0] + 60 and sinks[2].video > v[1] + 60)
sinks[1].up(); check("it comes back by itself", bool(wait(lambda: dests() == ["live"] * 3 and not ids(), 30)), (dests(), ids()))
say("Streamy's service is killed"); v = sinks[0].video; r.kill(r.svc); time.sleep(3); check("the show doesn't notice", sinks[0].video > v + 60); r.start_service()
check("it comes back knowing all three are live", bool(wait(lambda: r.state() == "live" and dests() == ["live"] * 3)), r.st()["destinations"])
say("the relay is killed"); r.kill(r.relay); del r.relay; r.relaylog.close()
check("says so", bool(wait(lambda: "relay" in ids(), 15)), ids())
r.relay = subprocess.Popen([f"{BIN}/streamy-relay"], stdout=open(r.home + "/relay.log", "a"), stderr=subprocess.STDOUT, env={**os.environ, "STREAMY_HOME": r.home, "STREAMY_RELAY_PORT": str(r.port + 1000)}); started.append(r.relay); t = time.time()
check("OBS reconnects and all three come back", bool(wait(lambda: dests() == ["live"] * 3 and not ids() and all(s.receiving for s in sinks), 60)), (dests(), ids())); say(f"after {time.time() - t:.1f}s")
say("end stream"); r.stop(); check("ends cleanly", bool(wait(lambda: r.state() == "standby", 20)), r.st()["stream"])
check("all three see it end", bool(wait(lambda: not any(s.conns for s in sinks), 15)), [len(s.conns) for s in sinks])
kill_obs(); r.kill(r.svc); r.kill(r.relay); text = open(r.home + "/out.log").read() + open(r.home + "/relay.log").read()
check("no key or address in the logs", "SECRETKEY" not in text and "rtmp:" not in text)
if all(results): shutil.rmtree(r.home); shutil.rmtree(fake)
else: print("kept for a look:", r.home, fake); print(text[-3000:])
print(f"\n{sum(results)}/{len(results)} passed"); sys.exit(0 if all(results) else 1)
