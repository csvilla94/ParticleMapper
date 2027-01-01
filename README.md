# ParticleMapper

Wireless multi-projector mapping for [ParticleVJ](https://github.com/csvilla94/ParticleVJ) and any
Syphon app. ParticleMapper Studio (macOS) takes a Syphon source, maps it onto independent screens,
encodes each screen in hardware and streams it over the local network to ParticleMapper Receiver
on each Android TV / Google TV projector. No HDMI cables to the Mac, no desktop mirroring: each
projector gets only its own screen.

**Status: Phase 1 (proof of concept), plus warp and masks from Phase 3.** It has streamed ParticleVJ
to an XGIMI GO and a JMGO N1S 4K. What works and what has actually been tested:
[`docs/STATUS.md`](docs/STATUS.md).

**Taking over or contributing? Start with [`docs/HANDOFF.md`](docs/HANDOFF.md).**

| Part | Where | Tech |
|---|---|---|
| Studio (macOS 14+) | `studio/` | Swift, SwiftUI, Metal, VideoToolbox, Network.framework, Syphon |
| Receiver (Android 7+ TV) | `receiver-android/` | Kotlin, MediaCodec, NsdManager, no libraries |
| Tools | `tools/` | Python 3 + ffmpeg: test sender, fake receiver, protocol tests |

Docs: [architecture](docs/ARCHITECTURE.md) · [roadmap and acceptance criteria](docs/ROADMAP.md) ·
[protocol](docs/PROTOCOL.md) · [installing on the projectors](docs/SIDELOADING.md) ·
[decisions](docs/decisions/) · [changelog](CHANGELOG.md)

## Build Studio (Mac)

```
brew install xcodegen                       # once
git submodule update --init                 # once: Syphon-Framework
cd studio
xcodegen generate
xcodebuild -project ParticleMapperStudio.xcodeproj -scheme ParticleMapperStudio -configuration Release \
  -derivedDataPath build/DerivedData build
open "build/DerivedData/Build/Products/Release/ParticleMapper Studio.app"
```
Tests: `xcodebuild … -scheme ParticleMapperStudio test`. On first launch macOS asks for
**Local Network** access: allow it, or projectors cannot find Studio.

## Build the receiver APK

Needs JDK 17+ and the Android SDK (platform 35).
```
cd receiver-android
./gradlew testDebugUnitTest assembleRelease
# → app/build/outputs/apk/release/app-release.apk
```
Install it on the projectors: [docs/SIDELOADING.md](docs/SIDELOADING.md).

## Using it

1. Start ParticleVJ (it publishes Syphon) and ParticleMapper Studio.
2. Open ParticleMapper Receiver on a projector. Studio asks for the PIN shown on the projector.
3. The projector is assigned to the first free screen. Pick the screen's **Source** (ParticleVJ,
   or the built-in Test card / Latency clock), its resolution, frame rate and bitrate.
4. In the inspector, **Warp** fits the picture to the surface (corners, then extra points) and **Masks**
   blacks out areas or shows the picture only inside a shape.
5. The bottom panel shows each projector's frame rate, latency, bitrate and drops.

## Testing without the projector or the Mac

```
python3 -m unittest tools/test_protocol.py -v          # protocol + loopback
python3 tools/pm_testsender.py                          # be "Studio" (ffmpeg test pattern)
python3 tools/pm_fakereceiver.py 127.0.0.1 --dump x.h264  # be a "projector" for Studio
```

## Licences

Syphon-Framework: BSD 2-Clause (submodule). No other third-party code ships in either app.
Test-only: JUnit 4 (EPL-1.0), org.json (public domain), ffmpeg (used as an external tool, not bundled).
