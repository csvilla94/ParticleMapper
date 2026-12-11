#!/usr/bin/env python3
"""Writes protocol/test-vectors.json from the reference implementation (tools/pm_protocol.py).

The Swift (studio) and Kotlin (receiver) tests load that file and must produce identical bytes.
Regenerate only on a deliberate protocol change, and bump the protocol version when you do.
"""
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pm_protocol as P  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def build() -> dict:
    pin = "123456"
    nonce_s = bytes(range(0, 32))
    nonce_r = bytes(range(32, 64))
    token = bytes(range(64, 96))
    device_id, studio_id = "device-1", "studio-1"
    key = P.pin_key(pin, nonce_s, nonce_r)
    au = bytes.fromhex("0000000167640028acd940780227e5c044000003000400000300f03c60c658"
                       "0000000168ebe3cb22c0" "0000000165888404ff")
    return {
        "protocolVersion": P.PROTO_VERSION,
        "pairing": {
            "pin": pin, "nonceS": nonce_s.hex(), "nonceR": nonce_r.hex(), "token": token.hex(),
            "deviceId": device_id, "studioId": studio_id,
            "pinKey": key.hex(),
            "pinReceiverProof": P.pin_receiver_proof(key, device_id).hex(),
            "pinStudioProof": P.pin_studio_proof(key, studio_id).hex(),
            "wrappedToken": P.wrap_token(key, token).hex(),
            "tokenReceiverProof": P.token_receiver_proof(token, nonce_s, device_id).hex(),
            "tokenStudioProof": P.token_studio_proof(token, nonce_r, studio_id).hex(),
        },
        "messages": {
            "ping": {"t0": 1234567890123, "bytes": P.encode_ping(1234567890123).hex()},
            "pong": {"t0": 1, "t1": 2 ** 40, "t2": 2 ** 40 + 5, "bytes": P.encode_pong(1, 2 ** 40, 2 ** 40 + 5).hex()},
            "video": {"streamId": 7, "frameNumber": 4242, "captureTimeUs": 9876543210, "flags": 3,
                      "codec": 1, "accessUnit": au.hex(),
                      "bytes": P.encode_video(7, 4242, 9876543210, 3, 1, au).hex()},
            "frameAck": {"streamId": 7, "frameNumber": 4242, "bytes": P.encode_frame_ack(7, 4242).hex()},
            "keyframeRequest": {"json": {"reason": "start"},
                                "bytes": P.encode_json(P.KEYFRAME_REQUEST, {"reason": "start"}).hex()},
        },
        "annexB": {"accessUnit": au.hex(), "nalTypes": [P.h264_nal_type(n) for n in P.split_nals(au)]},
        "clockSync": {
            "samples": [[1000, 501000, 501010, 1030], [2000, 502100, 502110, 2100], [3000, 503005, 503015, 3020]],
            "expectedRttUs": 10, "expectedOffsetUs": 500000,
        },
    }


if __name__ == "__main__":
    path = os.path.join(ROOT, "protocol", "test-vectors.json")
    with open(path, "w") as f:
        json.dump(build(), f, indent=2)
        f.write("\n")
    print("wrote", path)
