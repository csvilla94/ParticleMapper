# ParticleMapper: Architecture

Wireless multi-projector mapping for ParticleVJ (and any Syphon app). Three parts:

- **ParticleMapper Studio** (macOS): takes Syphon sources, maps them onto screens/slices/masks
  on the GPU, encodes each screen with VideoToolbox, and streams it to its projector.
- **ParticleMapper Receiver** (Android TV / Google TV APK): finds Studio, pairs, decodes in
  hardware, shows nothing but video.
- **ParticleMapper Remote** (browser, Phase 5): served by Studio on the LAN for iPhone/iPad.

Status of every feature (implemented / experimental / planned): `docs/STATUS.md`.
Phases and acceptance criteria: `docs/ROADMAP.md`. Wire protocol: `docs/PROTOCOL.md`.
Decisions: `docs/decisions/`.

---

## 1. ParticleVJ: rendering and Syphon, as found (2026-12-10, commit `3c78096`)

Read from the repository: `CLAUDE.md`, `docs/ARCHITECTURE.md`, `Sources/Engine/*`,
`Sources/Output/*`, `project.yml`.

| Aspect | What ParticleVJ does | What it means for ParticleMapper |
|---|---|---|
| Stack | Swift, SwiftUI panels in AppKit, Metal compute + render, XcodeGen (`project.yml`), macOS 14 target, self-signed "ParticleVJ Dev" code-signing identity | Use the same stack and conventions; Studio is a sibling XcodeGen project |
| Render loop | Dedicated high-priority render thread with its own frame clock (`RenderLoop`, `FrameClock`), 3 frames in flight, keeps running when the window is hidden | Studio's output pipelines follow the same pattern: never driven by the window |
| Output texture | One `bgra8Unorm` (sRGB-encoded) texture per frame, up to 3840×2160, at 60 fps (27.5 / 30 options). Preview and Syphon both consume it, never re-rendered | This texture is what Studio receives |
| Syphon | `SyphonMetalServer` (Syphon-Framework built from a git submodule as a framework target), `publishFrameTexture(_:on:imageRegion:flipped: true)` on the frame's own command buffer, only when a client is connected | Studio is a Syphon **Metal client**. Because ParticleVJ publishes `flipped: true` (OpenGL bottom-row-first, as Resolume expects), a Metal client sees it upside down: Studio flips by default, per source, with a toggle |
| Preview | `PreviewPresenter` presents from its own thread because `nextDrawable()` blocks when the window server throttles (found in ParticleVJ M1.1: it held Syphon to 30 fps) | Studio's preview never sits on the encode path |
| Fullscreen out | `FullscreenOutput` puts the same texture on a second display | Studio replaces the need for this plus Resolume |
| GPU budget | ≤ 12 ms per frame "because Resolume shares the GPU" | Studio's GPU work (warp, masks, colour, NV12) must stay ~1–2 ms per screen; encoding runs on the separate media engine |

**Most efficient way to receive ParticleVJ's frames: Syphon.** Syphon shares an IOSurface between
processes; `SyphonMetalClient.newFrameImage()` returns an `MTLTexture` backed by that IOSurface.
No CPU copy, no readback. On Apple Silicon (unified memory) the remaining cost is ParticleVJ's
one blit/draw into the surface (≈33 MB per 4K frame, negligible on an M3 Max) and Studio's
sampling of it. Alternatives considered and rejected:

- *Embedding ParticleMapper into ParticleVJ*: shares the texture with zero IPC, but couples two
  apps, risks ParticleVJ's frame budget, and loses "works with any Syphon app". Rejected
  (`ADR-001`).
- *Screen capture (ScreenCaptureKit)*: adds a capture/scale/copy and a permission; only useful for
  apps without Syphon. Planned as an optional source type, not the main path.

**Bottlenecks to watch:**
1. *GPU contention*: Studio's passes run on the same GPU as ParticleVJ. Keep them light; measure
   per-pass GPU time (as ParticleVJ does) and show it.
2. *Media engine*: M3 Max has two video encode engines. Each wireless screen is one hardware
   encoder session. Two to four 1080p60 H.264 sessions are expected to fit; 4K60 per screen will
   not scale the same way. **To be measured in Phase 2.**
