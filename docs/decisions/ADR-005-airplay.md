# ADR-005: AirPlay is not the distribution path

Date: 2026-12-10. Status: accepted; separate investigation scheduled in Phase 6.

**Findings (from public knowledge, not yet re-verified on macOS 26):** macOS sends AirPlay as a
mirrored or extended *display*, and only one AirPlay display at a time; it cannot carry several
independently mapped screens. An Android TV app acting as an AirPlay receiver needs either Apple's
MFi licensing or an unofficial reimplementation (e.g. UxPlay, GPL-3.0, mirroring only).

**Decision.** PMRP/1 is the primary and only distribution path. AirPlay may be documented as a
"single projector, no Studio" fallback if the Phase 6 investigation finds a clean option.
