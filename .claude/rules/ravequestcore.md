---
paths:
  - "Sources/RAVEQuestCore/**"
  - "Tests/RAVEQuestCoreTests/**"
---

# RAVEQuestCore

| Target | Purpose |
|---|---|
| `RAVEQuestCore` | Dynamic Swift library with a UTF-8 JSON C ABI for Hypnos's Android shell: Jellyfin login, paged catalog/search/home shelves, playback/watch reports, subtitles, skip discovery, download authorization, offline progress and stall decisions. Build only this product with the matching Swift Android SDK; the rest of the package retains Apple framework bindings. Build/deploy details live in `Hypnos/Quest/README.md`. |

### Quest portable-core handoff (2026-10-08)

The Quest core and Hypnos shell are merged into the primary repos. Future work
starts from current `main`, not the earlier `wt/Hypnos-quest-player` branch.
Read `../Hypnos/docs/plans/quest-parity-roadmap.md` for the review and ordered
milestones, `../Hypnos/Quest/README.md` for Android builds and
`../Hypnos/.claude/rules/hypnos-quest-port.md` for the app/device constraints.

**Next shared work:** share the full chapter-to-segment derivation (Quest
currently filters away ordinary chapter boundaries), fix server stream/job
identity and cleanup during quality switches, and converge Jellyfin DTOs,
PlaybackInfo/source selection and capability-driven playback/download plans.
`RAVEQuestCore` should become a thin boundary over shared services, not a second
Jellyfin backend. Android also needs scoped offline ownership and typed state;
coordinate those fixes with Hypnos. All remain open after this merge.

Keep framework-free code in portable targets inside this package. Do not pull
SwiftUI, AVFoundation, PHASE, Metal, Core ML or platform-only logging imports
into them. Native views/decoders/audio output stay in adapters. RAVEUI's current
re-export lets Apple call sites share core models. Public API changes need
Android and Apple consumer builds, not just a host package check.

The boundary is C/UTF-8 JSON with explicit buffer release; its current response
version/error/cancellation contract needs hardening. Low-frequency commands
may use JSON; frames, PCM and realtime poses must not. Preserve pause/playhead
through switches while keeping logical session, server job and account IDs
distinct. Build `RAVEQuestCore` with the open-source Swift/Android SDK matching
Hypnos's recipe; Apple's Xcode toolchain cannot cross-compile it.

Object audio is later roadmap work, not an existing Quest feature. Preserve
the current compressed bundle/governor/fetch-ahead behavior when extracting
scene/bundle formats and scheduling policy from RAVEFilm. Today their files
still mix portable code with Apple decoding/logging imports; do not link the
whole Apple film/audio target into Android or duplicate those policies in Kotlin.
