"""PMRP/1 reference implementation (see docs/PROTOCOL.md).

Pure standard library. Used by the test sender, the fake receiver and the protocol tests, and
as the source of truth for protocol/test-vectors.json.
"""
from __future__ import annotations

import hashlib
import hmac
import json
import os
import secrets
import socket
import struct
import time

PROTO_VERSION = 1
DEFAULT_PORT = 47800
SERVICE_TYPE = "_pmstudio._tcp"
MAX_MESSAGE = 16 * 1024 * 1024

HELLO = 0x01
CHALLENGE = 0x02
AUTH = 0x03
AUTH_RESULT = 0x04
STREAM_START = 0x10
STREAM_STOP = 0x11
VIDEO = 0x12
KEYFRAME_REQUEST = 0x13
FRAME_ACK = 0x14
PING = 0x20
PONG = 0x21
STATS = 0x30
COMMAND = 0x40
INFO = 0x41
BYE = 0x7F

NAMES = {v: k for k, v in dict(globals()).items() if isinstance(v, int) and k.isupper()
         and k not in ("PROTO_VERSION", "DEFAULT_PORT", "MAX_MESSAGE")}

FLAG_KEYFRAME = 0x01
FLAG_PARAMETER_SETS = 0x02
CODEC_H264 = 1
CODEC_HEVC = 2

VIDEO_HEADER = struct.Struct(">IIQBBH")  # 20 bytes
assert VIDEO_HEADER.size == 20


def now_us() -> int:
    """Monotonic microseconds (the 'studio clock' / 'receiver clock' of this process)."""
    return time.monotonic_ns() // 1000


# --- framing -----------------------------------------------------------------------------

def encode(msg_type: int, payload: bytes = b"") -> bytes:
    return struct.pack(">IB", 1 + len(payload), msg_type) + payload


def encode_json(msg_type: int, obj: dict) -> bytes:
    return encode(msg_type, json.dumps(obj, separators=(",", ":")).encode("utf-8"))


class ProtocolError(Exception):
    pass


def read_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("connection closed")
        buf += chunk
    return bytes(buf)


def read_message(sock: socket.socket) -> tuple[int, bytes]:
    (length,) = struct.unpack(">I", read_exact(sock, 4))
    if length < 1 or length > MAX_MESSAGE:
        raise ProtocolError(f"bad length {length}")
    body = read_exact(sock, length)
    return body[0], body[1:]


def parse_json(payload: bytes) -> dict:
    obj = json.loads(payload.decode("utf-8"))
    if not isinstance(obj, dict):
        raise ProtocolError("JSON payload is not an object")
    return obj


# --- binary messages ---------------------------------------------------------------------

def encode_ping(t0: int) -> bytes:
    return encode(PING, struct.pack(">Q", t0))


def encode_pong(t0: int, t1: int, t2: int) -> bytes:
    return encode(PONG, struct.pack(">QQQ", t0, t1, t2))


def encode_frame_ack(stream_id: int, frame_number: int) -> bytes:
    return encode(FRAME_ACK, struct.pack(">II", stream_id, frame_number))


def encode_video(stream_id: int, frame_number: int, capture_us: int, flags: int, codec: int,
                 access_unit: bytes) -> bytes:
    return encode(VIDEO, VIDEO_HEADER.pack(stream_id, frame_number, capture_us, flags, codec, 0) + access_unit)


def decode_video(payload: bytes) -> dict:
    if len(payload) < VIDEO_HEADER.size:
        raise ProtocolError("short VIDEO payload")
    sid, fn, cap, flags, codec, _ = VIDEO_HEADER.unpack_from(payload)
    return {"streamId": sid, "frameNumber": fn, "captureTimeUs": cap, "flags": flags,
            "codec": codec, "data": payload[VIDEO_HEADER.size:]}


# --- pairing crypto ----------------------------------------------------------------------

def _mac(key: bytes, *parts: bytes) -> bytes:
    return hmac.new(key, b"".join(parts), hashlib.sha256).digest()


def pin_key(pin: str, nonce_s: bytes, nonce_r: bytes) -> bytes:
    return _mac(pin.encode("ascii"), b"PM1-PIN", nonce_s, nonce_r)


def pin_receiver_proof(key: bytes, device_id: str) -> bytes:
    return _mac(key, b"PM1-R", device_id.encode())


def pin_studio_proof(key: bytes, studio_id: str) -> bytes:
    return _mac(key, b"PM1-S", studio_id.encode())


def wrap_token(key: bytes, token: bytes) -> bytes:
    pad = _mac(key, b"PM1-WRAP")
    return bytes(a ^ b for a, b in zip(token, pad))


unwrap_token = wrap_token  # XOR is its own inverse


def token_receiver_proof(token: bytes, nonce_s: bytes, device_id: str) -> bytes:
    return _mac(token, b"PM1-TOKEN", nonce_s, device_id.encode())


def token_studio_proof(token: bytes, nonce_r: bytes, studio_id: str) -> bytes:
    return _mac(token, b"PM1-TOKEN-S", nonce_r, studio_id.encode())


def new_nonce() -> bytes:
    return secrets.token_bytes(32)


def new_pin() -> str:
    return f"{secrets.randbelow(1_000_000):06d}"


def eq(a: bytes, b: bytes) -> bool:
    return hmac.compare_digest(a, b)


# --- clock sync --------------------------------------------------------------------------

class ClockSync:
    """Receiver-side NTP-style offset estimate: keeps the lowest-RTT of the last 16 samples."""

    def __init__(self, window: int = 16):
        self.window = window
        self.samples: list[tuple[int, int]] = []  # (rtt, offset)

    def add(self, t0: int, t1: int, t2: int, t3: int) -> None:
        rtt = (t3 - t0) - (t2 - t1)
        offset = ((t1 - t0) + (t2 - t3)) // 2
        if rtt < 0:
            return
        self.samples.append((rtt, offset))
        del self.samples[:-self.window]

    @property
    def synced(self) -> bool:
        return bool(self.samples)

    @property
    def best(self) -> tuple[int, int]:
        return min(self.samples) if self.samples else (0, 0)

    @property
    def offset_us(self) -> int:
        return self.best[1]

    @property
    def rtt_us(self) -> int:
        return self.best[0]


# --- Annex-B -----------------------------------------------------------------------------

def split_nals(data: bytes) -> list[bytes]:
    """NAL units (without start codes) of an Annex-B byte string."""
    out, i, n = [], 0, len(data)
    starts = []
    while i + 3 <= n:
        if data[i] == 0 and data[i + 1] == 0 and data[i + 2] == 1:
            starts.append((i, i + 3))
            i += 3
        else:
            i += 1
    for k, (s, body) in enumerate(starts):
        end = starts[k + 1][0] if k + 1 < len(starts) else n
        # a 4-byte start code leaves a trailing zero on the previous NAL
        nal = data[body:end]
        if k + 1 < len(starts):
            nal = nal.rstrip(b"\x00") if nal.endswith(b"\x00") else nal
        out.append(nal)
    return out


def h264_nal_type(nal: bytes) -> int:
    return nal[0] & 0x1F if nal else -1


def default_state_dir() -> str:
    d = os.path.join(os.path.expanduser("~"), ".particlemapper-tools")
    os.makedirs(d, exist_ok=True)
    return d
