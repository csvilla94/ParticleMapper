#!/usr/bin/env python3
"""PMRP/1 fake receiver: a stand-in projector for testing Studio (or the test sender).

Connects, pairs (prints the PIN to type into Studio), keeps the clock in sync, checks every video
frame (header, Annex-B start codes, frame-number gaps, keyframes carry SPS/PPS), reports STATS
like the Android receiver, and can save the stream to a .h264 file you can play with ffplay.

    python3 tools/pm_fakereceiver.py 127.0.0.1 --name "Fake 1" --duration 10 --dump out.h264

Exit code 0 when at least --expect-frames frames arrived and no protocol error happened.
"""
from __future__ import annotations

import argparse
import json
import os
import platform
import socket
import struct
import sys
import threading
import time
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pm_protocol as P  # noqa: E402


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


class FakeReceiver:
    def __init__(self, args):
        self.args = args
        self.state_path = args.state
        try:
            with open(self.state_path) as f:
                st = json.load(f)
        except (OSError, ValueError):
            st = {}
        self.device_id = args.device_id or st.get("deviceId") or str(uuid.uuid4())
        self.tokens: dict[str, str] = st.get("tokens", {})
        self.save()
        self.clock = P.ClockSync()
        self.write_lock = threading.Lock()
        self.alive = True
        self.errors: list[str] = []
        self.frames = 0
        self.keyframes = 0
        self.gaps = 0
        self.bytes = 0
        self.last_frame_number = None
        self.net_ms: list[float] = []
        self.window = {"frames": 0, "bytes": 0, "net": []}
        self.stream_start = None
        self.commands: list[dict] = []
        self.dump = open(args.dump, "wb") if args.dump else None

    def save(self):
        with open(self.state_path, "w") as f:
            json.dump({"deviceId": self.device_id, "tokens": self.tokens}, f, indent=1)

    def send(self, data: bytes):
        with self.write_lock:
            self.sock.sendall(data)

    def hello(self) -> dict:
        return {"proto": P.PROTO_VERSION, "deviceId": self.device_id, "name": self.args.name,
                "model": "pm_fakereceiver", "manufacturer": platform.system(), "app": "tools",
                "sdk": 0, "display": {"width": 1920, "height": 1080, "refreshHz": 60},
                "decoders": [{"codec": "h264", "name": "none (validates only)", "hardware": False,
                              "lowLatency": False, "maxWidth": 3840, "maxHeight": 2160,
                              "fps1080": 60, "fps2160": 60}],
                "pairedStudios": list(self.tokens)}

    def authenticate(self):
        self.send(P.encode_json(P.HELLO, self.hello()))
        nonce_r = P.new_nonce()
        pending = None  # (method, studio_id, nonce_s, pin_key)
        while True:
            t, payload = P.read_message(self.sock)
            if t == P.CHALLENGE:
                c = P.parse_json(payload)
                studio_id, nonce_s, method = c["studioId"], bytes.fromhex(c["nonce"]), c["method"]
                log(f"challenge from '{c.get('studioName')}' ({studio_id}): {method}")
                if method == "token" and studio_id in self.tokens:
                    token = bytes.fromhex(self.tokens[studio_id])
                    proof = P.token_receiver_proof(token, nonce_s, self.device_id)
                    pending = ("token", studio_id, nonce_s, None)
                    self.send(P.encode_json(P.AUTH, {"method": "token", "nonce": nonce_r.hex(), "proof": proof.hex()}))
                elif method == "token":
                    self.send(P.encode_json(P.AUTH, {"method": "none", "nonce": nonce_r.hex(), "proof": ""}))
                else:
                    pin = self.args.fixed_pin or P.new_pin()
                    log(f"*** PAIRING PIN for '{self.args.name}': {pin[:3]} {pin[3:]} ***")
                    key = P.pin_key(pin, nonce_s, nonce_r)
                    pending = ("pin", studio_id, nonce_s, key)
                    self.send(P.encode_json(P.AUTH, {"method": "pin", "nonce": nonce_r.hex(),
                                                     "proof": P.pin_receiver_proof(key, self.device_id).hex()}))
            elif t == P.AUTH_RESULT:
                r = P.parse_json(payload)
                if not r.get("ok"):
                    raise P.ProtocolError(f"studio refused: {r.get('reason')}")
                method, studio_id, nonce_s, key = pending
                proof = bytes.fromhex(r["proof"])
                if method == "token":
                    token = bytes.fromhex(self.tokens[studio_id])
                    if not P.eq(proof, P.token_studio_proof(token, nonce_r, studio_id)):
                        raise P.ProtocolError("studio failed the token proof (impostor?)")
                else:
                    if not P.eq(proof, P.pin_studio_proof(key, studio_id)):
                        raise P.ProtocolError("studio failed the PIN proof (impostor?)")
                    self.tokens[studio_id] = P.unwrap_token(key, bytes.fromhex(r["token"])).hex()
                    self.save()
                log(f"authenticated ({method})")
                self.auth_method = method
                return
            elif t == P.PONG:
                self.on_pong(payload)

    def on_pong(self, payload: bytes):
        t3 = P.now_us()
        t0, t1, t2 = struct.unpack(">QQQ", payload[:24])
        self.clock.add(t0, t1, t2, t3)

    def pinger(self):
        start = time.monotonic()
        while self.alive:
            try:
                self.send(P.encode_ping(P.now_us()))
            except OSError:
                return
            time.sleep(0.25 if time.monotonic() - start < 3 else 1.0)

    def stats_loop(self):
        while self.alive:
            time.sleep(1)
            w, self.window = self.window, {"frames": 0, "bytes": 0, "net": []}
            net = sum(w["net"]) / len(w["net"]) if w["net"] else 0
            s = {"t": P.now_us(), "received": self.frames, "decoded": 0, "rendered": 0,
                 "dropped": self.gaps, "late": 0, "keyframeRequests": 0,
                 "fps": {"recv": w["frames"], "decode": 0, "render": 0},
                 "kbps": w["bytes"] * 8 // 1000,
                 "latencyMs": {"network": round(net, 2), "decode": 0, "endToEnd": 0, "endToEndMax": 0},
                 "queue": 0, "clock": {"offsetUs": self.clock.offset_us, "rttUs": self.clock.rtt_us,
                                        "synced": self.clock.synced},
                 "decoder": "none"}
            if not self.args.quiet:
                log(f"{w['frames']} fps, {s['kbps']} kbit/s, network {net:.1f} ms, "
                    f"rtt {self.clock.rtt_us / 1000:.2f} ms, gaps {self.gaps}")
            try:
                self.send(P.encode_json(P.STATS, s))
            except OSError:
                return

    def on_video(self, payload: bytes):
        arrival = P.now_us()
        v = P.decode_video(payload)
        self.send(P.encode_frame_ack(v["streamId"], v["frameNumber"]))
        data = v["data"]
        if not (data.startswith(b"\x00\x00\x00\x01") or data.startswith(b"\x00\x00\x01")):
            self.errors.append(f"frame {v['frameNumber']}: no Annex-B start code")
        nal_types = {P.h264_nal_type(n) for n in P.split_nals(data)}
        is_key = bool(v["flags"] & P.FLAG_KEYFRAME)
        if is_key != (5 in nal_types):
            self.errors.append(f"frame {v['frameNumber']}: keyframe flag {is_key} but NAL types {nal_types}")
        if is_key and not {7, 8} <= nal_types:
            self.errors.append(f"frame {v['frameNumber']}: keyframe without SPS/PPS")
        if self.frames == 0 and not is_key:
            self.errors.append("first frame is not a keyframe")
        if self.last_frame_number is not None and v["frameNumber"] != self.last_frame_number + 1:
            gap = v["frameNumber"] - self.last_frame_number - 1
            self.gaps += max(gap, 0)
            if not is_key:
                self.errors.append(f"frame {v['frameNumber']}: gap of {gap} not followed by a keyframe")
        self.last_frame_number = v["frameNumber"]
        self.frames += 1
        self.keyframes += is_key
        self.bytes += len(data)
        if self.clock.synced:
            net = (arrival + self.clock.offset_us - v["captureTimeUs"]) / 1000
            self.net_ms.append(net)
            self.window["net"].append(net)
        self.window["frames"] += 1
        self.window["bytes"] += len(data)
        if self.dump:
            self.dump.write(data)

    def run(self) -> int:
        a = self.args
        self.sock = socket.create_connection((a.host, a.port), timeout=10)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        log(f"connected to {a.host}:{a.port} as '{a.name}' ({self.device_id})")
        try:
            self.authenticate()
        except (P.ProtocolError, ConnectionError, OSError) as e:
            log(f"authentication failed: {e}")
            return 2
        self.sock.settimeout(5)
        threading.Thread(target=self.pinger, daemon=True).start()
        threading.Thread(target=self.stats_loop, daemon=True).start()
        deadline = time.monotonic() + a.duration if a.duration else None
        try:
            while deadline is None or time.monotonic() < deadline:
                t, payload = P.read_message(self.sock)
                if t == P.VIDEO:
                    self.on_video(payload)
                elif t == P.PONG:
                    self.on_pong(payload)
                elif t == P.STREAM_START:
                    self.stream_start = P.parse_json(payload)
                    log(f"stream start {self.stream_start}")
                    self.send(P.encode_json(P.KEYFRAME_REQUEST, {"reason": "start"}))
                elif t == P.COMMAND:
                    c = P.parse_json(payload)
                    self.commands.append(c)
                    log(f"command {c}")
                elif t == P.BYE:
                    log(f"bye: {P.parse_json(payload).get('reason')}")
                    break
        except socket.timeout:
            self.errors.append("no message from the studio for 5 s")
        except (ConnectionError, OSError, P.ProtocolError) as e:
            self.errors.append(str(e))
        self.alive = False
        try:
            self.send(P.encode_json(P.BYE, {"reason": "done"}))
        except OSError:
            pass
        self.sock.close()
        if self.dump:
            self.dump.close()
        nets = sorted(self.net_ms)
        summary = {"frames": self.frames, "keyframes": self.keyframes, "gaps": self.gaps,
                   "auth": getattr(self, "auth_method", None),
                   "networkMsMedian": nets[len(nets) // 2] if nets else None,
                   "networkMsP95": nets[int(len(nets) * 0.95)] if nets else None,
                   "rttMs": self.clock.rtt_us / 1000, "errors": self.errors[:10]}
        print(json.dumps(summary), flush=True)
        return 0 if self.frames >= a.expect_frames and not self.errors else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("host")
    ap.add_argument("--port", type=int, default=P.DEFAULT_PORT)
    ap.add_argument("--name", default="Fake Receiver")
    ap.add_argument("--device-id")
    ap.add_argument("--fixed-pin", help="use this PIN instead of a random one (tests)")
    ap.add_argument("--duration", type=float, default=0, help="seconds; 0 = until the studio says bye")
    ap.add_argument("--dump", help="write the received H.264 stream to this file")
    ap.add_argument("--expect-frames", type=int, default=1)
    ap.add_argument("--state", default=os.path.join(P.default_state_dir(), "fakereceiver.json"))
    ap.add_argument("--quiet", action="store_true")
    sys.exit(FakeReceiver(ap.parse_args()).run())


if __name__ == "__main__":
    main()
