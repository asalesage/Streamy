#!/usr/bin/env python3
"""Tests streamy-relay on its own: made-up video in, several receivers on this Mac out. Nothing leaves this Mac.
Usage: python3 tests/relay_test.py [bin-dir]"""
import json, os, shutil, socket, subprocess, sys, tempfile, time
sys.path.insert(0, os.path.dirname(__file__))
from rig import BIN, check, results, started, wait
from rtmp_sink import Sink
from rtmp_source import Source
PORT, SESSION = 3959, "f" * 64
ids = ["yt", "fb", "tw"]
live = lambda s: [k for k in s["outputs"] if k["phase"] == "live"]

class Bench:
    """One relay with its own data folder, and one receiver per destination."""
    def __init__(self, n, sinks, urls=None, scheme="rtmp", env={}):
        self.port, self.sinks = PORT + n, sinks
        for s in sinks: s.up()
        self.home = tempfile.mkdtemp(prefix="streamy-relay-"); os.makedirs(self.home + "/secrets", mode=0o700)
        self.urls = urls or [f"{scheme}://127.0.0.1:{s.port}/live2" for s in sinks]
        json.dump({"session": SESSION, "clientId": "a", "rehearsal": False, "outputs": [{"id": i, "platform": i.upper(), "rtmpURL": u} for i, u in zip(ids, self.urls)]},
                  open(self.home + "/secrets/relay-plan.json", "w"))
        json.dump({i: "SECRETKEY-" + i for i in ids}, open(self.home + "/secrets/stream-keys.json", "w"))
        self.log = open(self.home + "/out.log", "a+"); self.env = {**os.environ, "STREAMY_HOME": self.home, "STREAMY_RELAY_PORT": str(self.port), **env}
        self.start()
    def start(self):
        self.p = subprocess.Popen([f"{BIN}/streamy-relay"], stdout=self.log, stderr=self.log, env=self.env); started.append(self.p)
        assert wait(self.status), "the relay did not start"
    def ask(self, text):
        with socket.create_connection(("127.0.0.1", self.port), 3) as c:
            c.sendall(text); c.settimeout(3); out = b""
            while d := c.recv(4096): out += d
            return out
    def status(self, session=SESSION): return json.loads(self.ask(f"STATUS {session}\n".encode()))
    def phase(self, i): return next(o for o in self.status()["outputs"] if o["id"] == i)
    def close(self):
        self.p.kill(); self.p.wait()
        for s in self.sinks: s.down()
        text = open(self.home + "/out.log").read()
        check("no key, address or session in the relay's log", not any(x in text for x in ("SECRETKEY", "rtmp", "127.0.0.1", SESSION)), text[-500:])
        self.log.close(); shutil.rmtree(self.home)

print("-- one stream in, three out"); b = Bench(0, [Sink(19401), Sink(19402), Sink(19403)])
check("answers before anything streams", b.status() == {"known": True, "receiving": False, "outputs": [{"id": i, "phase": "idle", "droppedFrames": 0, "totalFrames": 0} for i in ids]}, b.status())
check("doesn't know another session", b.status("0" * 64)["known"] is False)
x = Source(b.port, "0" * 64); check("refuses a stream with the wrong session", x.refused.wait(5) and not x.live.is_set())
check("and sends nothing anywhere", not any(s.publishes for s in b.sinks))
s = Source(b.port, SESSION, start_at=5000); check("OBS is told it's live", s.live.wait(5))
check("all three receive it", bool(wait(lambda: all(k.video > 60 for k in b.sinks))), [k.video for k in b.sinks])
check("each with its own key", [k.keys for k in b.sinks] == [["SECRETKEY-" + i] for i in ids], [k.keys for k in b.sinks])
check("and its own app", all(k.apps == ["live2"] for k in b.sinks), [k.apps for k in b.sinks])
for k in b.sinks:
    show = list(k.shows[0]); kinds = [m[0] for m in show[:3]]; media = [m for m in show[3:]]
    check("headers first, then a whole picture", kinds == [18, 9, 8] and show[1][2] == b"\x17\x00" and next(m for m in media if m[0] == 9)[2] == b"\x17\x01", show[:6])
    times = [m[1] for m in media if m[0] == 9]; check("time starts at zero and only goes forward", times[0] == 0 and times == sorted(times) and abs(times[30] - 1000) < 5, times[:35])
time.sleep(1.5); st = b.status(); check("says all three are live, with a bitrate", len(live(st)) == 3 and all(o.get("kbps", 0) > 500 for o in st["outputs"]), st)

print("-- one platform goes away and comes back"); n = [k.video for k in b.sinks]; b.sinks[1].down()
check("it's named", bool(wait(lambda: b.phase("fb")["phase"] == "reconnecting", 5)), b.status())
time.sleep(1); check("the others never notice", len(live(b.status())) == 2 and b.sinks[0].video > n[0] + 25 and b.sinks[2].video > n[2] + 25 and len(b.sinks[0].shows) == 1)
b.sinks[1].up(); check("it comes back by itself", bool(wait(lambda: b.phase("fb")["phase"] == "live", 10)), b.status())
again = wait(lambda: len(b.sinks[1].shows) == 2 and len(b.sinks[1].shows[1]) > 10 and b.sinks[1].shows[1])
check("starting again with headers and a whole picture at zero", again and [m[0] for m in again[:3]] == [18, 9, 8] and again[1][2] == b"\x17\x00" and next(m for m in again[3:] if m[0] == 9)[1:3] == (0, b"\x17\x01"), again and again[:6])

