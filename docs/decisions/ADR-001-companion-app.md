# ADR-001: ParticleMapper is a separate app that takes Syphon input

Date: 2026-12-10. Status: accepted.

**Context.** ParticleVJ already publishes its single output texture over Syphon (zero-copy
IOSurface). The owner wants ParticleVJ untouched and the mapper usable with any Syphon app.

**Decision.** Separate macOS app (own XcodeGen project, own repository), consuming Syphon with
`SyphonMetalClient`. No ParticleVJ code changes.

**Consequences.** + No risk to ParticleVJ's 12 ms frame budget or its stability; works with
Resolume, VDMX, TouchDesigner, etc. − One extra IOSurface hop (negligible on unified memory);
two apps to launch (mitigated later by remembering the last source and auto-connecting).
