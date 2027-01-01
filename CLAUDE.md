# ParticleMapper: Claude Code project guide

Wireless multi-projector mapping: macOS Studio (Syphon in, VideoToolbox out) → Android TV receivers.
New here? Start with `docs/HANDOFF.md`.
Read `docs/ARCHITECTURE.md`, `docs/PROTOCOL.md` and `docs/ROADMAP.md` before changing anything.

## Rules
1. ParticleVJ (separate repository) is never modified for ParticleMapper's sake.
2. No CPU pixel work in Studio: Syphon IOSurface → Metal → NV12 into the encoder's own buffers.
3. Screen pipelines never wait on the main thread, the preview, or the network.
4. Protocol changes: update `docs/PROTOCOL.md`, `tools/pm_protocol.py`, regenerate
   `protocol/test-vectors.json` (`python3 tools/make_test_vectors.py`) and make the Kotlin and
   Swift vector tests pass. Never edit the vectors file by hand.
5. No new dependencies without asking. Studio: Syphon only. Receiver: none at runtime.
6. Never claim hardware support or performance that was not measured; record measurements in
   `docs/BENCHMARKS.md` and status in `docs/STATUS.md`.
7. Update `CHANGELOG.md` with every user-visible change.

## Build and test
- Studio: `cd studio && xcodegen generate && xcodebuild -project ParticleMapperStudio.xcodeproj -scheme ParticleMapperStudio test`
  (never hand-edit the .xcodeproj; edit `project.yml`).
- Receiver: `cd receiver-android && ./gradlew testDebugUnitTest assembleRelease lintRelease`.
- Tools: `python3 -m unittest tools/test_protocol.py`.
- Studio test hook (Debug builds only): `PM_TEST_PIN=123456` makes Studio answer pairing requests
  with that PIN automatically, for automated runs with `tools/pm_fakereceiver.py --fixed-pin`.
