#!/usr/bin/env python3
"""PMRP/1 test sender: a stand-in for ParticleMapper Studio.

Streams an ffmpeg test pattern (libx264, zero-latency settings) to every receiver that connects,
using the same protocol as Studio. Use it to try the Android receiver on a projector before the
Mac app is built, or to compare a projector's behaviour with a known-good stream.

    python3 tools/pm_testsender.py                       # 1080p60, 8 Mbit/s, port 47800
    python3 tools/pm_testsender.py --size 1280x720 --fps 30 --bitrate 4000

No Bonjour here (standard library only): on the receiver choose Settings → Studio address and
enter this computer's IP. Needs ffmpeg with libx264 on PATH.

Differences from Studio (by design, documented in docs/STATUS.md): software x264 encoder,
keyframe every second instead of on demand, capture time = when the encoded frame left ffmpeg.
"""
from __future__ import annotations

import argparse
import json
import os
import queue
import socket
import subprocess
import sys
import threading
import time
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pm_protocol as P  # noqa: E402


class StudioState:
    def __init__(self, path: str):
        self.path = path
        self.lock = threading.Lock()
        try:
            with open(path) as f:
                d = json.load(f)
        except (OSError, ValueError):
            d = {}
        self.studio_id = d.get("studioId") or str(uuid.uuid4())
        self.tokens: dict[str, str] = d.get("tokens", {})
        self.save()

    def save(self):
        with self.lock:
            tmp = self.path + ".tmp"
            with open(tmp, "w") as f:
                json.dump({"studioId": self.studio_id, "tokens": self.tokens}, f, indent=1)
            os.chmod(tmp, 0o600)
            os.replace(tmp, self.path)


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


