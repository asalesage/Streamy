#!/usr/bin/env python3
"""One show to several destinations: the real service and the real relay, with a fake OBS and fake platforms on this Mac. Nothing leaves this Mac.
Usage: python3 tests/multistream_test.py [bin-dir]"""
import os, sys
os.environ.setdefault("RIG_PORT", "3899"); os.environ.setdefault("RIG_OBS", "4506")
sys.path.insert(0, os.path.dirname(__file__))
from rig import *
from rtmp_sink import Sink
from rtmp_source import Source
FB = "SECRETKEY-FBFB"

class Multi(Rig):
    """Client A streams to YouTube and Facebook in 16:9 and Instagram in 9:16. The fake OBS never sends video, so a Source does it in its place."""
    def __init__(self, n=0, relay=True, sinks=None, **mock):
        self.sinks = sinks or [Sink(19600 + n * 10), Sink(19601 + n * 10)]; self.relay = self.out = None
        for s in self.sinks: s.up()
        self.want_relay = relay; super().__init__(n=n, **mock)
    def start_service(self):
        if not self.relay:
            f = self.home + "/profiles/a.json"; p = json.load(open(f))
            p["destinations"] = [{"id": "d-a", "platform": "YouTube", "aspect": "16:9", "rtmpURL": f"rtmp://127.0.0.1:{self.sinks[0].port}/live2"},
                                 {"id": "d-f", "platform": "Facebook", "aspect": "16:9", "rtmpURL": f"rtmp://127.0.0.1:{self.sinks[1].port}/rtmp/"},
                                 {"id": "d-i", "platform": "Instagram", "aspect": "9:16", "rtmpURL": "rtmp://ig.invalid/rtmp/"}]
            json.dump(p, open(f, "w")); json.dump({**KEYS, "d-f": FB, "d-i": "SECRETKEY-IGIG"}, open(self.home + "/secrets/stream-keys.json", "w"))
            if self.want_relay: self.start_relay()
        super().start_service()
    def start_relay(self):
        self.relaylog = open(self.home + "/relay.log", "a+")
        self.relay = subprocess.Popen([f"{BIN}/streamy-relay"], stdout=self.relaylog, stderr=self.relaylog, env={**os.environ, "STREAMY_HOME": self.home, "STREAMY_RELAY_PORT": str(self.port + 1000)}); started.append(self.relay)
        assert wait(lambda: socket.create_connection(("127.0.0.1", self.port + 1000), 1).close() or True)
    def plan(self): return json.load(open(self.home + "/secrets/relay-plan.json"))
    def air(self): self.out = Source(self.port + 1000, self.plan()["session"]); return self.out.live.wait(6)
    def dests(self): return {d["platform"]: d["status"] for d in self.st()["destinations"]}
    def problems(self): return {p["id"]: p for p in self.st()["problems"]}
    def end(self): self.out.stop(); self.stop(); return wait(lambda: self.state() == "standby")
    def close(self):
        if self.relay: self.relay.kill(); self.relay.wait()
        text = open(self.home + "/relay.log").read() if os.path.exists(self.home + "/relay.log") else ""
        check("no key or address in the relay's log", not any(x in text for x in ("SECRETKEY", "rtmp:", "127.0.0.1")), text[-300:])
        for s in self.sinks: s.down()
        super().close()

READY = {"YouTube": "ready", "Facebook": "ready", "Instagram": "unavailable"}
print("-- two at once"); r = Multi(); r.connected(); sw = r.switch("a")
check("both 16:9 destinations are ready", r.dests() == READY, r.st()["destinations"])
check("the 9:16 one is named as left out", any("Instagram" in n for n in sw[1]["notes"]) and not any("Facebook" in n for n in sw[1]["notes"]), sw)
check("OBS is pointed at the relay, not a platform", "127.0.0.1:%d/live" % (r.port + 1000) in r.logged("SetStream")[-1], r.logged("SetStream"))
check("the plan holds no stream key", "SECRETKEY" not in json.dumps(r.plan()) and stat.S_IMODE(os.stat(r.home + "/secrets/relay-plan.json").st_mode) == 0o600)
check("9:16 isn't in it", [o["id"] for o in r.plan()["outputs"]] == ["d-a", "d-f"], r.plan())
pre = r.call("POST", "/api/preflight")[1]; check("preflight names both", any("YouTube, Facebook ready" in c["detail"] for c in pre["checks"]), pre)
check("goes live", r.go("a")[0] == 200 and bool(r.live()) and r.air())
check("both show live", bool(wait(lambda: r.dests() == {"YouTube": "live", "Facebook": "live", "Instagram": "unavailable"})), r.st()["destinations"])
check("both really receive it, each with its own key", bool(wait(lambda: all(s.video > 60 for s in r.sinks))) and [s.keys for s in r.sinks] == [["SECRETKEY-AAAA"], [FB]], [s.keys for s in r.sinks])
time.sleep(1.5); check("nothing is reported wrong", r.problems() == {}, r.st()["problems"])