print("-- the end"); s.stop(); check("every platform is told it's over", bool(wait(lambda: all(k.ended for k in b.sinks), 6)), [k.ended for k in b.sinks])
check("and the relay is idle again", b.status()["receiving"] is False)
check("nothing is lost at the end", b.sinks[0].video == s.frames + 1, (b.sinks[0].video, s.frames)); b.close()

print("-- one refuses, one hangs up, one works"); b = Bench(1, [Sink(19411, refuse=True), Sink(19412, hangup=True), Sink(19413)])
s = Source(b.port, SESSION); check("the show still goes on", s.live.wait(5) and bool(wait(lambda: b.sinks[2].video > 30)))
check("the refusal is named", b.phase("yt")["phase"] == "refused" and "refused" in b.phase("yt")["detail"], b.phase("yt"))
check("so is the one that keeps hanging up", bool(wait(lambda: b.phase("fb")["phase"] == "refused", 10)) and "keeps closing" in b.phase("fb")["detail"], b.phase("fb"))
b.sinks[0].refuse = False; check("a refusal that's sorted out goes live", bool(wait(lambda: b.phase("yt")["phase"] == "live", 12)), b.phase("yt"))

print("-- OBS's link drops and it connects again"); old = len(b.sinks[2].shows); s.crash()
check("platforms aren't left hanging", bool(wait(lambda: b.sinks[2].ended == 1, 7))); s = Source(b.port, SESSION)
check("the show carries on", s.live.wait(5) and bool(wait(lambda: len(b.sinks[2].shows) == old + 1 and b.sinks[2].receiving)))
print("-- the relay itself is restarted"); b.p.kill(); b.p.wait(); check("OBS sees that at once", s.gone.wait(3)); b.start(); s = Source(b.port, SESSION)
check("and carries on when it's back", s.live.wait(5) and bool(wait(lambda: len(b.sinks[2].shows) == old + 2 and b.sinks[2].receiving))); b.close()

print("-- nobody takes the stream"); b = Bench(2, [Sink(19421, refuse=True), Sink(19422, refuse=True)]); s = Source(b.port, SESSION)
check("OBS is told no, not live", s.refused.wait(6) and not s.live.is_set()); check("and nothing keeps trying", b.status()["receiving"] is False); b.close()

print("-- one is too slow"); slow = Sink(19431); b = Bench(3, [slow, Sink(19432)]); s = Source(b.port, SESSION, size=60000)
wait(lambda: slow.video > 30 and b.sinks[1].video > 30); slow.stalled.set(); n = b.sinks[1].video
trouble = wait(lambda: b.phase("yt")["droppedFrames"] > 30 or b.phase("yt")["phase"] == "reconnecting", 25)
check("pictures are left out rather than piling up", bool(trouble) and b.phase("yt")["droppedFrames"] > 30, b.phase("yt"))
check("the other gets every one", b.sinks[1].video - n > 150 and b.phase("fb")["droppedFrames"] == 0, (b.sinks[1].video - n, b.phase("fb")))
slow.stalled.clear(); n = slow.video; check("and the slow one recovers", bool(wait(lambda: slow.video > n + 60 and b.phase("yt")["phase"] == "live", 25)), b.phase("yt"))
s.stop(); b.close()

print("-- a show longer than 4.6 hours"); b = Bench(4, [Sink(19441), Sink(19442)]); s = Source(b.port, SESSION, start_at=0xffffff - 2000)
check("runs straight past the point where RTMP's clock is extended", s.live.wait(5) and bool(wait(lambda: b.sinks[0].video > 120)))
times = [m[1] for m in list(b.sinks[0].shows[0]) if m[0] == 9][1:]; check("without a jump in time", max(q - p for p, q in zip(times, times[1:])) < 40, times[-5:])
s.stop(); b.close()

print("-- nonsense on the port"); b = Bench(5, [Sink(19451), Sink(19452)])
for junk in (b"GET / HTTP/1.1\r\n\r\n", os.urandom(4000), b"\x03" + os.urandom(6000), b"STATUS\n"):
    try: b.ask(junk)
    except OSError: pass
check("the relay shrugs it off", b.p.poll() is None and b.status()["known"]); b.close()

print("-- encrypted (rtmps)")
d = tempfile.mkdtemp()
made = subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "30", "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost", "-addext", "extendedKeyUsage=serverAuth",
                       "-keyout", d + "/key.pem", "-out", d + "/cert.pem"], capture_output=True).returncode == 0
subprocess.run(["openssl", "x509", "-in", d + "/cert.pem", "-outform", "der", "-out", d + "/cert.der"], capture_output=True)
if not made or sys.platform != "darwin": print("SKIP  needs macOS and openssl")
else:
    pair = (d + "/cert.pem", d + "/key.pem"); mk = lambda n, env: Bench(n, [Sink(19461 + n * 10, cert=pair), Sink(19462 + n * 10)], [f"rtmps://localhost:{19461 + n * 10}/live2", f"rtmp://127.0.0.1:{19462 + n * 10}/live2"], env=env)
    b = mk(6, {"STREAMY_TEST_CERT": d + "/cert.der"}); s = Source(b.port, SESSION)
    check("video arrives over an encrypted connection", s.live.wait(8) and bool(wait(lambda: b.sinks[0].video > 60)), b.status()); s.stop(); b.close()
    b = mk(7, {}); s = Source(b.port, SESSION); s.live.wait(8)
    check("a certificate that isn't trusted gets nothing", bool(wait(lambda: "secure" in b.phase("yt").get("detail", ""), 8)) and b.sinks[0].publishes == 0 and b.sinks[0].keys == [], b.status()); s.stop(); b.close()
shutil.rmtree(d)
print(f"\n{sum(results)}/{len(results)} passed"); sys.exit(0 if all(results) else 1)
