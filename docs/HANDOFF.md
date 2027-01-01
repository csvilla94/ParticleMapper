# Handoff: pick up ParticleMapper here

State as of 2026-12-31 (US Eastern). Everything is on `main`. Read this page, then `CLAUDE.md` (project rules), then
`docs/ARCHITECTURE.md`. What is verified and what is not: `docs/STATUS.md`.

## What it is, in one minute

ParticleVJ (or any Syphon app) → **Studio** (this Mac app: warp, mask, encode) → Wi-Fi →
**Receiver** (an Android TV app on each projector). ParticleVJ is a separate project and is never
changed for ParticleMapper's sake.

## What works today

- Syphon in, H.264 out over TCP, PIN pairing, automatic reconnect, live stats. Both projectors
  (XGIMI GO, JMGO N1S 4K) have streamed.
- Per screen: corner-pin, 3×3 to 5×5 warp grid, and masks (draw any outline, rectangle, circle,
  black out or show only, rounded, soft edge) with a preview that zooms to 16× for mask work.
- Used live with ParticleVJ on the JMGO on 2026-12-31: 30 fps, about 107 ms end to end
  (software-reported; never measured with a camera).

## Set up

**Studio** (macOS 14+, Xcode, [Homebrew](https://brew.sh)). Checked from a clean clone on
2026-12-31 with Xcode 27.3 and XcodeGen already installed:
```
brew install xcodegen
git clone --recurse-submodules https://github.com/csvilla94/ParticleMapper.git
cd ParticleMapper/studio
xcodegen generate
xcodebuild -project ParticleMapperStudio.xcodeproj -scheme ParticleMapperStudio \
  -derivedDataPath build/DerivedData test
xcodebuild -project ParticleMapperStudio.xcodeproj -scheme ParticleMapperStudio -configuration Release \
  -derivedDataPath build/DerivedData build
open "build/DerivedData/Build/Products/Release/ParticleMapper Studio.app"
```
macOS asks for **Local Network** access; without it the projectors cannot find Studio.

**Receiver** (JDK 17+, Android SDK platform 35). Checked from a clean clone on Linux with JDK 21:
```
cd receiver-android
export ANDROID_HOME=/path/to/android/sdk      # macOS default: ~/Library/Android/sdk
./gradlew testDebugUnitTest assembleRelease lintRelease
# → app/build/outputs/apk/release/app-release.apk
```
APKs are not stored in the repository; build one, then follow `docs/SIDELOADING.md`. The signing key
in the repository is deliberately shared and not secret, so your build updates an installed one.
A projector's Wireless debugging port changes when it is switched off and on.

**Protocol tools** (Python 3, ffmpeg): `python3 -m unittest tools/test_protocol.py`

A new Mac has its own identity: pair each projector once with the PIN it shows. Projects, warps
and pairings live in `~/Library/Application Support/ParticleMapper/`, not in this repository, so
they do not travel with it.

## Where things are

| To change | Look in |
|---|---|
| Frame path, fps and back-pressure, screen settings (`ScreenConfig`) | `studio/Sources/Output/ScreenPipeline.swift` |
| Encoder and rate control | `studio/Sources/Output/H264Encoder.swift` |
| Warp maths | `CornerPin` in `ScreenPipeline.swift`, `studio/Sources/Output/WarpMesh.swift` |
| Mask shapes and rendering | `studio/Sources/Output/ScreenMask.swift` |
| Mask editing, drawing, zoom | `studio/Sources/UI/MaskViews.swift`, `PreviewZoom.swift` |
| Warp handles, inspector, layout | `studio/Sources/UI/MainView.swift` |
| Shaders and the structs Swift shares with them | `studio/Shaders/` |
| Projector connections | `studio/Sources/Network/` |
| Decoding on the projector | `receiver-android/app/src/main/java/com/particlemapper/receiver/video/VideoDecoder.kt` |
| Wire format | `docs/PROTOCOL.md` (Swift, Kotlin and Python must all match) |

Order of operations per frame: fit → warp grid → corner-pin → masks → NV12 → encode. Masks are in
screen space, so changing the warp moves the picture underneath them.

## Lessons that cost time

- **Never drop an encoded frame.** Dropping after the encoder forces a keyframe, which causes more
  drops. Studio holds frames back *before* encoding when a projector falls behind, and numbers only
  the frames it encodes.
- **Low-latency rate control skips frames** on busy particle content (at 12 Mbit/s the
  JMGO showed 7 fps). "Standard" is the default; it never
  skips, but encoding takes longer (about 70 ms at 4K).
- **Wi-Fi is the bottleneck.** With the Mac on Wi-Fi each frame crosses the air twice, and two
  projectors compete for airtime. A wired Mac should help; it has not been tested.
- **AWDL** (AirDrop, Handoff) causes latency spikes. Run `tools/awdl.sh hold` during a show.
- New `ScreenConfig` fields must be optional, or saved projects stop loading.
- Studio's tests are not hosted in the app, because a hosted run hung. UI tests drive the real
  overlays with synthetic mouse events (`studio/Tests/MaskOverlayTests.swift`).

## Debugging

Studio writes its stats once a second to `~/Library/Application Support/ParticleMapper/`:
`stats.json` is the latest, `stats.jsonl` the history. Look first at `encodeFPS`,
`encoderSkippedPerSec`, `keyframesPerSec`, each projector's `held`, `ackMs` and `receiver.fps.render`.
Settings that worked on 2026-12-31: 30 fps, 14,000 kbit/s, 5 frames in flight, standard rate control.

## Known problems

1. 60 fps to both projectors at once over Wi-Fi does not hold: the JMGO fell to about 25 fps.
2. `test_pin_then_token_then_decodable` depends on timing. It failed twice on a Mac that was
   streaming a show (the test sender dropped 28 frames) and passed on an idle Linux machine.
3. Not checked on hardware: start on boot, synced presentation, camera-measured latency, a
   30-minute or longer measured run. The XGIMI has not been run with Studio's warp or masks.
4. No undo in the warp or mask editor. The warp editor does not zoom.
5. Studio is ad-hoc signed: macOS may ask for Local Network access again after a rebuild.

## Suggested next steps

1. Measure with the Mac on Ethernet, both projectors streaming, and record it in `docs/BENCHMARKS.md`.
2. Finish Phase 1 acceptance (`docs/ROADMAP.md`), starting with the camera latency test.
3. HEVC (both projectors report a hardware decoder) and adaptive bitrate.
4. Undo/redo for warp and masks, then the rest of Phase 3 (slices, input crop, image masks).

## Resuming with Claude Code

Open the cloned folder and start with: *"Read CLAUDE.md and docs/HANDOFF.md, then continue with the
next step."* `CLAUDE.md` carries the rules: measured claims only, no new dependencies without asking,
update the changelog, never edit the `.xcodeproj` by hand.
