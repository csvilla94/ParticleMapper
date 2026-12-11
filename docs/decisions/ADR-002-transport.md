# ADR-002: H.264 over one TCP connection per receiver, with sender-side frame dropping

Date: 2026-12-10. Status: accepted for Phases 1–5; revisit in Phase 6 with measurements.

**Context.** Need low latency, hardware encode/decode, no corruption, independent outputs,
minimal dependencies. Options compared in `docs/ARCHITECTURE.md` §3.

**Decision.** PMRP/1 (`docs/PROTOCOL.md`): TCP, TCP_NODELAY, length-prefixed messages; video is one
Annex-B access unit per message with a capture timestamp. The studio keeps ≤ 2 unsent frames per
receiver; on overflow it drops and resumes at a forced keyframe. Receivers request keyframes on
gaps or decoder resets.

**Consequences.** + Tiny implementation on both ends, no artefacts, back-pressure is natural,
AirPlay mirroring uses the same idea. − Head-of-line blocking when a packet is lost: a stall of
about one RTT plus retransmission timing; bursts of loss cause a drop to the next keyframe.
Mitigation path: a `VideoTransport` abstraction so RTP/UDP with NACK, or SRT, can be added and
compared under Network Link Conditioner.