print("-- one drops"); r.sinks[1].down()
check("it's named, and only it", bool(wait(lambda: list(r.problems()) == ["dest-d-f"])) and r.dests()["YouTube"] == "live" and r.state() == "live", r.st()["problems"])
print("-- Streamy's service is killed meanwhile"); n = r.sinks[0].video; sets = len(r.logged("SET asked")); r.kill(r.svc); time.sleep(1.5); check("the show doesn't notice", r.sinks[0].video > n + 30); r.start_service()
check("it comes back knowing who has the stream", bool(wait(lambda: r.state() == "live" and r.dests()["YouTube"] == "live" and r.dests()["Facebook"] == "reconnecting")), r.st())
check("and leaves OBS alone", len(r.logged("SET asked")) == sets, r.logged("SET asked")); check("still locked", r.switch("b")[0] == 409)
r.sinks[1].up(); check("the lost one comes back and the warning clears", bool(wait(lambda: r.dests()["Facebook"] == "live" and r.problems() == {}, 20)), r.st()["problems"])
print("-- everything drops"); [s.down() for s in r.sinks]
check("says nobody is receiving it", bool(wait(lambda: "No destination" in r.problems().get("reconnecting", {}).get("text", ""))), r.st()["problems"]); [s.up() for s in r.sinks]
check("and recovers", bool(wait(lambda: r.dests() == {"YouTube": "live", "Facebook": "live", "Instagram": "unavailable"}, 20)), r.dests())
print("-- the relay dies on air"); r.kill(r.relay); check("says so", bool(wait(lambda: "relay" in r.problems())) and r.dests()["YouTube"] == "reconnecting", r.st()["problems"])
r.start_relay(); check("OBS gets back on", r.air()); check("and both are live again", bool(wait(lambda: r.dests()["YouTube"] == r.dests()["Facebook"] == "live" and r.problems() == {}, 10)), r.st()["problems"])
check("ends cleanly", bool(r.end()), r.st()["stream"]); check("both platforms are told", bool(wait(lambda: all(s.ended for s in r.sinks), 7)))
check("ready for the next one", bool(wait(lambda: r.dests() == READY)), r.dests())
print("-- a client with one destination"); check("goes straight there, as before", r.switch("b")[0] == 200 and "//b.invalid" in r.logged("SetStream")[-1], r.logged("SetStream")); r.close()

print("-- a platform refuses the key"); r = Multi(1); r.sinks[1].refuse = True; r.connected(); r.switch("a"); r.go("a"); r.live()
check("the show goes out to the other", r.air() and bool(wait(lambda: r.sinks[0].video > 30)))
check("the refusal says what to check", bool(wait(lambda: r.dests()["Facebook"] == "error" and "stream key" in r.problems()["dest-d-f"]["hint"])), r.st()["problems"])
check("and isn't mistaken for the wrong place", "wrong-place" not in r.problems())
r.sinks[0].refuse = True; r.sinks[0].down(); r.sinks[0].up(); check("refused by the first one is no different", bool(wait(lambda: r.dests()["YouTube"] == "error", 10)) and "wrong-place" not in r.problems(), r.st()["problems"]); r.end(); r.close()

print("-- the relay isn't running"); r = Multi(2, relay=False); r.connected(); r.switch("a")
check("the first destination still loads straight into OBS", f":{r.sinks[0].port}/live2" in r.logged("SetStream")[-1] and r.dests()["YouTube"] == "ready", r.st()["destinations"])
fb = next(d for d in r.st()["destinations"] if d["platform"] == "Facebook"); check("the other says why it's left out", fb["status"] == "unavailable" and fb["reason"] == "relayOff", fb)
r.start_relay(); check("when it's back both load by themselves", bool(wait(lambda: r.dests() == READY)), r.dests())
r.kill(r.relay); go = r.go("a"); check("a start that would leave one out is refused, by name", go[0] == 409 and "Facebook" in go[1]["error"] and r.started_on() == [], go)
check("then the first one is ready again on its own", bool(wait(lambda: r.dests()["YouTube"] == "ready" and r.dests()["Facebook"] == "unavailable")), r.st()["destinations"])
check("and going live without it is a choice", r.go("a")[0] == 200 and bool(r.live()) and f":{r.sinks[0].port}/live2" in r.started_on()[0], r.started_on())
r.start_relay(); time.sleep(2.5); fb = next(d for d in r.st()["destinations"] if d["platform"] == "Facebook")
check("a relay that comes back mid-show changes nothing on air", r.dests()["YouTube"] == "live" and fb.get("reason") == "notInShow" and r.problems() == {}, (fb, r.st()["problems"])); r.stop(); wait(lambda: r.state() == "standby")
check("afterwards both load again", bool(wait(lambda: r.dests() == READY)), r.dests()); r.close()

print("-- the same key twice"); r = Multi(3); f = r.home + "/profiles/a.json"; p = json.load(open(f)); p["destinations"][1]["rtmpURL"] = p["destinations"][0]["rtmpURL"]; json.dump(p, open(f, "w"))
json.dump({**KEYS, "d-f": KEYS["d-a"]}, open(r.home + "/secrets/stream-keys.json", "w")); r.connected(); r.switch("a")
check("is caught before the show", r.dests()["YouTube"] == "ready" and r.dests()["Facebook"] == "error" and "same server" in r.st()["destinations"][1]["detail"], r.st()["destinations"])
print("-- a rehearsal"); p["rehearsal"] = {"id": "d-r", "platform": "YouTube", "aspect": "16:9", "rtmpURL": "rtmp://practice.invalid/live"}; json.dump(p, open(f, "w"))
json.dump({**KEYS, "d-f": FB, "d-r": "SECRETKEY-RRRR"}, open(r.home + "/secrets/stream-keys.json", "w"))
r.call("POST", "/api/switch-client", {"client_id": "a", "rehearsal": True}); check("goes only to the rehearsal stream", len(r.st()["destinations"]) == 1 and "//practice.invalid" in r.logged("SetStream")[-1], r.logged("SetStream")); r.close()
print(f"\n{sum(results)}/{len(results)} passed"); sys.exit(0 if all(results) else 1)