3. *Frame phase*: Syphon frames arrive on ParticleVJ's clock. Studio encodes **on arrival** of a
   new source frame (not on its own timer), so no beat between two 60 Hz clocks adds up to
   16 ms of latency and judder.
4. *Wi-Fi*: the real constraint (see §6).
5. *Projector processing*: keystone, MEMC and "picture enhancement" add latency the software
   cannot see; Studio does the geometry, so those should be turned off on the projector.

Nothing in ParticleVJ needs to change. One optional nicety for later (not required): a
ParticleVJ menu item "Open in ParticleMapper" that launches Studio pre-selecting its Syphon server.

---

## 2. Companion application architecture

```mermaid
flowchart LR
  subgraph PVJ[ParticleVJ / any Syphon app]
    OT[Output texture] --> SYS[SyphonMetalServer]
  end
  SYS -- IOSurface, zero copy --> SC
  subgraph Studio[ParticleMapper Studio - macOS]
    SC[SyphonMetalClient / test pattern / later: capture] --> SRC[Source registry]
    SRC --> P1[Screen pipeline 1]
    SRC --> P2[Screen pipeline 2]
    subgraph P1x[Per screen: own thread, GPU + media engine]
      P1 --> COMP[Compositor: slices, crop, mesh warp, masks, colour, blend]
      COMP --> SCR[Screen texture BGRA]
      SCR --> NV12[NV12 convert, compute]
      NV12 --> PB[CVPixelBuffer, IOSurface]
      PB --> VT[VTCompressionSession H.264 / HEVC]
    end
    VT --> FAN[Per-receiver send queue, drop-to-keyframe]
    SCR --> PREV[Preview, own thread]
    SRV[StudioServer: Bonjour _pmstudio._tcp, TCP 47800] --- FAN
    MODEL[AppModel: project, screens, receivers] --> P1
    WEB[Phase 5: HTTP + WebSocket remote] --- MODEL
  end
  FAN -- PMRP/1 over TCP, Wi-Fi --> R1[Receiver: XGIMI]
  FAN -- PMRP/1 over TCP, Wi-Fi --> R2[Receiver: JMGO]
  subgraph Recv[ParticleMapper Receiver - Android TV]
    R1 --> DEC[MediaCodec HW decoder, async] --> SURF[SurfaceView] --> PJ[Projector panel]
  end
  PHONE[iPhone / iPad Safari] -- Phase 5 --> WEB
```

### Data model (Resolume-style hierarchy, resolution-independent)

```
Project (version, name, presets[])
└── Screen      id, name, output: {width, height, fps, orientation}, target: receiver id | display | preview | syphon,
                colour: {brightness, contrast, gamma, rgb gains}, delayMs, blackout, stream settings
    └── Slice   id, name, source id, input crop (normalised rect in source),
                output transform (position, scale, rotation, flip), mesh (rows×cols control points
                in normalised screen space, optional Bézier handles), opacity, order, locked, visible,
                blend edges
        └── Mask    id, shape (rect | ellipse | polygon | bezier path | image), points (normalised),
                    space (source | output), invert, feather, opacity, mode (add | subtract)
```
All geometry is stored in normalised coordinates (0…1 of the source or the screen), so a project
survives a resolution change. Phase 1 implements Project → Screen with one implicit full-frame
slice; Phase 3 adds explicit slices, meshes and masks with this schema.

### Threads (Studio)

| Thread | Does | Never waits on |
|---|---|---|
| Main | SwiftUI, AppModel, persistence | the GPU, the network |
| Screen pipeline (one per active screen) | wait for a new source frame (or a pattern tick), encode compositor + NV12 on one command buffer, hand the pixel buffer to VideoToolbox | the main thread |
| VideoToolbox callback | packetise (AVCC → Annex-B), push to each receiver's bounded queue | sockets |
| Network (`Network.framework` queues) | framing, auth, ping/pong, stats; one queue per receiver | the pipeline |
| Preview | present the latest screen texture into a `CAMetalLayer` | the pipeline |

### Why NV12 on the GPU

