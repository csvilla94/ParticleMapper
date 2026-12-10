# Changelog

All notable changes. Dates are UTC.

## [Unreleased] – Phase 1 proof of concept (2026-12-10)

### Added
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
- Nothing has run on the XGIMI Go or the JMGO N1S 4K. No latency numbers exist yet.
