# ParticleMapper Receiver Protocol, version 1 (PMRP/1)

Status: **implemented** in Studio (Swift), Receiver (Kotlin) and the Python reference tools
(`tools/pm_protocol.py`). Byte-level test vectors: `protocol/test-vectors.json`, checked by
all three implementations' tests.

PMRP/1 is a small, private, local-network protocol. One TCP connection per receiver carries
both control messages and video. The transport is behind an interface on both ends
(see `docs/decisions/ADR-002-transport.md`), so a UDP video path can be added later without
changing the control messages.

## 1. Discovery

- Studio listens on TCP **47800** (falls back to any free port if taken) and advertises it with
  Bonjour / mDNS / DNS-SD as service type **`_pmstudio._tcp`**.
- TXT record: `id=<studioId>` (UUID), `v=1`, `name=<studio name>`.
- The receiver browses with Android `NsdManager`. If several studios are visible it prefers one it
  has paired with before. A manually entered `host[:port]` overrides discovery.
- The **receiver connects to the studio**, never the other way round. This keeps the receiver free
  of listening sockets and lets one studio serve any number of receivers.

## 2. Framing

Every message, in both directions:

```
u32  length   big-endian, = 1 + payload length (so never 0); maximum 16 MiB
u8   type
...  payload  (length - 1 bytes)
```

Control payloads are UTF-8 JSON objects. `PING`, `PONG` and `VIDEO` are binary. Unknown message
types must be ignored (forward compatibility). Unknown JSON keys must be ignored.

| Type | Name | Direction | Payload |
|---|---|---|---|
| 0x01 | HELLO | R → S | JSON |
| 0x02 | CHALLENGE | S → R | JSON |
| 0x03 | AUTH | R → S | JSON |
| 0x04 | AUTH_RESULT | S → R | JSON |
| 0x10 | STREAM_START | S → R | JSON |
| 0x11 | STREAM_STOP | S → R | JSON `{}` |
| 0x12 | VIDEO | S → R | binary |
| 0x13 | KEYFRAME_REQUEST | R → S | JSON `{"reason": "..."}` |
| 0x14 | FRAME_ACK | R → S | binary |
| 0x20 | PING | R → S | binary |
| 0x21 | PONG | S → R | binary |
| 0x30 | STATS | R → S | JSON |
| 0x40 | COMMAND | S → R | JSON |
| 0x41 | INFO | R → S | JSON |
| 0x7F | BYE | either | JSON `{"reason": "..."}` |

Before authentication succeeds, the studio accepts only HELLO, AUTH, PING and BYE; anything else
closes the connection. The receiver ignores everything except CHALLENGE, AUTH_RESULT, PONG and BYE
before it has verified the studio (§4).

## 3. Handshake

```
R → S  HELLO        {"proto":1, "deviceId", "name", "model", "manufacturer", "app", "sdk",
                     "display": {"width","height","refreshHz"},
                     "decoders": [ {"codec":"h264"|"hevc", "name", "hardware", "lowLatency",
                                    "maxWidth", "maxHeight", "fps1080", "fps2160"} ],
                     "pairedStudios": ["<studioId>", ...]}
S → R  CHALLENGE    {"studioId", "studioName", "nonce": <hex 32 bytes>, "method": "token"|"pin"}
R → S  AUTH         {"method": "token"|"pin"|"none", "nonce": <hex 32 bytes>, "proof": <hex>}
S → R  AUTH_RESULT  {"ok": true, "method", "proof": <hex>, "token": <hex, pin method only>}
                 or {"ok": false, "reason": "bad_token"|"too_many_attempts"|"rejected"}
```

- `fps1080` / `fps2160`: highest of 60/50/30/25/24 the decoder reports it can do at 1920×1080 /
  3840×2160 (`VideoCapabilities.areSizeAndRateSupported`), 0 if none. These are **claims made by
  the device's codec list**, not measurements.
- The studio picks `method = "token"` if it has a stored token for `deviceId`, else `"pin"`.
- If the receiver gets `"token"` but holds no token for that studio, it answers `{"method":"none"}`.
  The studio then forgets its token and sends a fresh CHALLENGE with `"pin"`.
- A failed token proof makes the studio send a fresh `"pin"` CHALLENGE. The studio may send a new
  CHALLENGE at any time before a successful AUTH_RESULT; the receiver always answers the latest.
- On a `"pin"` challenge the receiver generates a random 6-digit PIN, shows it full-screen, and
  sends its AUTH immediately. The studio operator types the PIN shown on the projector; the studio
  checks the receiver's proof against it. Up to 5 wrong entries per challenge, then
  `too_many_attempts` and the connection closes.

## 4. Pairing cryptography

All MACs are HMAC-SHA256. `||` is byte concatenation. IDs are their ASCII bytes. Nonces are the
raw 32 bytes (hex in JSON, lowercase).

PIN method:
```
pinKey       = HMAC(key = ASCII(pin), msg = "PM1-PIN" || nonceS || nonceR)
receiverProof= HMAC(pinKey, "PM1-R" || deviceId)            (sent in AUTH)
studioProof  = HMAC(pinKey, "PM1-S" || studioId)            (sent in AUTH_RESULT)
wrap         = HMAC(pinKey, "PM1-WRAP")
token        = 32 random bytes chosen by the studio
AUTH_RESULT.token = token XOR wrap
```
The receiver verifies `studioProof` before accepting the token; a mismatch means the studio did not
know the PIN, and the receiver disconnects.

