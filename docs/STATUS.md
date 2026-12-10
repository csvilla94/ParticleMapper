# Feature status

**Implemented** = code exists and its automated tests pass. **Verified** = additionally checked on
the real hardware named. **Experimental** = works in tests, behaviour on real devices unknown.
**Planned** = not written yet (see `docs/ROADMAP.md`). On the XGIMI and the JMGO only installation
and launch have been checked so far (see "Devices" below).

| Feature | State | Evidence |
|---|---|---|
| PMRP/1 protocol (framing, pairing, clock sync, FRAME_ACK) | Implemented | Shared test vectors pass in Python, Kotlin and Swift |
| Python test sender / fake receiver | Implemented | Loopback test: PIN pairing, token reconnect, 90 frames, stream decodes with ffprobe |
| Receiver: protocol client | Implemented | JVM test against the Python test sender (PIN → token → 60 frames) |
| Receiver: discovery (NsdManager), manual IP | Implemented, untested on device | — |
| Receiver: MediaCodec hardware decode, low-latency hints, scheduled presentation | Experimental | Compiles; needs the projectors |
| Receiver: capability report, black fallback, identify, blackout, rename, keep-awake, Wi-Fi low-latency lock, start on boot | Implemented, untested on device | — |
| Receiver APK build | Implemented | `assembleRelease`, lint 0 errors |
| Receiver: install + launch over Wireless debugging | Verified on XGIMI GO and JMGO N1S 4K | 2026-12-10: `adb install` Success, launches, discovery starts, no crash |
| Studio: builds (Xcode 27.1, macOS 26.6.2, M3 Max) | Verified | `xcodebuild` succeeded, no warnings in project code |
| Studio: Syphon source discovery and preview | Implemented, to verify with ParticleVJ | — |
| Studio: test card and latency-clock patterns | Implemented | — |
| Studio: compositor (fit / fill / stretch, flip, brightness, contrast, gamma) | Implemented | Unit test for the geometry |
| Studio: GPU NV12 into VideoToolbox buffers, hardware H.264, low-latency rate control | Implemented | See `docs/BENCHMARKS.md` once measured |
| Studio: Bonjour + TCP server, PIN pairing, per-projector diagnostics | Implemented | — |
| Studio: blackout (global / screen), identify, rename, forget | Implemented | — |
| Studio: project autosave (Application Support/ParticleMapper/project.json) | Implemented | — |
| Multiple screens with independent pipelines | Implemented (Phase 2 acceptance pending) | — |
| HEVC streaming | Planned (Phase 2) | Receiver already reports HEVC decoders |
| Slices, input crop, mesh warp, masks | Planned (Phase 3) | Data model in `docs/ARCHITECTURE.md` §2 |
| Edge blending, extended canvas, colour matching | Planned (Phase 4) | — |
| Browser remote for iPhone / iPad | Planned (Phase 5) | — |
| QR-code pairing | Planned (Phase 5, with the remote) | PIN pairing works today |
| Encrypted transport | Planned (Phase 6) | Threat model in `docs/PROTOCOL.md` §4 |
| MIDI / OSC control | Planned (Phase 6) | — |
| AirPlay | Not pursued (ADR-005) | — |

## Devices

| Device | Android | Display | H.264 / HEVC decoders | Status |
|---|---|---|---|---|
| XGIMI GO (WK03K, SoC MStar m7332), Wi-Fi, 192.168.88.21 | 14 (API 34), build UKNV.260910.001, XGIMI V2.3.13 | 1920×1080 @ 60 Hz, one mode, HDR10/HLG listed | Hardware `OMX.MS.AVC.Decoder`, `OMX.MS.HEVC.Decoder` (+ software c2.android / OMX.google) | APK 0.1.0 installed 2026-12-10; streaming not yet tested. Start-on-boot needs `SYSTEM_ALERT_WINDOW` (not granted yet) |
| JMGO N1S 4K (model S91A, SoC MStar m7632), Wi-Fi, 192.168.88.23 | 14 (API 34), build UKNV.261111.001 | Panel mode 3840×2160 @ 60 Hz (one mode), app UI at 1920×1080 (override size), HDR10/HLG listed | Hardware `OMX.MS.AVC.Decoder`, `OMX.MS.HEVC.Decoder` (+ software c2.android / OMX.google) | APK 0.1.0 installed 2026-12-10; streaming not yet tested. Start-on-boot needs `SYSTEM_ALERT_WINDOW` (not granted yet) |
