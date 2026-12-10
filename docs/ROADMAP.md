# Roadmap and acceptance criteria

A phase is done only when every criterion below is met **on the real hardware** (M3 Max,
XGIMI Go, JMGO N1S 4K, the show network) and the numbers are written into `docs/BENCHMARKS.md`.
"Measured" means measured, not estimated.

## Phase 1: proof of concept (current)

Build:
- Studio: Syphon source discovery, live preview, built-in test patterns (incl. a latency clock),
  per-screen pipeline (composite → NV12 → VideoToolbox H.264), Bonjour + TCP server, PIN pairing,
  stream one source to one receiver, per-receiver diagnostics, blackout and identify.
- Receiver APK: discovery, pairing, hardware decode, black fallback, reconnection, stats.
- Tools: test sender, fake receiver, protocol tests.

Acceptance:
1. Studio builds with `xcodegen generate && xcodebuild` with no errors; its tests pass.
2. Studio lists ParticleVJ's Syphon server within 2 s of ParticleVJ starting, and previews it the
   right way up (flip toggle verified against ParticleVJ's orientation).
3. The APK installs on **both** projectors by sideloading, launches from the TV home screen, and its
   "Decoder capabilities" screen is recorded in `docs/BENCHMARKS.md` for each.
4. Each projector discovers Studio automatically on the show network; manual IP also works.
5. Pairing with the PIN works; after a Studio restart and a projector reboot, it reconnects without
   a PIN (token) within 10 s.
6. ParticleVJ → Studio → one projector at 1080p60: receiver render fps ≥ 58 over a 10-minute run,
   dropped frames < 0.5 %, decoder reported as hardware.
7. Latency, measured two ways and both recorded:
   (a) software: receiver-reported `endToEnd` median and 95th percentile;
   (b) glass-to-glass: film the Mac's preview of the Latency Clock pattern and the projection
   together with a phone at 240 fps; difference of the displayed frame counters × 16.7 ms.
   Target < 100 ms (aspirational); the result is recorded whatever it is.
8. Unplugging Wi-Fi / quitting Studio turns the projection black within 5 s (no frozen frame);
   restoring it resumes without touching the projector.
9. Blackout and Identify act on the projector within 200 ms.

## Phase 2: multi-projector outputs

- Several screens, each with its own pipeline and encoder; mirror and independent modes.
- HEVC per receiver when its capability report and a test confirm hardware decoding.
- Resolution/fps defaults from the receiver's reported display mode; adaptive bitrate from
  receiver feedback (queue depth, drops).
- Connection management UI: rename, forget, reassign missing projectors.

Acceptance:
1. XGIMI and JMGO show **different** content simultaneously at 1080p60 for 30 minutes; each
   ≥ 58 fps render, < 0.5 % drops.
2. Encoder load measured: GPU and media-engine time per screen, CPU %, with 1, 2 and 3 screens
   at 1080p60 and with one 4K30 screen (recorded).
3. In `synced` mode, the frame counter of the moving sync pattern differs by ≤ 1 frame between
   the two projectors on a 240 fps phone video (after entering each projector's measured
   internal latency).
4. Killing one receiver does not disturb the other stream (no frame drop on the other).

## Phase 3: projection mapping

- Explicit slices with input crop (Input Selection mode) and output transform (Output
  Transformation mode); four-corner pinning; mesh warping 2×2…8×8+ with smooth (bicubic/Bézier)
  interpolation, subdivision preserving geometry, multi-select (points/rows/columns),
  move/scale/rotate/stretch, numeric editing, nudge/fine mode, snapping, guides, undo/redo,
  reset; foldover detection.
- Masks: rect, ellipse, polygon, Bézier, freeform, invert, feather, opacity, add/subtract,
  per-slice and per-screen, source or output space; PNG alpha import; SVG (paths) import.
- Project save/load, autosave, crash recovery, versioned format.

Acceptance:
1. All warp and mask edits update the projection at the stream frame rate (no stall > 1 frame on
   the Studio pipeline, verified with the diagnostics' frame-time max).
2. Increasing mesh density leaves the projected image unchanged (pixel diff of screen texture
   < 1/255 mean) before any point is moved.
3. A foldover is highlighted in the editor within the same frame it occurs.
4. Mask edges with feather 0 are pixel-exact against a reference render; masked areas are exactly
   black (0,0,0) in the encoded output (checked on a decoded frame from the fake receiver).
5. A project saved, Studio force-quit, and reopened restores every screen, slice, mesh point and
   mask bit-for-bit (JSON equality).
6. GPU time of the compositor for 2 screens × 4 slices × 8×8 meshes × 4 masks ≤ 2 ms on the M3 Max.

## Phase 4: advanced mapping

- Multiple slices per screen, extended canvas (one composition split across screens), edge
  blending (overlap, curve, gamma, black-level), per-projector colour matching, sync compensation.

Acceptance:
1. A 2-projector panorama on one wall with a 15–25 % overlap shows no visible seam on a white
   field and a grey ramp from 3 m (judged by the owner; photo recorded).
2. Blend curve, gamma and black-level changes are live and saved in presets.
3. Extended canvas: a moving vertical bar crosses the seam without a jump of more than one frame.

## Phase 5: remote control (browser)

- Studio serves a touch UI over HTTP + WebSocket on the LAN; pairing by QR code shown in Studio;
  per-session token; no internet.
- Select projectors, edit points (touch drag with fine mode), slices, masks, opacity, colour,
  presets, calibration patterns, blackout, connection status. Two-way live sync.

Acceptance:
1. Works in Safari on the owner's iPhone and iPad without installing anything.
2. A drag on the iPad appears on the projection within 150 ms (measured with screen recording +
   camera) and in the Mac UI at the same time; a Mac edit appears on the iPad within 200 ms.
3. An unpaired browser gets no control (HTTP 401 / WebSocket refused).

## Phase 6: production

- Profiling, network resilience (UDP/NACK or SRT experiment, decided by measurements), automated
  tests in CI, signed installer for Studio, release APK, user guide, crash recovery, encrypted
  transport (TLS-PSK or PAKE), MIDI and OSC mapping, AirPlay investigation write-up.

Acceptance:
1. 2-hour soak, two projectors, ParticleVJ at 4K internally, 1080p60 out: no crash, no
   reconnection, drops < 0.5 %, memory flat (±5 %).
2. Packet-loss test (`tc`/Network Link Conditioner, 1 % loss): stream recovers within 1 s of each
   loss burst; results recorded per transport.
3. Clean install from the installer and the APK on a fresh Mac / projector following only the
   user guide.

## Test procedure: glass-to-glass latency

1. In Studio, choose the **Latency Clock** pattern as the screen's source.
2. Put the Mac screen (Studio preview, full screen) and the projection in one camera frame.
3. Record ≥ 10 s at 240 fps with the iPhone.
4. Step through frames; at several moments read the frame counter (binary blocks + bar position)
   on both. Latency ≈ (Mac counter − projector counter) × frame period.
5. Note that the Mac's own display adds its latency too; the result is the difference, i.e. what
   the projector lags behind the Mac.
