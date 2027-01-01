# Changelog

All notable changes. Dates are UTC.

## [Unreleased] – Phase 1 proof of concept (2026-12-10)

### Fixed
- Studio: warp handles dragged outside the frame could no longer be reached. The preview now zooms out while editing, and handles beyond it stay at the edge of the pane.
- Choppy, laggy video over Wi-Fi (measured: 7 keyframes/s, 17–41 fps on the projectors at 60 fps
  source). Studio now holds a frame back before encoding when a projector's in-flight window is
  full, instead of dropping an encoded frame and forcing a keyframe; frames are numbered only
  when encoded. Receiver 0.1.1 decodes through a short burst after a Wi-Fi stall instead of
  discarding it and waiting for a keyframe. Studio shows held-back frames as "held".

### Added
- `docs/HANDOFF.md`: how to set up, what works, known problems and next steps for whoever continues. README, status, benchmarks and the install guide brought up to date.
- Studio: zoom the preview up to 16× while drawing or editing masks (pinch, mouse wheel, ⌘-scroll, or the −/+/Fit buttons; scroll to pan). Only the preview zooms; the projector's picture does not change.
- Studio: "Draw shape" outlines a mask point by point on the preview. Editing a mask now grabs the nearest point, pulls new points out of the line, and moves the whole shape when dragged inside.
- Studio: masks per screen. Add rectangles or circles that black out an area, or show the picture only inside them; drag, add and remove points, round the outline and soften the edge. Masks apply after the warp. Older projects load unchanged.
- Studio: intermediate warp points. "Points" in the Warp section adds a 3×3, 4×4 or 5×5 grid between the corners; drag the cyan handles to bend edges and the middle smoothly. Corners still move the whole grid. Older projects load unchanged.
- Studio: corner-pin per screen. Turn on "Edit corners" in the inspector and drag the four handles on the preview; the picture is warped with correct perspective before encoding. "Reset corners" returns to the full screen. Older projects load unchanged.
- Studio writes its live stats to `~/Library/Application Support/ParticleMapper/stats.json` (latest) and `stats.jsonl` (history, rotated at 5 MB) once a second.
- `tools/awdl.sh status|off|on|hold`: turns the Mac's AWDL radio (AirDrop/Handoff) off during a show to avoid Wi-Fi latency spikes.
- Receiver 0.1.0 installed and launched on the XGIMI GO and JMGO N1S 4K (both Android 14) over Wireless debugging; device facts in `docs/STATUS.md`.
- Architecture document, roadmap with measurable acceptance criteria per phase, five decision records.
- PMRP/1 wire protocol: TCP framing, Bonjour discovery (`_pmstudio._tcp`), PIN pairing with
  token reconnect (HMAC-SHA256, mutual proofs), NTP-style clock sync, timestamped H.264 frames,
  FRAME_ACK latency control, STATS, commands. Shared byte-level test vectors.
- Python tools: reference implementation, test sender (ffmpeg/libx264), fake receiver, tests.
- Android TV receiver 0.1.0: discovery + manual IP, pairing, hardware MediaCodec decoding with
  low-latency hints, ASAP or synced presentation, capability report, black fallback, identify,
  blackout, rename, keep-awake, Wi-Fi low-latency lock, start on boot, settings on the remote.
- macOS Studio 0.1.0: Syphon sources, test card and latency-clock patterns, per-screen pipeline
  (Metal composite → GPU NV12 → VideoToolbox H.264), Bonjour/TCP server, pairing UI, screen
  inspector, per-projector diagnostics, blackout, identify, project autosave.

### Not yet verified
- Glass-to-glass latency by camera, start on boot, synced presentation, long runs. See `docs/STATUS.md`.
