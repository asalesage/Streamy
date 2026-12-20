#!/usr/bin/env python3
"""Live check against the real OBS on this Mac. NEVER sends a start that could succeed: the only start calls
omit confirm or name the wrong client. Test clients point at unreachable .invalid servers, in a temp data folder.
OBS's own stream settings are put back at the end. Usage: live_obs_test.py [--keep HOME_DIR]"""
import base64, hashlib, json, os, shutil, socket, struct, subprocess, sys, tempfile, time, urllib.request, urllib.error
CFG = json.load(open(os.path.expanduser("~/Library/Application Support/obs-studio/plugin_config/obs-websocket/config.json")))
PORT, results = 3859, []
def check(n, ok, info=""):
    results.append(bool(ok)); print(("PASS  " if ok else "FAIL  ") + n + (f"   [{info}]" if info != "" else ""))
def wait(f, t=15):
    end = time.time() + t
    while time.time() < end:
        try:
            v = f()
            if v: return v
        except Exception: pass
        time.sleep(0.1)

class OBS:  # tiny direct client, independent of the code under test
    def __init__(s):
        s.k = socket.create_connection(("127.0.0.1", CFG["server_port"]), 10); s.f = s.k.makefile("rb")
        s.k.sendall((f"GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: "
                     f"{base64.b64encode(os.urandom(16)).decode()}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
        while s.f.readline() not in (b"\r\n", b""): pass
        h = s.recv()["d"]["authentication"]; b = lambda x: base64.b64encode(hashlib.sha256(x.encode()).digest()).decode()
        s.send(1, {"rpcVersion": 1, "eventSubscriptions": 0, "authentication": b(b(CFG["server_password"] + h["salt"]) + h["challenge"])})
        assert s.recv()["op"] == 2
    def send(s, op, d):
        p = json.dumps({"op": op, "d": d}).encode(); m = os.urandom(4); n = len(p)
        s.k.sendall(b"\x81" + (bytes([128 | n]) if n < 126 else bytes([254]) + struct.pack(">H", n)) + m + bytes(c ^ m[i % 4] for i, c in enumerate(p)))
    def recv(s):
        s.f.read(1); n = s.f.read(1)[0] & 127
        if n == 126: n = struct.unpack(">H", s.f.read(2))[0]
        elif n == 127: n = struct.unpack(">Q", s.f.read(8))[0]
        return json.loads(s.f.read(n))
    def req(s, t, **d):
        assert t not in ("StartStream", "ToggleStream"), "never"
        s.send(6, {"requestType": t, "requestId": "1", "requestData": d}); r = s.recv()["d"]
        if not r["requestStatus"]["result"]: raise RuntimeError(f"{t}: {r['requestStatus']}")
        return r.get("responseData", {})

keep = sys.argv[sys.argv.index("--keep") + 1] if "--keep" in sys.argv else None
home = keep or tempfile.mkdtemp(prefix="streamy-live-"); os.makedirs(home + "/profiles", exist_ok=True); os.makedirs(home + "/secrets", 0o700, exist_ok=True)
KEYS = {"t-a": "TESTKEY-ALPHA", "t-a2": "TESTKEY-ALPHA2", "t-b": "TESTKEY-BRAVO"}
def prof(i, n, ds): json.dump({"id": i, "clientName": n, "showTitle": "Live Test", "destinations": ds}, open(f"{home}/profiles/{i}.json", "w"))
d = lambda i, p, a, u: {"id": i, "platform": p, "aspect": a, "rtmpURL": u}
prof("test-alpha", "Test Alpha", [d("t-a", "YouTube", "16:9", "rtmp://alpha.invalid/live"), d("t-a2", "Instagram", "9:16", "rtmp://alpha-v.invalid/live")])
prof("test-bravo", "Test Bravo", [d("t-b", "Twitch", "16:9", "rtmp://bravo.invalid/live")])
json.dump(KEYS, open(home + "/secrets/stream-keys.json", "w")); os.chmod(home + "/secrets/stream-keys.json", 0o600)

obs = OBS(); v = obs.req("GetVersion"); print(f"OBS {v['obsVersion']}, WebSocket {v['obsWebSocketVersion']}")
assert not obs.req("GetStreamStatus")["outputActive"], "OBS is live; refusing to test"
vendors = [r for r in v["availableRequests"] if "endor" in r]; print("vendor request support:", vendors)
original = obs.req("GetStreamServiceSettings")
assert ".invalid" not in json.dumps(original), "OBS still holds a test destination from an earlier run; clear it first"
svc = subprocess.Popen([".build/release/streamy-service"], stdout=open(home + "/out.log", "w"), stderr=subprocess.STDOUT,
                       env={**os.environ, "STREAMY_HOME": home, "STUDIO_MCP_PORT": str(PORT)})
def call(m, p, body=None):
    tok = [l.split("=", 1)[1].strip() for l in open(home + "/.env") if l.startswith("STUDIO_MCP_API_KEY=")][0]
    q = urllib.request.Request(f"http://127.0.0.1:{PORT}{p}", method=m, headers={"Authorization": "Bearer " + tok, "Content-Type": "application/json"},
                               data=json.dumps(body).encode() if body is not None else None)
    try:
        with urllib.request.urlopen(q, timeout=25) as r: raw = r.read(); return r.status, (json.loads(raw) if "json" in r.headers["Content-Type"] else raw)
    except urllib.error.HTTPError as e: return e.code, json.loads(e.read())
st = lambda: call("GET", "/api/status")[1]
try:
    check("service connects to real OBS with its password", wait(lambda: st()["obsConnected"]))
    check("state is standby", wait(lambda: st()["stream"]["state"] == "standby"))
    real = obs.req("GetStats")["activeFps"]; got = wait(lambda: st()["telemetry"].get("fps"))
    check("FPS telemetry matches OBS", got and abs(got - real) < 1, f"{got:.2f} vs {real:.2f}" if got else "none")
    code, jpg = call("GET", "/api/preview.jpg"); check("program preview is a real JPEG from OBS", code == 200 and jpg[:2] == b"\xff\xd8", f"{len(jpg)} bytes" if code == 200 else jpg)
    if code == 200:
        ts = []
        for _ in range(20): a = time.time(); call("GET", "/api/preview.jpg"); ts.append(time.time() - a)
        ts.sort(); print(f"      preview fetch: median {ts[10]*1000:.0f} ms, worst {ts[-1]*1000:.0f} ms")
    for c, u, k in (("test-alpha", "rtmp://alpha.invalid/live", "TESTKEY-ALPHA"), ("test-bravo", "rtmp://bravo.invalid/live", "TESTKEY-BRAVO"), ("test-alpha", "rtmp://alpha.invalid/live", "TESTKEY-ALPHA")):
        code, _ = call("POST", "/api/switch-client", {"client_id": c}); s = obs.req("GetStreamServiceSettings")["streamServiceSettings"]
        check(f"switch to {c}: OBS itself now holds its URL and key", code == 200 and s.get("server") == u and s.get("key") == k)
    ds = {x["platform"]: x["status"] for x in st()["destinations"]}; check("primary ready, 9:16 marked as needing the plugin", ds == {"YouTube": "ready", "Instagram": "unavailable"}, ds)
    check("start refused without confirm", call("POST", "/api/start-stream", {"client_id": "test-alpha"})[0] == 422)
    check("start refused for the wrong client", call("POST", "/api/start-stream", {"client_id": "test-bravo", "confirm": True})[0] == 422)
    check("stop refused when not on air", call("POST", "/api/stop-stream", {"confirm": True})[0] == 422)
    pf = call("POST", "/api/preflight")[1]; print("      preflight:", pf["overall"], "|", "; ".join(f"{c['label']}={c['result']}" for c in pf["checks"]))
    check("preflight fails only on the missing ATEM", [c["id"] for c in pf["checks"] if c["result"] == "fail"] == ["atem"])
    check("no key or URL in status, clients or log", not any(k in json.dumps([st(), call("GET", "/api/clients")[1]]) + open(home + "/out.log").read() for k in [*KEYS.values(), ".invalid"]))
    check("OBS never went live", not obs.req("GetStreamStatus")["outputActive"])
    if keep:
        print("READY", flush=True); sys.stdin.read()
finally:
    svc.kill(); svc.wait()
    obs = OBS()
    for _ in range(2):  # twice, so OBS's service.json.bak doesn't keep the test destination either
        obs.req("SetStreamServiceSettings", streamServiceType=original["streamServiceType"], streamServiceSettings=original["streamServiceSettings"] or {"server": "", "key": ""})  # OBS rejects {}
    now = obs.req("GetStreamServiceSettings")
    leftovers = {k: v for k, v in now["streamServiceSettings"].items() if original["streamServiceSettings"].get(k) != v}
    check("OBS stream settings put back", now["streamServiceType"] == original["streamServiceType"] and not any(x in json.dumps(now) for x in (*KEYS.values(), ".invalid")), f"type {now['streamServiceType']}, changed fields: {sorted(leftovers)}")
    if not keep: shutil.rmtree(home)
print(f"\n{sum(results)}/{len(results)} passed"); sys.exit(0 if all(results) else 1)