class ReceiverSession:
    def __init__(self, sock: socket.socket, addr, args, state: StudioState, stream_id: int):
        self.sock, self.addr, self.args, self.state = sock, addr, args, state
        self.stream_id = stream_id
        self.write_lock = threading.Lock()
        self.alive = True
        self.name = "?"
        self.sent = 0
        self.dropped = 0
        self.last_heard = time.monotonic()
        self.ffmpeg: subprocess.Popen | None = None

    def send(self, data: bytes):
        with self.write_lock:
            self.sock.sendall(data)

    # --- authentication ---
    def authenticate(self, hello: dict) -> bool:
        device_id = str(hello.get("deviceId", ""))
        if not device_id:
            return False
        method = "token" if device_id in self.state.tokens else "pin"
        while True:
            nonce_s = P.new_nonce()
            self.send(P.encode_json(P.CHALLENGE, {"studioId": self.state.studio_id,
                                                   "studioName": self.args.name,
                                                   "nonce": nonce_s.hex(), "method": method}))
            t, payload = self._read_until({P.AUTH})
            auth = P.parse_json(payload)
            nonce_r = bytes.fromhex(auth.get("nonce", ""))
            proof = bytes.fromhex(auth.get("proof", ""))
            got = auth.get("method")
            if got == "none" or (method == "token" and got != "token"):
                self.state.tokens.pop(device_id, None); self.state.save()
                method = "pin"
                continue
            if method == "token":
                token = bytes.fromhex(self.state.tokens[device_id])
                if P.eq(proof, P.token_receiver_proof(token, nonce_s, device_id)):
                    self.send(P.encode_json(P.AUTH_RESULT, {
                        "ok": True, "method": "token",
                        "proof": P.token_studio_proof(token, nonce_r, self.state.studio_id).hex()}))
                    return True
                log(f"{self.name}: token proof failed; falling back to PIN pairing")
                method = "pin"
                continue
            # PIN method
            for attempt in range(5):
                pin = self.args.pin or input(f"Enter the PIN shown on '{self.name}': ").strip()
                key = P.pin_key(pin, nonce_s, nonce_r)
                if P.eq(proof, P.pin_receiver_proof(key, device_id)):
                    token = P.new_nonce()
                    self.state.tokens[device_id] = token.hex(); self.state.save()
                    self.send(P.encode_json(P.AUTH_RESULT, {
                        "ok": True, "method": "pin",
                        "proof": P.pin_studio_proof(key, self.state.studio_id).hex(),
                        "token": P.wrap_token(key, token).hex()}))
                    log(f"paired with {self.name} ({device_id})")
                    return True
                log("wrong PIN")
                if self.args.pin:
                    break
            self.send(P.encode_json(P.AUTH_RESULT, {"ok": False, "reason": "too_many_attempts"}))
            return False

    def _read_until(self, wanted: set[int]) -> tuple[int, bytes]:
        while True:
            t, payload = P.read_message(self.sock)
            if t in wanted:
                return t, payload
            if t == P.PING:
                self._pong(payload)
            elif t == P.BYE:
                raise ConnectionError("receiver said bye")

    def _pong(self, payload: bytes):
        t1 = P.now_us()
        (t0,) = __import__("struct").unpack(">Q", payload[:8])
        self.send(P.encode_pong(t0, t1, P.now_us()))

    # --- running ---
    def run(self):
        try:
            self.sock.settimeout(10)
            t, payload = P.read_message(self.sock)
            if t != P.HELLO:
                return
            hello = P.parse_json(payload)
            self.name = hello.get("name", "?")
            log(f"HELLO from {self.name} ({hello.get('manufacturer')} {hello.get('model')}) at {self.addr[0]}")
            for d in hello.get("decoders", []):
                log(f"  decoder {d}")
            self.sock.settimeout(None if not self.args.pin else 10)
            if not self.authenticate(hello):
                return
            self.sock.settimeout(None)
            threading.Thread(target=self.reader, daemon=True).start()
            self.stream()
        except (ConnectionError, OSError, ValueError, P.ProtocolError) as e:
            log(f"{self.name}: {e}")
        finally:
            self.alive = False
            if self.ffmpeg:
                self.ffmpeg.kill()
            try:
                self.sock.close()
            except OSError:
                pass
            log(f"{self.name}: closed (sent {self.sent} frames, dropped {self.dropped})")

    def reader(self):
        try:
            while self.alive:
                t, payload = P.read_message(self.sock)
                self.last_heard = time.monotonic()
                if t == P.PING:
                    self._pong(payload)
                elif t == P.STATS and not self.args.quiet:
                    s = P.parse_json(payload)
                    lat = s.get("latencyMs", {})
                    log(f"{self.name}: recv {s.get('fps', {}).get('recv', 0):.0f} fps, "
                        f"render {s.get('fps', {}).get('render', 0):.0f} fps, "
                        f"net {lat.get('network', 0):.1f} ms, e2e {lat.get('endToEnd', 0):.1f} ms, "
                        f"rtt {s.get('clock', {}).get('rttUs', 0) / 1000:.1f} ms, "
                        f"dropped {s.get('dropped', 0)}, {s.get('kbps', 0)} kbit/s")
                elif t == P.KEYFRAME_REQUEST:
                    log(f"{self.name}: keyframe requested ({P.parse_json(payload).get('reason')}); "
                        "next one within 1 s (ffmpeg GOP)")
                elif t == P.INFO:
                    self.name = P.parse_json(payload).get("name", self.name)
                elif t == P.BYE:
                    break
        except (ConnectionError, OSError, P.ProtocolError):
            pass
        self.alive = False

    def stream(self):
        a = self.args
        w, h = (int(x) for x in a.size.split("x"))
        self.send(P.encode_json(P.STREAM_START, {
            "streamId": self.stream_id, "codec": "h264", "width": w, "height": h, "fps": a.fps,
            "bitrateKbps": a.bitrate, "latencyMode": a.latency_mode,
            "targetDelayMs": a.target_delay, "displayLatencyMs": 0}))
        cmd = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-re", "-f", "lavfi",
               "-i", f"{a.pattern}=size={w}x{h}:rate={a.fps}",
               "-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency",
               "-profile:v", "high", "-pix_fmt", "yuv420p", "-bf", "0", "-g", str(a.fps),
               "-b:v", f"{a.bitrate}k", "-maxrate", f"{a.bitrate}k",
               "-bufsize", f"{max(1, a.bitrate * 2 // a.fps)}k",
               "-x264-params", "aud=1:repeat-headers=1", "-f", "h264", "-"]
        self.ffmpeg = subprocess.Popen(cmd, stdout=subprocess.PIPE)
        q: queue.Queue = queue.Queue(maxsize=a.max_queue)
        threading.Thread(target=self.writer, args=(q,), daemon=True).start()
        waiting_for_key = False
        frame_number = 0
        for au in access_units(self.ffmpeg.stdout):
            if not self.alive:
                break
            nals = P.split_nals(au)
            types = {P.h264_nal_type(n) for n in nals}
            key = 5 in types
            flags = (P.FLAG_KEYFRAME if key else 0) | (P.FLAG_PARAMETER_SETS if 7 in types else 0)
            body = b"".join(b"\x00\x00\x00\x01" + n for n in nals if P.h264_nal_type(n) != 9)
            frame_number += 1
            if waiting_for_key and not key:
                self.dropped += 1
                continue
            msg = P.encode_video(self.stream_id, frame_number, P.now_us(), flags, P.CODEC_H264, body)
            try:
                q.put_nowait(msg)
                waiting_for_key = False
            except queue.Full:
                self.dropped += 1
                waiting_for_key = True
            if a.frames and frame_number >= a.frames:
                break
        q.put(None)
        # let the queue drain before closing
        deadline = time.monotonic() + 3
        while self.alive and not q.empty() and time.monotonic() < deadline:
            time.sleep(0.01)
        if a.frames:
            try:
                self.send(P.encode_json(P.BYE, {"reason": "done"}))
            except OSError:
                pass
            time.sleep(0.2)

    def writer(self, q: queue.Queue):
        try:
            while self.alive:
                msg = q.get()
                if msg is None:
                    return
                self.send(msg)
                self.sent += 1
        except OSError:
            self.alive = False