Token method (every later connection):
```
receiverProof = HMAC(token, "PM1-TOKEN" || nonceS || deviceId)
studioProof   = HMAC(token, "PM1-TOKEN-S" || nonceR || studioId)
```
Both sides verify the other's proof, so neither a fake studio nor a fake receiver gets through.

**Threat model (honest):** this authenticates both ends and stops casual hijacking on a shared
network (another laptop cannot push video to your projectors, and a fake "studio" cannot pair with
a projector already paired to yours). It does **not** encrypt video or control traffic, and a
6-digit PIN exchange recorded by an eavesdropper can be brute-forced offline. Pair on a network you
trust. Encrypted transport (TLS-PSK or a PAKE such as SPAKE2) is planned for Phase 6.

## 5. Streaming

```
S → R  STREAM_START {"streamId", "codec":"h264", "width", "height", "fps", "bitrateKbps",
                     "latencyMode":"asap"|"synced", "targetDelayMs", "displayLatencyMs"}
S → R  VIDEO        (binary, below)
R → S  KEYFRAME_REQUEST {"reason"}
R → S  FRAME_ACK    (binary: u32 streamId, u32 frameNumber), sent as each VIDEO message arrives
S → R  STREAM_STOP  {}
```

VIDEO payload, big-endian, 20-byte header followed by one access unit:
```
u32  streamId
u32  frameNumber        increments by 1 per encoded frame; gaps = frames the studio dropped
u64  captureTimeUs      studio clock (§6) when the source frame was taken
u8   flags              bit0 = keyframe (IDR), bit1 = contains parameter sets (SPS/PPS[/VPS])
u8   codec              1 = H.264, 2 = HEVC
u16  reserved (0)
...  Annex-B access unit (start codes 00 00 00 01), no B-frames
```

Rules:
- Every keyframe carries its parameter sets in-band (bit1 set), so a receiver can start or
  recover at any keyframe.
- The studio never sends a non-keyframe after it has dropped a frame for that receiver until the
  next keyframe (otherwise the decoder would show corruption). It forces a keyframe when it drops.
- Back-pressure: the receiver acknowledges every VIDEO message on arrival (FRAME_ACK). The studio
  allows at most a few unacknowledged frames per receiver (default 3, ≈ 50 ms at 60 fps). When the
  network cannot keep up it drops frames rather than letting latency grow inside socket buffers.
  An ACK covers all earlier frames (TCP keeps order). Unacknowledged frames older than 1 s stop
  counting, so lost ACKs cannot stall a stream. The ACK round trip is shown in Studio's diagnostics.
- The receiver requests a keyframe when it starts, after its decoder resets, and when it detects a
  gap in `frameNumber`.

## 6. Clocks and timing

- Studio clock: microseconds of a monotonic clock (`clock_gettime_nsec_np(CLOCK_UPTIME_RAW)` on
  macOS). Receiver clock: `System.nanoTime() / 1000` (the clock `MediaCodec` schedules with).
- The receiver sends `PING` (u64 t0, its clock) about every second (every 250 ms for the first
  3 s). The studio answers `PONG` (u64 t0, u64 t1 = studio receive time, u64 t2 = studio send time).
  With t3 = receiver receive time:
  ```
  rtt    = (t3 - t0) - (t2 - t1)
  offset = ((t1 - t0) + (t2 - t3)) / 2        studioTime ≈ receiverTime + offset
  ```
  The receiver uses the sample with the smallest rtt among the last 16 (Cristian/NTP style).
- If either side hears nothing for 5 s it closes the connection; the receiver reconnects with
  back-off (0.5, 1, 2, 4, 5 s, …).

Presentation (`latencyMode`):
- `asap`: show each frame as soon as it is decoded. Lowest latency, projectors not aligned.
- `synced`: show the frame at `captureTime + targetDelayMs - displayLatencyMs`, converted to the
  receiver clock, using `MediaCodec.releaseOutputBuffer(index, renderTimeNs)`. Every receiver
  showing frames captured at the same moment presents them at the same wall-clock moment, provided
  `targetDelayMs` exceeds each receiver's worst-case pipeline time. `displayLatencyMs` is the
  projector's own internal processing delay (measured per model, entered by the user) and is
  subtracted so its light leaves the lens on time. Frames that are already late are shown at once
  and counted as `late`.

## 7. Stats, commands, info

`STATS` (R → S, once per second):
```
{"t": <receiver us>, "received", "decoded", "rendered", "dropped", "late", "keyframeRequests",
 "fps": {"recv", "decode", "render"}, "kbps",
 "latencyMs": {"network", "decode", "endToEnd", "endToEndMax"},
 "queue": <AUs waiting for the decoder>,
 "clock": {"offsetUs", "rttUs", "synced"}, "decoder": "<codec name>"}
```
- `network`: arrival time (studio clock) − captureTime. Includes studio compositing, encoding,
  queueing and the network.
- `decode`: decoder output − arrival.
- `endToEnd`: time the frame was handed to the display (from `OnFrameRenderedListener`, on the
  studio clock) − captureTime. It does **not** include the projector's internal processing, which
  software cannot see; measure that with a camera (`docs/ROADMAP.md`, Phase 1 test procedure).
- Counters are cumulative since the connection opened; rates are over the last second.

`COMMAND` (S → R):
```
{"cmd":"blackout", "on": bool}
{"cmd":"identify", "seconds": n, "label": "2"}     flashes the name/label full-screen
{"cmd":"rename", "name": "..."}
{"cmd":"timing", "latencyMode", "targetDelayMs", "displayLatencyMs"}
```

`INFO` (R → S): `{"name": "..."}` when the name is changed on the projector itself.
