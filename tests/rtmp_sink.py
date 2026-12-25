"""A tiny RTMP receiver for rehearsing failures. Listens on this Mac only, counts what arrives and throws it away."""
import os, socket, ssl, struct, threading, time

def _num(v): return b"\x00" + struct.pack(">d", v)
def _str(s): return b"\x02" + struct.pack(">H", len(s)) + s.encode()
def _obj(d): return b"\x03" + b"".join(struct.pack(">H", len(k)) + k.encode() + (_num(v) if isinstance(v, (int, float)) else _str(v)) for k, v in d.items()) + b"\x00\x00\x09"
def _command(body):  # name and transaction id are all we need
    n = struct.unpack(">H", body[1:3])[0]
    return body[3:3 + n].decode(), struct.unpack(">d", body[4 + n:12 + n])[0]

class Sink:
    """refuse: says no to every stream. hangup: takes it, then closes at once, like a platform given a wrong key. cert: (cert, key) files for rtmps."""
    def __init__(self, port, refuse=False, hangup=False, cert=None):
        self.port, self.video, self.bytes, self.publishes, self.last = port, 0, 0, 0, 0.0
        self.refuse, self.hangup, self.cert = refuse, hangup, cert
        self.keys, self.apps, self.ended = [], [], 0
        self.shows = []  # One list per publish, of (kind, time, first two bytes, length).
        self.stalled = threading.Event(); self.listener = None; self.conns = set()
    @property
    def receiving(self): return time.time() - self.last < 1.5
    def up(self):
        self.listener = socket.create_server(("127.0.0.1", self.port))
        threading.Thread(target=self._accept, args=(self.listener,), daemon=True).start()
    def down(self):
        """Pull the cable: drop what's connected and refuse anything new."""
        l, self.listener = self.listener, None
        if l:
            try: l.shutdown(socket.SHUT_RDWR)
            except OSError: pass
            l.close()
        for c in list(self.conns):
            try: c.shutdown(socket.SHUT_RDWR)
            except OSError: pass
            c.close()
    def _accept(self, l):
        while True:
            try: c, _ = l.accept()
            except OSError: return
            self.conns.add(c); threading.Thread(target=self._serve, args=(c,), daemon=True).start()
    def _serve(self, c):
        raw = c
        try:
            if self.cert:
                ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(*self.cert); c = ctx.wrap_socket(c, server_side=True)
            self._session(c)
        except (OSError, EOFError, ValueError): pass
        finally: self.conns.discard(raw); c.close()
    def _session(self, c):
        f = c.makefile("rb")
        def read(n):
            while self.stalled.is_set(): time.sleep(0.05)
            b = f.read(n)
            if len(b) < n: raise EOFError
            return b
        def send(kind, body, stream=0):
            out = bytes([3]) + b"\0\0\0" + len(body).to_bytes(3, "big") + bytes([kind]) + struct.pack("<I", stream)
            for i in range(0, len(body), 4096): out += (b"\xc3" if i else b"") + body[i:i + 4096]
            c.sendall(out)
        read(1); c1 = read(1536); c.sendall(b"\x03" + struct.pack(">II", 0, 0) + os.urandom(1528) + c1); read(1536)
        size, chunks, now = 128, {}, {}
        while True:
            b = read(1)[0]; fmt, cid = b >> 6, b & 63
            if cid == 0: cid = 64 + read(1)[0]
            elif cid == 1: cid = 64 + int.from_bytes(read(2), "little")
            s = chunks.setdefault(cid, {"len": 0, "type": 0, "ext": False, "buf": b""})
            if fmt < 3:
                h = read({0: 11, 1: 7, 2: 3}[fmt]); s["ext"] = h[:3] == b"\xff\xff\xff"
                now[cid] = int.from_bytes(h[:3], "big") + (now.get(cid, 0) if fmt else 0)
                if fmt < 2: s["len"], s["type"] = int.from_bytes(h[3:6], "big"), h[6]
            if s["ext"]: read(4)
            s["buf"] += read(min(size, s["len"] - len(s["buf"])))
            if len(s["buf"]) < s["len"]: continue
            kind, body, s["buf"] = s["type"], s["buf"], b""
            if kind == 1: size = int.from_bytes(body[:4], "big") & 0x7fffffff
            elif kind in (8, 9, 18):
                self.shows[-1].append((kind, now[cid], bytes(body[:2]), len(body)))
                if kind == 18: continue
                self.bytes += len(body); self.last = time.time(); self.video += kind == 9
            elif kind == 20:
                name, tid = _command(body)
                if name == "connect":
                    a = body.index(b"\x00\x03app\x02") + 6; self.apps.append(body[a + 2:a + 2 + int.from_bytes(body[a:a + 2], "big")].decode())
                    send(5, struct.pack(">I", 50_000_000)); send(6, struct.pack(">IB", 50_000_000, 2)); send(1, struct.pack(">I", 4096))
                    send(20, _str("_result") + _num(tid) + _obj({"fmsVer": "FMS/3,0,1,123", "capabilities": 31}) + _obj({"level": "status", "code": "NetConnection.Connect.Success", "description": "ok"}))
                elif name == "createStream": send(20, _str("_result") + _num(tid) + b"\x05" + _num(1))
                elif name == "deleteStream": self.ended += 1
                elif name == "publish":
                    n = int.from_bytes(body[21:23], "big"); self.keys.append(body[23:23 + n].decode())
                    if self.refuse:
                        send(20, _str("onStatus") + _num(0) + b"\x05" + _obj({"level": "error", "code": "NetStream.Publish.BadName", "description": "no"}), 1); return
                    self.publishes += 1; self.shows.append([])
                    send(20, _str("onStatus") + _num(0) + b"\x05" + _obj({"level": "status", "code": "NetStream.Publish.Start", "description": "ok"}), 1)
                    if self.hangup: return