def access_units(stream):
    """Split ffmpeg's Annex-B output into access units at each access unit delimiter (AUD)."""
    buf = b""
    marker = b"\x00\x00\x01\x09"
    while True:
        chunk = stream.read1(1 << 16) if hasattr(stream, "read1") else stream.read(4096)
        if not chunk:
            if buf:
                yield buf
            return
        buf += chunk
        while True:
            first = buf.find(marker)
            if first < 0:
                break
            nxt = buf.find(marker, first + 4)
            if nxt < 0:
                break
            start = first - 1 if first > 0 and buf[first - 1] == 0 else first
            end = nxt - 1 if buf[nxt - 1] == 0 else nxt
            yield buf[start:end]
            buf = buf[end:]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", type=int, default=P.DEFAULT_PORT)
    ap.add_argument("--name", default="PM Test Sender")
    ap.add_argument("--size", default="1920x1080")
    ap.add_argument("--fps", type=int, default=60)
    ap.add_argument("--bitrate", type=int, default=8000, help="kbit/s")
    ap.add_argument("--pattern", default="testsrc", help="ffmpeg lavfi source: testsrc, testsrc2, smptebars, ...")
    ap.add_argument("--latency-mode", choices=["asap", "synced"], default="asap")
    ap.add_argument("--target-delay", type=int, default=100, help="ms, for synced mode")
    ap.add_argument("--max-queue", type=int, default=2, help="unsent frames allowed before dropping")
    ap.add_argument("--pin", help="non-interactive PIN (tests); otherwise you are asked")
    ap.add_argument("--state", default=os.path.join(P.default_state_dir(), "testsender.json"))
    ap.add_argument("--frames", type=int, default=0, help="stop each stream after N frames (tests)")
    ap.add_argument("--once", action="store_true", help="exit after the first session ends (tests)")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args()

    state = StudioState(args.state)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("0.0.0.0", args.port))
    srv.listen()
    log(f"'{args.name}' ({state.studio_id}) listening on port {args.port}")
    stream_id = 0
    while True:
        sock, addr = srv.accept()
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        stream_id += 1
        session = ReceiverSession(sock, addr, args, state, stream_id)
        if args.once:
            session.run()
            return
        threading.Thread(target=session.run, daemon=True).start()


if __name__ == "__main__":
    main()