The H.264/HEVC hardware encoders work in 4:2:0 YUV. Handing VideoToolbox a BGRA buffer makes it
convert internally. Studio instead renders the final screen texture and, in the same command
buffer, runs a small compute kernel that writes BT.709 video-range Y and CbCr planes straight into
an IOSurface-backed `CVPixelBuffer` from the encoder's own pool (`CVMetalTextureCache` views of
each plane). The encoder then reads exactly what the GPU wrote: no CPU touches pixels anywhere
between ParticleVJ and the projector.

---

## 3. Wireless streaming technologies compared

Budgets assume 1080p60 on a good 5 GHz network. "Decode" = hardware MediaCodec on a TV SoC.

| | **H.264/HEVC over TCP, custom framing (chosen for Phase 1)** | H.264 over RTP/UDP, custom (NACK/FEC) | WebRTC | SRT | NDI / NDI HX | AirPlay |
|---|---|---|---|---|---|---|
| Typical added latency (transport only) | 1–5 ms on a clean LAN; spikes on loss (retransmit ≈ 1 RTT) | Lowest: ≈ network time; loss → artefacts or NACK delay | 50–150 ms by default (jitter buffer, pacing); can be tuned lower with effort | Configured latency window, usually ≥ 4×RTT, 20–120 ms | HX: ~1–3 frames claimed by vendor | Mirroring ~100–250 ms (observed widely, not measured here) |
| Hardware encode (Mac) | VideoToolbox, any settings we want | Same | libwebrtc wraps VideoToolbox, less control (it owns rate control) | Same as ours (SRT carries any bytes) | Vendor SDK | Apple only |
| Hardware decode (Android TV) | MediaCodec, full control incl. low-latency mode | Same | Through the WebRTC stack; low-latency flags not ours | Same as ours | NDI Android SDK | Needs a third-party receiver (see below) |
| Corruption on loss | None (reliable); we drop whole frames and resume at a keyframe | Smearing unless FEC/NACK | Handled by stack | ARQ within window, then drops | Handled | Handled |
| Multi-projector sync | Our clock sync + scheduled presentation (`releaseOutputBuffer(index, timeNs)`) | Same | Not exposed for this | Same as ours | Genlock-like features in paid tools | No |
| Independent outputs | Yes, one stream per screen | Yes | Yes | Yes | Yes | macOS can extend to one AirPlay display; independent mapped outputs to several AirPlay receivers: not supported as far as known |
| Dependencies / licence | None (Network.framework, MediaCodec) | None | libwebrtc (BSD) but very large builds on both platforms | libsrt (MPL-2.0) | Proprietary SDK, licence terms restrict redistribution | Apple; receivers need MFi licensing or unofficial reimplementations |
| Implementation effort | Low | Medium-high (packetisation, reordering, FEC, congestion) | High | Medium | Medium + licensing | Not ours to implement |

**Decision (ADR-002):** start with H.264 over a single TCP connection per receiver, with strict
sender-side latency control: at most 2 unsent frames per receiver, otherwise drop and resume at a
forced keyframe, so latency cannot build up. AirPlay mirroring itself streams H.264 over TCP, so
the approach is proven on Wi-Fi. The transport sits behind a `VideoTransport` protocol in Studio
and a small client class on Android; an RTP/UDP path with NACK (or SRT) is the Phase 6 candidate
**if measurements show TCP head-of-line stalls** on the real network.

