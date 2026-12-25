"""A throwaway Streamy service talking to a fake OBS, for the test suites. Nothing is ever streamed."""
import atexit, json, os, shutil, socket, stat, subprocess, sys, tempfile, threading, time, urllib.request, urllib.error
BIN = sys.argv[1] if len(sys.argv) > 1 else ".build/debug"
# Each suite has its own ports, so they can run side by side.
PORT, OBS = int(os.environ.get("RIG_PORT", 3859)), int(os.environ.get("RIG_OBS", 4466))
KEYS = {"d-a": "SECRETKEY-AAAA", "d-b": "SECRETKEY-BBBB", "d-v": "SECRETKEY-VVVV"}
results = []
started = []  # Stopped even if a test crashes, so the next run doesn't talk to leftovers.
atexit.register(lambda: [p.kill() for p in started if p.poll() is None])

def check(name, ok, info=""):
    results.append(ok); print(("PASS  " if ok else "FAIL  ") + name + ("" if ok else f"   <- {info}"))

def wait(fn, timeout=12):
    end = time.time() + timeout
    while time.time() < end:
        try:
            v = fn()
            if v: return v
        except Exception: pass
        time.sleep(0.1)
    return None

class Rig:
    def __init__(self, svc={}, n=0, **mock):
        self.port, self.obs = PORT + n, OBS + n
        self.svcenv = svc
        self.home = tempfile.mkdtemp(prefix="streamy-test-")
        os.makedirs(self.home + "/profiles"); os.makedirs(self.home + "/secrets", mode=0o700)
        def prof(i, name, dest, aspect):
            json.dump({"id": i, "clientName": name, "showTitle": "Show", "destinations": [
                {"id": dest, "platform": "YouTube", "aspect": aspect, "rtmpURL": f"rtmp://{i}.invalid/live"}]},
                open(f"{self.home}/profiles/{i}.json", "w"))
        prof("a", "Client A", "d-a", "16:9"); prof("b", "Client B", "d-b", "16:9"); prof("v", "Vertical", "d-v", "9:16")
        json.dump(KEYS, open(self.home + "/secrets/stream-keys.json", "w"))
        self.log = open(self.home + "/out.log", "w+")
        self.mocklog = open(self.home + "/mock.log", "a+")
        self.start_mock(**mock); self.start_service()
    def start_mock(self, **env):
        self.mock = subprocess.Popen([f"{BIN}/mock-obs", str(self.obs), "pw"], env={**os.environ, **env}, stdout=self.mocklog, stderr=self.mocklog)
        started.append(self.mock)
    def start_service(self):
        self.svc = subprocess.Popen([f"{BIN}/streamy-service"], stdout=self.log, stderr=self.log, env={**os.environ,
            "STREAMY_HOME": self.home, "STUDIO_MCP_PORT": str(self.port), "STREAMY_RELAY_PORT": str(self.port + 1000), "OBS_WS_PORT": str(self.obs), "OBS_WS_PASSWORD": "pw", "STREAMY_FAKE_ATEM": "1", "STREAMY_FAKE_OBS_RUNNING": "1", **self.svcenv})
        started.append(self.svc)
        assert wait(lambda: self.call("GET", "/health", auth=False)[0] == 200), "service did not start"
    def call(self, m, path, body=None, auth=True):
        h = {"Content-Type": "application/json"}
        if auth:
            h["Authorization"] = "Bearer " + [l.split("=", 1)[1].strip() for l in open(self.home + "/.env") if l.startswith("STUDIO_MCP_API_KEY=")][0]
        r = urllib.request.Request(f"http://127.0.0.1:{self.port}{path}", method=m, headers=h, data=json.dumps(body).encode() if body is not None else None)
        try:
            with urllib.request.urlopen(r, timeout=25) as x: return x.status, json.loads(x.read() or b"{}")
        except urllib.error.HTTPError as e: return e.code, json.loads(e.read() or b"{}")
    def st(self): return self.call("GET", "/api/status")[1]
    def state(self): return self.st()["stream"]["state"]
    def switch(self, c): return self.call("POST", "/api/switch-client", {"client_id": c})
    def go(self, c, confirm=True): return self.call("POST", "/api/start-stream", {"client_id": c, "confirm": confirm})
    def stop(self): return self.call("POST", "/api/stop-stream", {"confirm": True})
    def mcp(self, tool, **args):
        out = self.call("POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": tool, "arguments": args}})[1]
        return out["result"]
    def raw(self, text):
        with socket.create_connection(("127.0.0.1", self.port), timeout=5) as s:
            s.sendall(text.encode()); return s.recv(4096).decode()
    def logged(self, prefix): return [l for l in open(self.home + "/mock.log") if l.startswith(prefix)]
    def connected(self): return wait(lambda: self.st()["obsConnected"])
    def live(self): return wait(lambda: self.state() == "live")
    def started_on(self): return [l.split("server=")[1].strip() for l in open(self.home + "/mock.log") if l.startswith("START ")]
    def kill(self, p): p.kill(); p.wait()
    def close(self):
        for p in (self.svc, self.mock): self.kill(p)
        read = lambda f: open(f"{self.home}/{f}").read()
        # The fake OBS prints server addresses on purpose; Streamy never may.
        leaked = "SECRETKEY" in read("out.log") + read("mock.log") or any(x in read("out.log") for x in (".invalid", "rtmp:"))
        check("no stream key in any log", not leaked)
        self.log.close(); self.mocklog.close(); shutil.rmtree(self.home)
