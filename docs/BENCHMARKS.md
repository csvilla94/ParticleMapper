# Benchmarks

Measured numbers only, with date, versions, network and method (camera procedure: `docs/ROADMAP.md`, "Test procedure: glass-to-glass latency").

| Date | Setup | Stream | Render fps | Drops | Network ms | End-to-end ms (software) | Glass-to-glass ms (camera) | Notes |
|---|---|---|---|---|---|---|---|---|
| 2026-12-10 | Mac (M3 Max, Wi-Fi 6 ch 40/160 MHz, AWDL on) → router → XGIMI GO + JMGO N1S 4K, receiver 0.1.0, Studio before fixes | ParticleVJ 1080p60 H.264 20 Mbit/s ×2, window 3, low-latency RC | XGIMI 45, JMGO 36 | studio 1,599 / 2,681 | ack 19 / 72 | 41 / 35 (max ~120) | — | 7 keyframes/s: drop-after-encode spiral |
| 2026-12-10 | same, Studio held-back + numbering fixes, receiver 0.1.1, AWDL off | 20 Mbit/s ×2, window 3, low-latency RC | XGIMI 56, JMGO 16 | studio ~10 | ack 11 / 80 | 37 / 36 | — | Encoder skipping up to 25–29 frames/s (low-latency RC) |
| 2026-12-10 | same, standard RC, XGIMI screen blacked out | JMGO 18 Mbit/s alone | JMGO 51 | ~0 | ack 12 | 36 (max 49) | — | 0 encoder skips |
| 2026-12-10 | same, standard RC, both streaming | ~18 + 22 Mbit/s | XGIMI 46, JMGO 25 | ~0 studio | ack 15 / 61 | 37 / 88 (max 650) | — | Wi-Fi airtime contention (Mac on Wi-Fi: each frame crosses the air twice) |
| 2026-12-31 | Mac (M3 Max, Wi-Fi) → JMGO N1S 4K only, receiver 0.1.1, warp and masks available, AWDL held off earlier that evening | ParticleVJ 2160p30 H.264 14 Mbit/s, window 5, standard RC | 30 (23–32) | — | ack 13 (10–75) | 107 (102–162) | — | Medians (range) of 300 one-second samples. Capture→encoded 72 ms, GPU 0.9 ms, 0 encoder skips over 900 samples |