**HEVC:** halves the bitrate for the same quality and both projectors very likely decode it in
hardware (to be confirmed by the receiver's capability report). VideoToolbox's
low-latency rate-control mode was introduced for H.264; HEVC low-latency behaviour must be
measured. Phase 1 ships H.264; HEVC is a Phase 2 option chosen per receiver from its reported
decoders.

**AirPlay (investigated separately, `ADR-005`):** native AirPlay cannot be the primary path:
(1) macOS treats an AirPlay receiver as a mirrored or extended *display*, at most one at a time as
far as known, so it cannot carry several independent mapped screens; (2) an Android receiver
would need an AirPlay receiver implementation: Apple licenses this through MFi, and the open
reimplementations (e.g. UxPlay, GPL-3.0) cover screen mirroring only, with licensing and
reliability trade-offs. Not pursued unless a specific need appears.

---

## 4. Technology stacks

**macOS Studio**
- Swift 5 mode, SwiftUI (with AppKit where needed), macOS 14+ (same as ParticleVJ).
- Metal (render + compute) for compositing, warping, masks, colour and NV12 conversion.
- Syphon-Framework (BSD-2-Clause), as a git submodule built as a framework target, exactly as
  ParticleVJ does.
- VideoToolbox (`VTCompressionSession`, hardware-required, real-time, no frame reordering,
  low-latency rate control for H.264).
- Network.framework (`NWListener` + Bonjour advertising, `NWConnection`).
- CryptoKit (HMAC-SHA256) for pairing.
- XcodeGen `project.yml`; XCTest. **No third-party dependencies besides Syphon.**
- Phase 5: the remote web app is static HTML/JS served by Studio itself (Network.framework HTTP +
  WebSocket); no web framework.

**Android Receiver**
- Kotlin, plain Android framework (`Activity`, `SurfaceView`, `MediaCodec`, `NsdManager`), no
  AndroidX, no runtime libraries: smallest footprint for weak TV SoCs.
- minSdk 24 (Android 7.0), targetSdk 35. Uses API-30+ low-latency decoding when the device has it.
- Gradle 8.14 + AGP 8.7, JUnit 4, org.json (test only).

**Tools**: Python 3 standard library + ffmpeg (test sender, fake receiver, protocol tests).

---

## 5. Repository structure

```
ParticleMapper/
├── README.md  CHANGELOG.md  CLAUDE.md
├── docs/
│   ├── ARCHITECTURE.md   this file
│   ├── ROADMAP.md        phases, acceptance criteria, test procedures
│   ├── PROTOCOL.md       PMRP/1 wire protocol
│   ├── STATUS.md         implemented / experimental / planned, and what was actually tested
│   ├── SIDELOADING.md    installing the APK on the XGIMI and JMGO
│   ├── BENCHMARKS.md     measured numbers only
│   └── decisions/        ADR-001…
├── protocol/test-vectors.json   shared by the Swift, Kotlin and Python tests
├── studio/               macOS app (XcodeGen project.yml, Sources/, Shaders/, Tests/, Vendor/Syphon-Framework)
├── receiver-android/     Android TV app (Gradle)
└── tools/                pm_protocol.py, pm_testsender.py, pm_fakereceiver.py, tests
```

---

## 6. Hardware and network limitations (expected; to be measured)

- **Wi-Fi is the limiting factor.** Particle visuals are high-entropy (fine moving detail), the
  hardest case for video compression. Expect to need ~15–25 Mbit/s per 1080p60 stream for clean
  results, ~40–80 Mbit/s for 4K. Two projectors at 1080p60 ≈ 30–50 Mbit/s of airtime. Realistic on
  a 5 GHz 802.11ac/ax network with the Mac on Ethernet (or close to the router); unrealistic on
  2.4 GHz or a congested venue network. Recommendation: a dedicated 5 GHz router for the show,
  Mac wired to it, projectors within line of sight.
- **Projector SoCs:** both projectors run Android TV / Google TV on TV-class SoCs. Their decoders
  will very likely handle 1080p60 H.264; 4K60 and the low-latency decode mode are uncertain until
  the receiver's capability report is read on the real devices. Many TV decoders hold back one or
  more frames unless low-latency mode is supported.
- **Internal projector latency:** keystone correction, frame interpolation (MEMC) and image
  "enhancement" can add 30–100 ms. Turn them off (and use any "game mode"). Studio does keystone
  and geometry itself. Per-projector compensation exists to align what cannot be turned off.
- **Display refresh:** some Android TV devices output at 50 Hz or switch modes; a 60 fps stream on
  a 50 Hz panel judders. The receiver reports its display mode; Studio should match.
- **Background restrictions:** Android 10+ blocks apps opening at boot unless "display over other
  apps" is granted, which some TV builds can only do via adb.
- **Clock sync accuracy** is bounded by Wi-Fi round-trip asymmetry: expect ±1–3 ms, plenty for
  frame-level sync (16.7 ms per frame at 60 fps).
- **Software cannot fix optics:** differences in brightness, colour temperature, black level and
  focus between an XGIMI and a JMGO can be reduced (gains, gamma, black-level lift) but not erased.
- **Mac encoder count:** the number of simultaneous hardware encode sessions at a given
  resolution is not documented by Apple; measure (Phase 2).

---

## 7–8. Implementation plan and acceptance criteria

See `docs/ROADMAP.md`.
