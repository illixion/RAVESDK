---
paths:
  - "Sources/RAVEMediaCore/**"
---

# RAVEMediaCore

| Target | Purpose |
|---|---|
| `RAVEMediaCore` | Portable Foundation-only subtitle parsing, Jellyfin HTTP request construction, stream-quality/stall rules, Up Next ordering and skip-segment models/policy. RAVEUI re-exports it to preserve Apple call sites. Bitmap subtitle bindings are guarded by CoreGraphics availability. |
