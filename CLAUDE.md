# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

**RAVE SDK** — *Robot-Assisted Vision Enhancements*, the **app-shaped** half of the RAVE
packages: general UI, app networking, on-device diagnostics viewing, the Persona camera,
and 2D/3D media conversion.

Its sibling is **RAVE Engine** (`../RAVEEngine`), the XR/game-shaped half — input, frame
diagnostics, RealityKit/CompositorServices scaffolding, PCVR.

**The two are siblings with no dependency between them, in either direction.** That is a
hard rule, not an accident: Engine's stated future is a Mac port, and it must be able to
get there on its own schedule without dragging visionOS-only SDK targets along. An app
that needs both simply links both. If you find yourself wanting to `import RAVEEngine`
here (or the reverse), the thing you want belongs in the app, or needs duplicating.

**The RAVE family is fixed at exactly these two packages.** Code shared across apps
becomes a **target inside SDK or Engine**, never a new third sibling package alongside
them — see `~/Projects/RAVEEngine/CLAUDE.md` → "About the planned `RAVEPCVR` target" for
the reasoning and the mistake it's guarding against.

## Build and test

```bash
swift test                                    # all host-runnable targets
swift test --filter RAVELogFilterTests        # one suite
swift test --filter "RAVELogFilterTests/searchMatchesBothFields"   # one test

# visionOS build — the scheme is "<name>-Package", NOT "RAVESDK"
xcodebuild -scheme RAVESDK-Package -sdk xros -destination 'generic/platform=visionOS' build
```

**`-sdk xros` is required.** Without it, `xcodebuild -destination 'generic/platform=visionOS'`
reports `** BUILD SUCCEEDED **` while compiling nothing, after printing
`Supported platforms for the buildables in the current scheme is empty`. A "successful"
build that names no source files did not happen.

`swift test` only exercises the framework-free targets. Anything guarded by
`#if os(visionOS)` is compiled by the `xcodebuild` line and by nothing else, so run both.

## Platform declaration

