"""Stands in for OBS's stream output: connects to an RTMP server on this Mac and sends made-up video and sound at 30 pictures a second."""
import os, socket, struct, threading, time
from rtmp_sink import _command, _num, _obj, _str

KEYFRAME_EVERY = 30

class Source:
    """The pictures aren't real video, but they're labelled as OBS labels them, which is all a relay may look at."""
    def __init__(self, port, key, app="live", size=4000, start_at=0):
        self.port, self.key, self.app, self.size, self.t = port, key, app, size, start_at
        self.live, self.refused, self.gone, self.frames = threading.Event(), threading.Event(), threading.Event(), 0
        self.stopping = threading.Event(); self.sent = []
        self.c = socket.create_connection(("127.0.0.1", port), 5)
        threading.Thread(target=self._run, daemon=True).start()
    def _send(self, cid, kind, body, t=0, stream=0):
        out = bytes([cid]) + min(t, 0xffffff).to_bytes(3, "big") + len(body).to_bytes(3, "big") + bytes([kind]) + struct.pack("<I", stream)
        ext = struct.pack(">I", t) if t >= 0xffffff else b""
        for i in range(0, max(1, len(body)), 4096): out += (bytes([0xc0 | cid]) if i else b"") + ext + body[i:i + 4096]
        self.c.sendall(out)
    def _run(self):
        try:
            self.c.sendall(b"\x03" + bytes(8) + os.urandom(1528)); f = self.c.makefile("rb"); f.read(1); s1 = f.read(1536); f.read(1536); self.c.sendall(s1)
            self._send(2, 1, struct.pack(">I", 4096))
            self._send(3, 20, _str("connect") + _num(1) + _obj({"app": self.app, "type": "nonprivate", "tcUrl": f"rtmp://127.0.0.1/{self.app}"}))
            threading.Thread(target=self._listen, args=(f,), daemon=True).start()
            self._send(3, 20, _str("releaseStream") + _num(2) + b"\x05" + _str(self.key))
            self._send(3, 20, _str("createStream") + _num(4) + b"\x05")
            self._send(3, 20, _str("publish") + _num(5) + b"\x05" + _str(self.key) + _str("live"), stream=1)
            if not self.live.wait(30): return
            self._send(4, 18, _str("@setDataFrame") + _str("onMetaData") + _obj({"width": 1280, "height": 720}), stream=1)
            self._send(4, 9, b"\x17\x00\x00\x00\x00" + b"AVCHEADER", stream=1); self._send(4, 8, b"\xaf\x00\x12\x10", stream=1)
            began, first = time.time(), self.t
            while not self.stopping.is_set():
                key = self.frames % KEYFRAME_EVERY == 0
                self._send(4, 8, b"\xaf\x01" + bytes(200), self.t, 1)
                self._send(4, 9, (b"\x17" if key else b"\x27") + b"\x01\x00\x00\x00" + os.urandom(8) + bytes(self.size * (3 if key else 1)), self.t, 1)
                self.frames += 1; self.t = first + self.frames * 1000 // 30
                time.sleep(max(0, began + self.frames / 30 - time.time()))
            self._send(3, 20, _str("FCUnpublish") + _num(6) + b"\x05" + _str(self.key)); self._send(3, 20, _str("deleteStream") + _num(7) + b"\x05" + _num(1))
            time.sleep(0.2); self.c.close()
        except OSError: self.gone.set()
    def _listen(self, f):
        try:
            while True:
                d = f.read1(65536)
                if not d: break
                if b"Publish.Start" in d: self.live.set()
                if b"Publish.BadName" in d: self.refused.set()
        except (OSError, ValueError): pass
        self.gone.set()
    def stop(self): self.stopping.set()
    def crash(self):
        try: self.c.shutdown(socket.SHUT_RDWR)
        except OSError: pass
