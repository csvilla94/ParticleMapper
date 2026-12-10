# ADR-003: receivers connect to Studio (Studio advertises over Bonjour)

Date: 2026-12-10. Status: accepted.

**Decision.** Studio advertises `_pmstudio._tcp` and listens; receivers browse and connect.
Manual `host[:port]` on the receiver as fallback.

**Why.** Receivers open no listening ports (smaller attack surface on a TV), one Studio serves any
number of receivers, NAT/firewall behaviour on the Mac is the only one to get right, and the
requirement "the receiver discovers Studio" maps directly.