`Package.swift` declares `[.visionOS(.v2), .macOS(.v14), .iOS(.v17), .tvOS(.v17)]`. visionOS is the
product; macOS exists so `swift test` has a host to build for, and because `RAVEConsole`
genuinely runs there (Longwave's Mac app uses it); iOS is declared because an omitted
platform is not an excluded one — see the comment in `Package.swift`.

**The iOS, tvOS and visionOS floors are low for Apparition** (2026-11-13), whose device app reaches
iPhones stuck on iOS 18, older Apple TVs and headsets left on visionOS 2. Every other app here targets
26 or later, so it sees no difference. Xcode builds a package at its *declared* floor whatever the
app's, so every target here must build at 17 / 17 / 2. Code that needs newer says so with
`@available` on the type, the way the macOS 15 marks already work (`RAVEFilm` and `RAVESpatialAudio`
are iOS 18 for `Synchronization`, tvOS 26 for RealityKit; `RAVEPhaseStage`, `Pseudo3DStereoEngine`
and the `Window` scenes with launch behaviour are visionOS 26), or `if #available` inside a body.
**Check all three after any change:** `xcodebuild -scheme RAVESDK-Package -destination
'generic/platform=visionOS'` (and `iOS`, `tvOS`). The two lab executables (`RAVEFilmLab`,
`RAVEBrowserLab`) import AppKit and fail there whatever the floor; nothing else may.

**tvOS is declared** (2026-09-24) for Hypnos on Apple TV, and every target builds there.
What tvOS lacks is fenced with `#if !os(tvOS)`: pointer-driven views (`EQEditorView`), the
pasteboard, and the open-a-window half of the window-session registry (openWindow capture) and its App Intent. Check a tvOS build
(`xcodebuild -scheme RAVESDK-Package -destination 'generic/platform=tvOS'`) after UI changes.
**watchOS is not declared**, which blocks `worldcast/Worldcast`.

**The macOS floor stays at 14** because Longwave's Mac app deploys to 14.2. Code needing a
newer macOS marks its types `@available(macOS 15.0, *)` instead of raising the floor, as
`RAVEFilm` does for `Synchronization.Atomic`.

Guard visionOS-only code with **`#if os(visionOS)`**, not `#if canImport(SwiftUI)`.
SwiftUI imports fine on macOS — it is `CustomHoverEffect`, `glassBackgroundEffect` and
ornaments that do not exist there. Getting this wrong fails only under `swift test`, which
is easy to skip.

## Targets and where their notes live

Per-target notes are in `.claude/rules/*.md`, each with the paths it covers in its `paths:` frontmatter. Claude Code loads these automatically when it reads a matching file; other agents must read the matching file before editing those paths. Each target's one-line purpose is the table row at the top of its rule file.

- `.claude/rules/ravenet.md` — transport: app-declared readiness, generations, wake probing
- `.claude/rules/linux.md` — what builds on Linux, logging there, the POSIX WebSocket, how to test
- `.claude/rules/raveui.md` — what RAVEUI holds, why there is no XCUITest (and `RAVEA11y` strings are API), tab bar, window sessions, window manager, scoping
- `.claude/rules/raveui-players.md` — shared player controls (clocks, layouts, main-thread cost) and the mini player views
- `.claude/rules/raveui-viewer-hud.md` — visionOS viewer HUDs and retained window content / window push
- `.claude/rules/ravemediacore.md` — what the portable media target holds
- `.claude/rules/ravequestcore.md` — the Android/Quest C ABI, handoff notes, what must stay framework-free
- `.claude/rules/raveconsole.md` — log viewer and system monitor; which targets link `DebugLog` vs `DebugTrace`
- `.claude/rules/ravemedia.md` — what moved to vergence, audio EQ, model setup view, host duties, wire-format constraint
- `.claude/rules/ravemedia-hdr.md` — read before any HDR handling: the shared types, display convention, criteria, headroom
- `.claude/rules/ravemedia-stereo.md` — `PumpFrameSource`, packed stereo, subtitles in the eyes, decoder recovery for every player
- `.claude/rules/ravemedia-pump.md` — plane fit, backgrounding, frame timing, lookahead, off-main GPU work, shader bundle
- `.claude/rules/ravemedia-depth.md` — depth anchoring, budget, edge refinement, fixed convergence
- `.claude/rules/ravemedia-stills.md` — still depth, stereo still photos, AI 3D photos
- `.claude/rules/ravecamera.md` — Persona capture, H.264, framing, virtual and in-process cameras, feeds
- `.claude/rules/ravevoiceengine.md` — the one voice `AVAudioEngine` per process
- `.claude/rules/ravefacetracking.md` — Persona face tracking: Vision vs mesh reader, tuning, OSC
- `.claude/rules/ravebroadcast.md` — RTSP publisher and OBS client
- `.claude/rules/raveslideshowcore.md` — slideshow engine (builds on Linux)
- `.claude/rules/raveslideshow.md` — SwiftUI slideshow surfaces
- `.claude/rules/ravefilm.md` — film player, audio sources, governor, AVPlayer follower, CMTimebase deadlock
- `.claude/rules/ravefilm-picture.md` — compressed-picture taps, app-decoded pictures, audio tracks, picture tiers
- `.claude/rules/ravespatialaudio.md` — PHASE stage, live channel feed, measured defaults
- `.claude/rules/ravedevicesetup.md` — QR and sealed-file setup transfer, crypto rules
- `.claude/rules/ravecompanion.md` — pairing; the wire format is fixed (golden vectors, Windows Companion)
- `.claude/rules/ravedebugaccess.md` — debugging an app from a paired computer
- `.claude/rules/ravebrowser.md` — page driver safety rules, tab core, call layer, camera proxy, pausing
- `.claude/rules/ravellm.md` — the chat-model protocol and Ollama
- `.claude/rules/ravehome.md` — Home Assistant and HomeKit backends
- `.claude/rules/ravehealthworkout.md` — what is written to Health, when, and recovery
- `.claude/rules/raveconsent.md` — consent prompts for data leaving an app
- `.claude/rules/ravegithub.md` — GitHub device flow, token, redirect rule
- `.claude/rules/ravelauncher.md` — launcher tiles and pinned-shortcut rules (stored format)
- `.claude/rules/ravesearch.md` — fuzzy index configuration and parity defaults
- `.claude/rules/localization.md` — `scripts/l10n/` workflow; also read before localizing an app that opts in with `l10n.json`
- `RAVESupport` and `RAVEWatch` have no notes yet.

## How consumers use this

Nine apps under `~/Projects/`. During development each references this package as a
**local** Swift package (`XCLocalSwiftPackageReference`), so edits are immediate and need no
tag-and-push cycle. Once a target stabilises, tag it and switch that app to `.package(url:)`.

What each app is and where new code goes lives in `~/Projects/CLAUDE.md`; this table is only
the link list.

| App (directory) | Links |
|---|---|
| `Hypnos` (visionOS + iOS + tvOS + macOS; tvOS bench `Hypnos/TVLab`) | `RAVEUI`, `RAVEConsole`, `RAVEMedia`, `RAVESlideshow`, `RAVEFilm` (and through it `RAVESpatialAudio`), `RAVEDeviceSetup`, `RAVESearch`, `RAVECompanion` (pairing with a Vergence analysis coordinator, `RAVECompanionHTTPClient`), + Engine's `RAVEDiagnostics` |
| `Longwave` (visionOS + iOS + macOS) | `RAVEUI`, `RAVEConsole`, `RAVEMedia`, `RAVESpatialAudio`, `RAVECamera` (app + broadcast extension), `RAVECompanion` (the app, LongwaveMac, LongwaveiOS and the Companion), + Engine's `RAVEInput`, `RAVEDiagnostics` |
| `Raven` | `RAVENet`, `RAVEUI`, `RAVEConsole`, `RAVEMedia`, `RAVECamera` (app + broadcast extension), `RAVEBrowser`, `RAVELLM`, `RAVEVoiceEngine` |
| `RoboFrame/NativeClient` (visionOS + iOS) | `RAVENet`, `RAVEUI`, `RAVEConsole`, `RAVEMedia` (incl. AI 3D stills), `RAVESlideshow` |
| `VisionProHomeAssistant` (SpatialHome) | `RAVENet`, `RAVEUI`, `RAVEConsole` |
| `xrTimer` | `RAVEUI`, `RAVEConsole` |
| `AnythingUSDZ` (macOS + iOS + visionOS) | `RAVEUI` (`RAVEVolumeFit` for the visionOS volume preview), `RAVEConsole` (the log sheet) |
| `Oneiros` (visionOS + macOS) | `RAVEConsole`, + Engine's `RAVEInput`, `RAVEDiagnostics` |
| `halflife-visionos/LambdaVision` | `RAVEConsole`, + Engine's `RAVEInput`, `RAVEDiagnostics`, `RAVERig` |
| `spatial-ai-character` | `RAVEUI`, `RAVEConsole`, `RAVEBrowser`, `RAVECamera`, `RAVEVoiceEngine`, `RAVEBroadcast` (the stream's program feed), `RAVEConsent`, `RAVEFaceTracking` (through `CharacterKit`, which re-exports it), + Engine's `RAVEDiagnostics`, `RAVEPanel`, and `RAVERig` transitively through its own `CharacterKit` |
| `Apparition` (visionOS + iOS + tvOS) | `RAVEUI`, `RAVECompanion`, `RAVELauncher` (the visionOS Home tab), `RAVESupport`, `RAVEDebugAccess` (Settings > Developer), `RAVEGitHub` (a `github:owner/repo` source that is a private repository) |
| `Nexus` (visionOS) | `RAVELauncher` (Home), + Engine's `RAVESharedSpace`; its modules use `RAVEWindowScope` |

Read this from `productName = RAVE…` in each `project.pbxproj`, not from `import RAVE…` —
re-exports and typealiases hide a dependency from the import list.

**A green `swift test` here proves very little.** Local package references mean the
consuming app builds are the real integration test — a signature change compiles fine here
and breaks four apps. After changing a public API, build the affected apps:

```bash
cd ~/Projects/spatialstash && xcodebuild -project SpatialStash/SpatialStash.xcodeproj \
  -scheme SpatialStash -sdk xros -destination 'generic/platform=visionOS' build CODE_SIGNING_ALLOWED=NO
```

Three consumers are not visionOS-only, and they are the ones a new API breaks: Hypnos builds
for **iOS**, Longwave for **iOS and macOS** (it compiles the shared `Longwave/` sources into
`LongwaveMac`, so anything it links must be added there too), and Oneiros has a macOS target.
Anything they link must build for those platforms.

## Working on this codebase

Every target here is a **convergence of two or more existing implementations**, not a
greenfield design. The tuning constants, the ordering of operations and the guard clauses
were paid for on device, and the comments explaining *why* each is what it is are the most
valuable thing in the file. Preserve them when moving code; a constant with no explanation
is one someone will "simplify" back into the bug it fixed.

Corollary: when a behaviour differs between two source implementations, check whether the
difference is drift or a deliberate product decision before picking a winner. Sometimes the
right answer is to ship both and let the app choose.

**Wire-format compatibility.** Anything persisted by a consuming app —
`RAVEFingerBindingTable`'s JSON, `UserDefaults` keys — must keep decoding what is already
on users' devices. Existing blobs' field names and optionality are a constraint, not a
style choice.

**Commits are unsigned.** This is a personal (Ixion) repo, so its pre-push hook requires
signed commits and signing needs a physical key touch. Commit unsigned and leave signing
and pushing to the user.
