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

### There is no XCUITest in this package, and there cannot be

SwiftPM has no UI-testing product type, and XCUITest attaches to a *host app* — so the
shared views cannot be driven from here at all. The split is:

- **`Tests/RAVEUITests`** (a plain unit-test target despite the name) covers what is
  testable without a window: `RAVEGridColumnLayout` arithmetic, the `RAVECodableSize`
  archive shape, `RAVEA11y`'s identifier spelling, `RAVEWindowSessionRegistry` counting.
- **Spatial Stash's `SpatialStashUITests`** drives `RAVETabBar` and
  `RAVEWindowManagerView` for real, matching on `RAVEA11y` identifiers, because it links
  RAVEUI and has an app to attach to. A failure there is a bug report against this
  package. See `~/Projects/Hypnos/CLAUDE.md` → UI Tests.

That is why `RAVEA11y` exists and why its exact strings are treated as API: another
repository's tests compute them without linking anything of this app's. `RAVETabItem`
and both tab-bar buttons take an overridable `identifier` so an app whose display copy
is expected to change can pin something stable (Spatial Stash passes its enum case
names).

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

## Targets

| Target | Purpose |
|---|---|
| `RAVENet` | WebSocket transport: reconnect, keepalive, path gating, wake probing. Also builds on Linux (see below) |
| `RAVEUI` | Ornament tab bar, the Home ornament for pop-out windows (`raveHomeOrnament`), hover effects, grid column layout, window-session registry, window manager, window push (`ravePushWindow` + `raveWindowPushHost`: SwiftUI's `pushWindow` replacement since visionOS 27 stopped honouring the system one; ordinary callers hide in place, while UUID-keyed galleries opt into `raveRetainedWindowContent` to park their live UIKit window without a scene and return it in a fresh shell at the user; ornaments hide via `\.raveIsPushedAway`), shared player controls, `textFieldTapTarget()` (focus a text field from its row padding), `raveScreenTitle(_:)` + `RAVEScreenHeading` (a screen title that scrolls with the content on tvOS, where the bar's large title stays put over it; use them instead of a bare `navigationTitle` on any screen tvOS shows), subtitles (`RAVESubtitleTrack` parses WebVTT/SRT; `RAVESubtitleOverlay` draws a track on a host clock, for players that own their picture), mini player views (`RAVEMiniPlayerPanel`, `RAVEMiniPlayerBar`, `RAVEMiniPlayerPlaceholder`, `RAVEMiniPlayerLayout`: the drawing of an audio mini player, bound to nothing), `RAVEAppsBesideSpace` + `RAVEAppsBesideTriggerWindow` + `appsBesideSpace(_:)` (keep other apps' windows visible beside an open immersive space by flashing a window after it opens: an undocumented visionOS 27.2 behaviour; spatial-ai-character, Longwave), `RAVEVolumeFit` + `RAVEModelSize` + `RAVEModelSizePicker` (size and place a model in a volumetric window: life size, 50 % or fit, clamped and saying so when the volume is too small; `.origin` keeps a character's feet-centre origin, `.footprintCenter` centres a prop or scan; `apply` takes the volume in scene space and fits in the parent's, since a volume's content root isn't at the scene origin; lifted from spatial-ai-character for AnythingUSDZ), `RAVEModelTurn` + `RAVEModelTurnControls` + `raveModelTurnGesture(yaw:)` (turn that model: drag it round or step it an eighth of a turn from the ornament; `apply(…, yaw:)` turns before fitting so it stays on the floor; both apps' volumes) |
| `RAVEMediaCore` | Portable Foundation-only subtitle parsing, Jellyfin HTTP request construction, stream-quality/stall rules, Up Next ordering and skip-segment models/policy. RAVEUI re-exports it to preserve Apple call sites. Bitmap subtitle bindings are guarded by CoreGraphics availability. |
| `RAVEQuestCore` | Dynamic Swift library with a UTF-8 JSON C ABI for Hypnos's Android shell: Jellyfin login, paged catalog/search/home shelves, playback/watch reports, subtitles, skip discovery, download authorization, offline progress and stall decisions. Build only this product with the matching Swift Android SDK; the rest of the package retains Apple framework bindings. Build/deploy details live in `Hypnos/Quest/README.md`. |
| `RAVEConsole` | On-device log viewer over DebugTrace's log buffer, plus a GPU/process/thermal memory monitor |
| `RAVEMedia` | Core ML depth, the offline depth converter, and the windowed-stereo warp. Now a thin RealityKit/SwiftUI player over `~/Projects/vergence` (public, cross-platform), which holds the pipeline: the Apple engine in `VergenceApple`, and the Foundation-only half in `VergenceCore` (`PackedStereoLayout`, `Pseudo3DSettings`, `DepthRefinement`/anchoring/budget/shot mapping, `DepthHistogram`), which RAVEMedia re-exports (`VergenceExports.swift`) so `import RAVEMedia` still reaches them; their tests run there. Vergence is optional for the package: without a `../vergence` checkout, Package.swift leaves out RAVEMedia, RAVESlideshow, RAVEFilm and RAVEFilmLab (`needsVergence`), so apps that use none of them resolve without it; add a target that imports RAVEMedia to that set |
| `RAVECamera` | The Persona camera through `AVCaptureSession`, a realtime H.264 encoder, AVCC helpers, the loopback video framing, a virtual camera one app publishes and another subscribes to, and the camera feeds a page's camera proxy relays (`RAVECameraFeed`: the Persona, a loopback subscription, `RAVEInProcessCamera`) |
| `RAVEVoiceEngine` | One `AVAudioEngine` per process for voice: Apple's voice processing (echo cancellation, noise suppression, AGC) on the microphone, which every client shares, and an output every voice player plays through, so the cancellation hears all of them. Captures subscribe as a realtime sink (each IO buffer, the render thread) or a buffer tap; outputs hand over their nodes and a `connect` closure, and move to each new engine (releasing the microphone needs a fresh one). The session is moved only as far as needed and never back (`.playAndRecord` + `.mixWithOthers` once anything captures). Consumers: Raven's call bridge (`CallAudioEngine`), spatial-ai-character's speech, mouth and dictation; under Nexus they share the one instance, which is the point. Longwave's microphone uplink and dictation are the next candidates. Measured 2026-11-13: the headset's plain microphone cancels nothing, voice processing does not turn other apps down, and system-wide echo cancellation (`prefersEchoCancelledInput`) is not on visionOS |
| `RAVEFaceTracking` | The wearer's face from their Persona. `RAVEPersonaFaceTracker` captures the Persona camera (`RAVEPersonaCamera`) or loops a file, reads one frame at a time (late frames dropped) with the model `reader` names, and keeps the newest `FaceLandmarks`: Vision's `DetectFaceLandmarksRequest` (`.vision`, the default), or MediaPipe's face mesh and blend shape model through Core ML (`.mesh`, `FaceMeshReader`, three bundled models, 4.9 MB), which tells a wink from a blink. `FaceSolver` (framework-free) measures them in the face's own frame against a learnt or calibrated rest face and gives ARKit's 52 `FaceBlendShape`s (the ones a 2D face shows: lids, brows, jaw, smile/frown, pucker/funnel, stretch, mouth side) plus an `EyeLook` from the pupils; landmarks that carry a model's own scores (`modelShapes`, the mesh reader's) give the shapes from those instead, against their own rest values. `VRChatFaceOSC` turns a reading into OSC messages: VRChat's own eye tracking and avatar parameters (VRCFaceTracking v2 names or ARKit names). Consumers: spatial-ai-character (perform mode's avatar face); Longwave's PC VR path is the planned second (VRChat over OSC). macOS 15+ for the Vision API |
| `RAVEBroadcast` | Publishing to an RTSP server (mediamtx): `RAVERTSPPublisher` (ANNOUNCE/SETUP/RECORD, interleaved RTP over one TCP connection, Basic auth, optional RTSPS with a pinned certificate, RTCP sender reports, OPTIONS keepalive), `RAVEH264Packetizer` / `RAVEOpusPacketizer` (RFC 6184 FU-A, RFC 7587), `RAVESDPBuilder`, `RAVEBroadcastVideoEncoder` (RAVECamera's encoder reshaped for RTP: raw NALs, SPS/PPS in-band before each IDR) and `RAVEOpusEncoder` (AudioToolbox's native Opus; explicit RTP timestamps for a source on its own clock), and `RAVEOBSClient` (obs-websocket v5 to OBS on any host: challenge auth, serialized requests, a connect timeout; helpers for a near-live Media Source, a capture source's async delay filter and audio sync offset). Lifted from Longwave's `BroadcastCore` (2026-11-10) and companion `OBSWebSocketClient` (2026-11-14) when spatial-ai-character's program feed became their second consumer; Longwave still compiles its own copies until it switches. Builds on every declared platform |
| `RAVESlideshowCore` | Source-agnostic slideshow lifecycle (`RAVESlideshowEngine`), local sync payloads, display settings. Foundation + Observation only, builds on Linux |
| `RAVESlideshow` | The SwiftUI render surfaces and RAVEMedia adapters over `RAVESlideshowCore`, which it re-exports so `import RAVESlideshow` reaches the engine |
| `RAVEFilm` | The film player: HEVC/Dolby Vision picture on a host-clock timebase plus Atmos objects as spatial sources, fed by a `FilmAudioSource`: Hypnos's Jellyfin Atmos Objects plugin (`FilmServerClient`), or any source that can describe its sound as a scene, such as Hypnos's `DiscAudioSource`, which serves a disc's 5.1 as five pinned objects plus an LFE bed. Pictures come from the plugin's segments or a `FilmPictureSource`. A `FilmServerClient` built with a `FilmOfflineStore` answers every plugin request from a copy on the device (Hypnos's Library downloads), so offline playback runs the streamed code path. `FilmServerClient.encoding` fetches either the lossless FLAC groups or the plugin's compressed per-segment bundle (`FilmAudioBundle`: a mono AAC/Opus stream per channel, decoded in memory in parallel, loudest first, quietest dropped past a deadline); with a `governor` (`FilmAudioGovernor`, "Auto") each segment's encoding follows what the link has carried (every large transfer, the picture's included, is timed from first byte to last), capped by the path (the app supplies cost and an interface generation), stepping down at once and up after a quiet spell, and sending a total `budget` when even the lowest tier won't fit; the streamer fetches compressed segments up to 8 ahead of its decoded slots (`FilmStreamingAudioSource`, 48 MB of bytes), so a link that drops for a tunnel doesn't reach the sound. `AtmosObjectAudio` sizes its slot count to a 256 MB budget so large scenes don't balloon memory. `FilmPlayer.setSpeed` plays at another speed with the objects time-stretched at their own pitch (`FilmTimeStretch`: WSOLA whose splices every channel's callback shares, so the objects stay sample-locked). A film's picture can also come from another player: `FilmAVPlayerFollower` makes `FilmPlayer` follow an `AVPlayer` (`loadFollowing`, the picture a clock only via `FilmVideoPlayer.loadClock`; anchored on the item timebase's rate changes and time jumps, the player run on the host clock with its volume held at 0, held through the host's own hold while a segment is missing): Hypnos's video window plays object-audio films this way. Never observe a CMTimebase notification on `.main` (CoreMedia posts it holding the timebase's lock: a deadlock). `RAVEFilmLab` is its Mac bench (`scripts/run-film-lab.sh`) |
| `RAVESpatialAudio` | A PHASE sound stage fed by pull streams: positioned sources, head-locked beds, head-tracked listener, live room reverb; `RAVEChannelFeed` (live multichannel PCM → host-aligned per-channel pull streams), `RAVEHostClockAligner`, `RAVESpeakerLayout` (2.0/5.1/7.1). RAVEFilm re-exports it (tvOS film audio); Longwave's Moonlight surround feeds it |
| `RAVEDeviceSetup` | Hand an app's configuration, secrets included, to the same app on another device: the receiver shows a QR code carrying a fresh public key, the sender seals its payload to it (HPKE) and sends it over Bonjour. Or through a file, `RAVESealedFile`: sealed under five EFF words (Argon2id, ChaCha20-Poly1305) for AirDrop, Files, or two apps on one device |
| `RAVECompanion` | Pair a device with a companion computer and talk to it over authenticated channels: Bonjour announcement and knock (ports open only while a paired device asks), numeric-comparison pairing, a token per device with grants, TLS-PSK channels with per-connection identity proofs, the address link, the host's pairing server, presence (macOS) and port listener. Lifted from Longwave; its wire format, which the Windows Companion shares, is pinned by golden vectors |
| `RAVEDebugAccess` | Debugging an app from a paired computer, for an app that ships outside the App Store and offers its DebugTrace server as a setting. RAVECompanion's pairing with the roles turned round: the app on the device approves (six digits) and mints, the computer asks. `RAVEDebugAccess` (the app's side: paired computers in the Keychain as this-device-only, the pairing while the app's pairing screen is open, and `transport`, a `DebugTraceServer.Transport` of TLS 1.2 with a pre-shared key per computer plus an identify proof), `RAVEDebugAccessProtocol` (its own namespace `ravedebug`, ports 8692-8711, the opaque Bonjour record with one tag per paired computer) and, on macOS, `RAVEDebugPairedApps` / `RAVEDebugPairing` / `RAVEDebugProxy`, which the `rave-debug` executable (`Tools/rave-debug` builds and runs it) wraps: `pair`, `list`, `proxy`, `forget`. DebugTrace's `debugtrace-mcp` runs it, being dependency-free Python that can't do TLS-PSK. The one target that links both `RAVECompanion` and `DebugTraceServer`; here because DebugTrace can't import RAVESDK. The app owns every screen and when the server runs. First consumer: Apparition |
| `RAVEBrowser` | The browser tab core lifted from Raven: `RAVEBrowserTab` (owns its `WKWebView`, the WebKit quirk handling, hibernation), the `RAVEPageFeature` seam, `RAVETabHibernation`, `RAVEBrowserProfile`, `RAVEAddressInput`, and the opt-in call layer (`RAVECallFeatures`: identity, keyboard guard, WebRTC recovery, `RAVECameraProxy`). Plus a tool surface over a web view for a language model: navigate, read (bundled Readability), numbered elements, marked snapshots, click/type/keys/hover/drag/select/check/upload/scroll/find/wait, dismiss overlays, tiered JavaScript (`RAVEScriptPolicy`), real input on the Mac (`RAVENativeInput`, `RAVEBackgroundWindow`); built-in passkeys (`RAVEPasskeyFeature`: a `navigator.credentials` page script, a Secure Enclave key per passkey, rpId checked against the bundled Public Suffix List in `RAVEPasskeyRelyingParty`); `RAVEWebViewHost` (show and pause an app-owned web view); `RAVEPageAgent` (the model-driven loop); `RAVEBrowserLab` is its Mac bench |
| `RAVELLM` | A language model as the apps use one: `RAVEChatModel` (messages in, text out, JSON schema, streaming) and `RAVEOllama` behind it (`Host: localhost` for `tailscale serve`). Foundation only. PCC or the on-device model become further implementations; `RAVEBrowser`'s `RAVEChatPageModel` runs the page agent on any of them |
| `RAVEHome` | Home Assistant and HomeKit behind one `HomeBackend` protocol (extracted from Spatial Home, 2026-11-10; Hypnos's sleep timer is the second consumer). `HAConnection` (the HA WebSocket protocol on RAVENet's `RAVEWebSocketTransport`), `HomeKitConnection` (`HMHomeManager` lazily created in `activate()`, each `HMService` mapped to an `HAEntity`; **native macOS has no HomeKit module, so there it is a stub that reports "unavailable"** via `#if canImport(HomeKit)`), `HAEntity` (the universal accessory snapshot), `EntityIcon` / `DomainDisplayName` / `WeatherCondition`, `HAConfig`. On top: `HomeDesiredState` (what to put an accessory in, and `options(for:)` so a picker never offers "Lock" for a lamp), `HomeBackend.apply(_:toEntity:)` (awaitable, throws, unlike the fire-and-forget commands), `HomeActionTarget` (a saved action with the name, room and icon it had when picked, so it renders offline) and `HomeActionRunner` (runs a list, waits for readiness, retries once, returns outcomes). No UI and no persistence: the app stores the HA token in its Keychain. Logs through `DebugLog` only (URLs, ids and names `.private`, tokens `.sensitive`). HomeKit needs the `com.apple.developer.homekit` entitlement and a profile that carries it, which the wildcard sideload profile does not |
| `RAVEHealthWorkout` | A play session saved to Health as a workout (`fitnessGaming`, active energy), like Oculus Move. `RAVEWorkoutRecorder` (an actor: `start`, `addEnergy(start:end:kilocalories:)` with plain intervals, `finish(at:metadata:)` → the workout's UUID, `discard`, `resume(from:)`) over `HKWorkoutBuilder`, since visionOS has no `HKWorkoutSession`/`HKLiveWorkoutBuilder`; `RAVEWorkoutSessionState` (Codable ledger an app persists to finish after a relaunch); `RAVEWorkoutHealth` (authorization, write access, the latest body mass, and a read-back of other sources' heart rate and energy over a session for calibration). The motion→kcal estimator is RAVEEngine's and is never imported: the app joins them. Builds everywhere; on tvOS (no HealthKit) and native macOS (no Health store) it reports `.unavailable`. First consumer Longwave (PCVR), then spatial-ai-character |
| `RAVEConsent` | Asking before personal data leaves an app's hands: `RAVEConsentCenter` (rules: grants keyed by kind and destination, "for 15 Minutes", supersede, history, a `status` with ids and decisions only), `RAVEConsentRequest` (kind, destination, title, detail, a `RAVEConsentPreview` of the exact payload: image or text), `RAVEConsentKind` (open: each app names its own). `RAVEConsentWindow` + `.raveConsentPrompts()` show it in a utility-panel window on visionOS/macOS (an immersive space has nothing a system alert could attach to) and a sheet on iOS/tvOS. Grants are in memory only. First consumer is spatial-ai-character (screenshots; Health next). In SDK, not DebugTrace: it ships in App Store builds, and DebugTrace cannot import RAVESDK, which depends on it. Logs through the small `DebugLog` product only (no trace builder, registry or server linked) |
| `RAVEGitHub` | GitHub sign-in without a browser redirect, a server or a secret (extracted from Longwave 2026-12-04, Apparition the second consumer). `GitHubDeviceFlow` (`requestCode(client:)` then `pollForToken(_:)`: show the person a short code, they approve it at github.com/login/device; honours `authorization_pending` and `slow_down`; `pause` is injectable for tests), `GitHubDeviceFlow.Client` (the public client id and scope: `.copilotCLI` is what Longwave has always used, `.readPrivateRepositories()` is `repo` alone; **the borrowed Copilot CLI id makes the approval screen say "GitHub Copilot CLI"**, so an app that is public should register its own OAuth app with device flow on), `GitHubTokenStore` (one Keychain slot per service, `AfterFirstUnlockThisDeviceOnly`), and `GitHubRedirectPolicy` (a private release asset redirects from `api.github.com` to a signed storage URL that has no use for the token; kept off it as least privilege, not because it was seen to fail: a request that kept it still downloaded on 2026-12-04, and the reported S3 HTTP 400 was not reproduced): `sanitized(_:)` keeps the token on `api.github.com`/`github.com` over https and nowhere else). Links only `DebugLog`. **Longwave still carries its own copy** (`Shared/Agents/GitHubDeviceFlow.swift`) until it links this target; moving it needs the package reference added to its Xcode project and a build of all three platforms. |
| `RAVELauncher` | A launcher screen: `RAVELauncherView` lays out `RAVELauncherSection`s of `RAVELauncherItem` tiles whose `RAVELauncherAction`s the app defines (open by URL through `.open(_:name:)`, a menu of choices, anything async that returns a status line). Plus the shortcuts other apps ask to pin: `RAVELauncherShortcutRequest` (parse and build `<scheme>://launcher-shortcut?…`, bounded, an icon required), `RAVELauncherShortcutStore` (UserDefaults JSON + icon files, observable), `RAVELauncherShortcutRequestView` (the approve sheet) and `RAVELaunchLinkEditor`. Lifted from Apparition's visionOS Home tab; the super-app host is meant to be its second consumer. Builds on every declared platform |
| `RAVESearch` | Typo-tolerant, weighted search over a few text fields per item, in memory: `RAVEFuzzyIndex` (exact, prefix, one typo, substring, two typos; every query word must match; per-field weights; an inverted index, so tens of thousands of items search in milliseconds), `RAVEFuzzyOptions`, and `RAVEFuzzyText` (folding, HTML to text, highlighted excerpts). Lifted from Worldcast's episode search and Hypnos's music search. Foundation only, builds on Linux (excerpts lose their bold there). First consumer is Hypnos (music); Worldcast's own copy is pinned to its backend's JS and can adopt this one without a ranking change (`WorldcastParityTests` runs its fixtures through this index) once it can link RAVE |

### Linux: the portable targets

`RAVENet`, `RAVEMediaCore` and `RAVESlideshowCore` build and test on Linux,
for RoboFrame's Pi kiosk (`RoboFrame/swift-kiosk`, whose protocol client is
RoboFrame's own `RoboFrameKit`, built on `RAVENet`). When the
manifest is evaluated on Linux it drops every other target and product (the
`#if os(Linux)` block at the end of `Package.swift`), so a plain `swift build` /
`swift test` there works; add a target to that list only once it builds there.

- Logging goes through DebugTrace's dependency-free `DebugLog` product, which builds on
  Linux: `RAVENetLogMessage` is `DebugLogMessage` on every platform and `RAVENetOSLogger`
  is a `DebugLogger`. On Linux the facility's system sink writes to stderr (info and up
  unless `RAVE_LOG_DEBUG=1`, every non-`.public` value withheld unless
  `RAVE_LOG_PRIVATE=1`). It replaced RAVENet's own stand-in message type and stderr
  logger (2026-10-31). The package manifest keeps `DebugLog` in the Linux target set
  because DebugTrace's own manifest drops everything but `DebugLog` there.
- `ws://` on Linux goes through `RAVEPOSIXWebSocket`, RAVENet's own RFC 6455
  client on a plain TCP socket: FoundationNetworking's `URLSessionWebSocketTask`
  (libcurl) keeps most of a core busy while a socket is open, even an idle
  one. `wss://` still uses the task (no TLS in the POSIX client).
  `RAVEWebSocketConnection` picks one; the transport sees the same shape either
  way. There is no `NWPathMonitor`, so the path counts as always satisfied.
- Test with the `swift:6.2.4-noble` Docker image (arm64, matching the Pi). The
  RoboFrame worktree's packages have to be copied under `~` first: Colima
  doesn't share `/private/tmp`.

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

### RAVEBrowser — a model uses pages the way Chrome MCP does, with nothing per site

`RAVEPageDriver` borrows a `WKWebView` and claims nothing on it — no navigation or UI
delegate, no user scripts — so it can sit on top of any host's view (spatial-ai-character's
`ScreenPanel`, Raven's assistant over its tabs). The rules that keep it site-agnostic and safe:

- **Everything runs in its own `WKContentWorld`.** The page can't see or redefine the
  helpers, and element refs live in that world's global, so a navigation (fresh document,
  fresh global) makes an old ref throw `stale ref N` rather than hit something else.
- **Running the caller's JavaScript is tiered, and the app decides** (`RAVEScriptPolicy`,
  fixed when it makes the driver, default `never`). Page text reaches the model, and a model
  talked into running script can do anything the page can, so: `never` for
  spatial-ai-character (unattended ambient browsing), `ask` for Raven's assistant
  (`RAVEScriptSessionConsent`: asked once per chat), `always` for Raven for Mac's agent
  harness. `evaluate` runs in the page world; JavaScriptCore parses the source first to tell an
  expression from statements, so nothing runs twice. An agent is offered the action only when
  the policy allows it.
- **Refs, not coordinates.** `elements()` numbers what is visible *and not covered* (it
  hit-tests each centre, walking open shadow roots), `snapshot(marks:)` draws those numbers
  in Core Graphics — never into the page, so nothing flashes on the user's screen — and a
  vision model answers "click 12". `click(x:y:)` exists only as a fallback.
- **Input is real on the Mac, synthetic elsewhere.** A macOS web view in a window gets
  `NSEvent`s straight to its responder methods (`RAVENativeInput`): clicks, keys and
  `insertText` arrive `isTrusted`, measured in the tests, also in a background window that
  is not key. Two exceptions, both measured or forced: WebKit ignores a pointer *move* into a
  window that is not key, so hover checks the page saw it and falls back (with a `note`); and a
  right click or a press on a `<select>` is always synthetic, because AppKit answers both
  with a menu it tracks modally on the main thread. visionOS and iOS have no public way to
  inject a touch, so there typing goes through the prototype's `value` setter (React-style
  inputs notice) and events are `isTrusted == false`. Each action reports `via`.
- **Mac windows for pages never take focus** (`RAVEBackgroundWindow`): an accessory process
  (Oneiros's harness mode), the window ordered behind everything, and WebKit's occlusion check
  off for the view (SPI, guarded) so a covered page still renders. The tests and
  `RAVEBrowserLab` run this way; `--watch` puts the Lab's window in front, still never key.
- **New-window links are followed in place**, because a web view with no UI delegate
  silently drops them.
- **Iframes, cross-origin included, through `RAVEPageFrames`** (every `RAVEBrowserTab` has
  one: `tab.frames`, and `tab.driver(scripting:)` wires it in). Each frame announces its
  `WKFrameInfo` from the driver's isolated world — WebKit offers no public frame list — so
  `elements` numbers what is inside iframes after the page's own (`inFrame` names the host),
  moved into the page's viewport, and every ref action runs in its frame; a real click in an
  iframe is trusted like any other. Placement matches a frame to its parent's iframe by
  `src`; an unmatched frame is listed only for `scope: page` and pressed synthetically.
- **`RAVEPageSupport` is for agent tabs only**: console, exceptions, `fetch`/XHR/resource
  timing, dialogs answered without UI (OK for alerts, Cancel otherwise unless
  `answerNextDialog`, once), downloads to a folder, file choosers from staged files, and an
  event list an action's result can quote. It wraps `console`/`fetch` in the page world, where
  a page can see them, so "off means absent" for people's tabs. An opaque-origin document
  (`loadHTMLString` with no base URL) reports its own errors as "Script error.".
- **`RAVEBrowserTab` answers what WebKit asks**: dialogs, downloads, file choosers (Mac),
  responses and new windows go first to features conforming to `RAVEPageEventHandler`, in
  order; then the Mac shows a sheet on the tab's window, elsewhere WebKit's no-delegate
  default stands. Downloads happen only with `downloadDirectory` or a handler, so an app that
  sets neither behaves as before. The delegate methods are pinned by a `responds(to:)` test.
- **`read()` is Mozilla's Readability** (`Resources/Readability.js`, Apache 2.0, v0.6.0 —
  Safari's Reader has no API). It reads a *copy* of the DOM, so overlays don't matter to it;
  `dismissOverlays()` is the heuristic for when the page itself has to be usable.

`swift test` runs the scripts against a real `WKWebView` on macOS (local fixtures, no
network). The driver needs WebKit, so tvOS gets the model types only.

**`RAVEPageAgent` is the loop, and every consumer runs the same one.** A model reaches a
goal one action at a time (click, type, scroll, find, read, back, navigate, done) through
the driver; the instructions, the step's JSON schema and the turn format live here, and the
consumer supplies only a `RAVEPageAgentModel` (Ollama, the on-device model, anything). Turns
are **self-contained and bounded**: the current page (outline, optional marked snapshot),
one line per earlier step, and the previous result. That is the fix for the first version,
which re-sent the whole conversation each turn and grew a 12B model's step time from 6 s to
50 s within one task. Also load-bearing: `read` continues where the last read stopped
("part 2 of 9"), because re-reading from the top never reaches what is further down and a
small model will keep trying; an action that changed nothing is said so; the same step with
the same result three times ends the run; and a ref whose element a feed re-rendered is found
again by role and link (`R.meta`) instead of failing.

**`RAVEPageAgent` offers `script` only when the driver's policy allows it** (the turn's
`actions` drive both the instructions and the step schema), and stops offering it for the run
once the person declines, so a small model never loops on a tool it cannot have.

**`RAVEBrowserTools` is the catalog every host serves** (decided 2026-10-20): the page tools
as DebugTrace `DebugEndpoint`s, so validation, did-you-mean, the envelope, hints and MCP
(images as image content) come from DebugTrace's registry rather than another copy of them.
A host passes what differs: a name prefix (spatial-ai-character's `web…`; none for Raven for
Mac's harness), the context parameters every tool takes to find its page (`tab`; `page` and
`wake`), a `resolve` from arguments to `Target(driver, support)`, and whether `evaluate` and
`upload` are offered. An action's reply carries `events` (dialogs, downloads, new windows,
console errors) when the target has `RAVEPageSupport`. `tabEndpoints(host:)` adds tab tools
over a `TabHost` (`tabs`, `tabOpen` with a `throwaway` profile, `tabClose`, `tabSelect`,
`resize`).

**`RAVEBrowserLab` measures that loop on the Mac**, no headset: `swift run RAVEBrowserLab
--model gemma3:12b [--task id] [--text-only] [--watch] --verbose`. The page runs in a real
window — WebKit treats a page in no window as hidden and stops rendering it, the same fact
the pause relies on — kept behind everything unless `--watch`, and success is judged from
the URL a task ends on, not from what the model says. Fixed tasks on Wikipedia and Reddit; `--list` names them.

**The tab core and the seam** (decided 2026-09-28, built 2026-10-17 by splitting Raven's
`BrowserTab`). Three apps want a web view, and each wants a different shell around it: Raven is
the full browser, spatial-ai-character has a screen in the room and a call window, Longwave
plans web panels pinned to the hand. So this target holds the web view **with nothing
spatial**, and nothing unique to a site:

- **`RAVEBrowserTab`** owns its `WKWebView` for its whole life and handles what every
  WebKit app runs into: KVO on url/title/back/forward/progress (same-document navigations
  fire no delegate callback), reload-when-visible after a content-process death (owed, not
  done, while hidden), the Safari UA tail and `.desktop` mode, hibernation and lazy restore
  (about:blank before release, never `stopLoading()` after it), capture state, media
  permission (`.prompt` unless the app answers). Its header carries Raven's measurements;
  read it before changing any of that. Shown through `RAVEWebViewHost`.
- **`RAVEPageFeature`** is the seam. A tab's features install their scripts and handlers
  once, at birth, on the tab's one `WKUserContentController`, **in the order the app lists
  them**: that order is the script order, and the scripts that wrap `getUserMedia` chain in
  it. They get `attach(to:)` per web view, `pageWillNavigate()` at navigation and
  hibernation, may block hibernation with a reason, and `close()`.
- **`RAVETabHibernation`** (opt-in per tab, `hibernation: .shared`; only for an app that
  reports `setVisible`), **`RAVEBrowserProfile`** (the data-store half of a profile; the
  default id is persisted by apps and fixed), **`RAVEAddressInput`** (the address bar's
  security boundary; the search template is the app's).
- **The call layer**, opt-in features (decided 2026-10-17, when spatial-ai-character needed a
  Meet call inside its own app, since an open immersive space hides other apps' windows):
  `RAVEPlatformIdentityScript`, `RAVEKeyboardSuppressionScript`, `RAVEWebRTCRecoveryScript`
  and `RAVECameraProxy`, in that order (`RAVECallFeatures.make`). The reporting scripts post
  to a handler the app names; `RAVEPageReports` logs them for an app with no diagnostics.
  The `__raven…` page globals and the `ravenReplay` handler keep Raven's names on purpose:
  the app's other scripts and the moved tests key on them.

**`RAVECameraProxy` paints a page's camera from a `RAVECameraFeed`.** Three modes: the
Persona (device-exclusive, retries, and every failure falls back to WebKit's camera), the
avatar (fails closed: an offline card on the same track and a resubscribe every 2 s, never
the real camera), and **`.virtualDevice`**, which never asks WebKit for a camera at all. A
combined request sends WebKit the audio half only, and the page sees a device that exists
only in the script: listed by `enumerateDevices` (stable id, before and after permission, in
place of the real camera entries), `granted` by `permissions.query`, and named the same by
`getSettings`/`getCapabilities`/`getConstraints`/`label`, whatever `deviceId` the page asks
for. Meet rejects a track whose `deviceId` matches nothing in its device list (measured on a
synthesized microphone in Raven), which is why all of it has to agree. The relay is tuned
for lip sync (3 in flight, keyframe on drop, `callAsyncJavaScript` arguments). Raven's
instant replay rides on it through the extension point: `RAVECameraProxyTap` sees every
unit, configuration and feed start/stop, and `beginSubstitution`/`sendSubstitute`/
`endSubstitution` replace what the page receives. `RAVECameraProxyFailClosedTests` drives
the real script in JavaScriptCore, all three modes.

Still planned here, not built: **transparent pages** (a non-opaque view plus a page feature
that clears the page's own background, for overlays) and the **pausing** container below.

**Not here:** Raven's ad blocker (its filter-list converter, AdGuard's SafariConverterLib, is
GPL-3.0 and would carry GPL into every app linking this target), the native player, call
audio (EQ, leveler, relocation), camera replay, screen share and the broadcast extension,
page diagnostics, or anything else written for particular websites. Those stay Raven's,
attached through the seam. The panel that shows a page in the room is **not** here either.
It is RAVEEngine's `RAVEPanel`, content-agnostic, and the app puts a browser view into it;
neither package imports the other. Raven's UI shell (tab strip, toolbar, window model) has
not moved; it is still optional.

**Pausing: WebKit will not do it for us** (measured on the AVP, 2026-09-28, a page counting
its own `requestAnimationFrame` calls and 100 ms timer ticks). A page in a RealityKit
attachment runs at the full ~120 animation frames/s and reports `visibilityState ==
"visible"` while the screen is 2 m behind the user, while its entity is `isEnabled = false`,
and even after the entity is removed from the scene. `isHidden = true` on the `WKWebView`
changes nothing either. **Taking the web view out of its superview** is what WebKit honours:
animation frames drop to 0/s, timers throttle to ~0.4/s, the page gets a real
`visibilitychange` to hidden (which video and chat sites act on), and the page's JS can still
be read. Putting it back resumes at once (~130 frames in the next half second) and it draws
normally. So the pause API will be a container view this target owns: the representable
returns the container, pausing moves the `WKWebView` out of it and back, and SwiftUI never
sees a change. It also calls `setAllMediaPlaybackSuspended`, since whether a hidden page's
media keeps playing is not measured yet. Deciding *when* nobody can see the page is the
panel's job, not this target's.

### RAVENet — the transport never decides it is ready

This merges two independently-hardened clients (Spatial Stash's `RemoteWebSocketClient`,
Spatial Home's `HAConnection`). The seam that makes it work: **readiness is app-declared.**
Stash promotes on the first inbound frame; Home promotes on a parsed `auth_ok`. Neither
rule generalises, so:

- the app calls `markReady()` — the only place `retryCount` resets, and where keepalive starts
- frame and state events carry a socket `generation`; app calls pass it back so decisions
  about a replaced socket are discarded. Internal pings capture their socket and recheck
  ownership/readiness/cancellation after building a frame; deadlines and backoff retries
  retain their owner too.
- `requiresHandshake` gates normal sends until ready and permits one `sendHandshake`
  response per socket. A request-timeout deadline recovers a silent handshake. The app
  calls `rejectHandshake` for a protocol rejection: `handshakeRetryLimit` bounds clean
  retries (Spatial Home uses one); repeated rejection halts until explicit `start()`.
  The rejection budget resets after a minute of healthy traffic, not merely `auth_ok`.
- fatal-vs-retryable comes from the app's `failurePolicy` closure
- even the keepalive ping frame is app-supplied (the two apps send different shapes)

It moves `String` frames and nothing else. Message framing, auth handshakes,
request/response correlation and subscriptions all live above it, in the app.

An `actor`, so it serves both concurrency conventions in the app fleet without either
converting. `RAVETransportFailure` decomposes the error into domain/code/description rather
than carrying `any Error`, because `Error` is not `Sendable` and this crosses an actor
boundary.

The **stale-completion guard** after `await task.receive()` — checking `task === webSocketTask`
on *both* the success and error paths — is load-bearing. Only one of the two source
implementations had it on both.

`probeOrReconnect()` is what a scene-phase wake should call, not `forceReconnectNow()`:
visionOS flutters `scenePhase` on gaze shifts, and unconditionally reconnecting churns the
server. `forceReconnectNow()` deliberately does *not* reset `retryCount` — resetting it
there is a reconnect-storm generator.

### RAVEUI — the bar is shared, its contents are not

The tab-bar button was byte-identical in three apps. What is *not* shared is what the bar
contains: one app puts a slideshow launcher past a divider, one puts live broadcast
indicators, one puts nothing, and two gate tab visibility on their own settings. So
`RAVETabBar` takes the tabs plus a trailing `@ViewBuilder` accessory and the app keeps
deciding both.

`onSelect:` exists because a plain selection binding cannot observe re-selection of the
already-current tab, which one app uses as a pop-to-root gesture.

`RAVEWindowSessionRegistry` and `RAVECodableSize` are both wired into Spatial Stash and
Spatial Home; both apps deleted their local twins. The size type was the one that needed
thinking about, because window *values* persist through scene restoration — swapping it is
a compatibility decision, not a rename. It was safe here only because both twins were
byte-identical to this one: same `width`/`height` property names, so the archived
`{"width", "height"}` payload is unchanged and `Codable` never records the type's name.
Anything with different property names would need a migrating `init(from:)`, not a swap.

**`RAVEOpenMainWindowIntent`** is the workaround for a visionOS gap: an icon tap with any
window alive anywhere skips the launch-scene machinery and *summons the nearest window to
the user* (dragging pinned windows out of their rooms) — no public API redirects that
(forums 748187/789355). The intent lets Siri/Shortcuts open a fresh main window instead.
Design points that will look like bugs if lost:

- It **always opens a new main window** — a registered main may be parked in another room
  (registration tracks scene existence, not visibility), so no-op-when-one-exists would
  fail exactly the case the intent exists for. The single exception: a main window that
  registered within the last few seconds means *this activation* already presented one
  (restoration / `defaultLaunchBehavior(.presented)` / an app-delegate fallback), so it
  skips. Its settle delay is deliberately longer than typical app-side "ensure main
  window" delays so it observes their result instead of racing them.
- Hosts must capture actions with `captureOpenWindowAction()` on every scene root, count
  mains with `registerAsMainWindow()`, and add two app-target pieces a package cannot
  provide: an `AppIntentsPackage` conformer listing `RAVEUIAppIntentsPackage` (a
  **standalone struct** — the `App` struct is MainActor-isolated and can't satisfy the
  nonisolated protocol under Swift 6) and an `AppShortcutsProvider` with Siri phrases.

**`raveHomeOrnament`** puts a Home button under a pop-out window, because visionOS brings back
whichever windows were last open and a pop-out can return alone with no way to the main one.
The ornament is shared and the action is the app's: Longwave opens a value-keyed main window,
Spatial Home goes through its app model, spatial-ai-character dismisses and reopens a main
window that is still open (the summon rule below). Longwave's `HomeOrnament` and Spatial
Home's console/system ornaments are the copies it was lifted from and can move onto it.

**`RAVEWindowRegistry` / `RAVEWindowManagerView`** are the user-facing window inventory —
distinct from `RAVEWindowSessionRegistry`, which answers the narrow lifecycle question
("is a main window up, how do I open one?"). Longwave's Sessions tab and Spatial Stash's
Windows tab converge here.

**Summon is a recycle, not a recall, and that is the whole point.** Longwave's original
summon called `openWindow(id:)` against the live scene to drag it to the user. On
visionOS 27 that exact call can activate a parked scene *without re-attaching it to a
compositor placement*: the window is then permanently invisible and non-interactable while
the scene keeps reporting itself active, `isHidden == false`, `alpha == 1`. Nothing
app-side recovers it — geometry round-trips do nothing and views added afterwards never
get a layout pass. So `summon` dismisses and reopens instead, which serves both the
other-room case and the orphaned-scene case. Reproduces with the stock Clock app; Spatial
Stash keeps the Feedback write-up at `internal_docs/visionos27-invisible-window-feedback.md`.

Design points that will look like over-engineering until they bite:

- **`recreate:` is what makes the recycle race-free.** A fresh value carrying a new
  instance id cannot match the scene being torn down, so dismiss and open can be issued in
  the same turn. Without one, `reopenRequiresTeardown` makes the reopen *wait* for the old
  scene to unregister — otherwise the open just recalls the dying scene. Value windows with
  a UUID id want `recreate:`; `.singleton` (plain `Window`, addressed by id alone) and
  identity-is-the-content values cannot have it.
- **The factories are `@MainActor`** so they can capture non-`Sendable` app window values
  into the `@MainActor` action closures. Making them nonisolated forces every consuming
  app's window value to be `Sendable`, which they are not.
- **The registration token is not the window value's id**, because a recycled window comes
  back under a new value and must not inherit the dead scene's row.
- **`RAVEWindowScenes.destroyAll(except:)` goes underneath SwiftUI on purpose.** A scene
  that never ran `onAppear` never registered — which is exactly what the launch-time
  variant of the same bug produces — so the bulk escape hatch walks UIKit's
  `connectedScenes` rather than the registry.
- **A manager hosted inside a managed window leaves itself off the list** via
  `EnvironmentValues.raveWindowToken`, which the modifier publishes into its subtree. That
  is what lets an app register its *main* windows too, so a second main parked in another
  room is recoverable — Longwave's version had to exclude "main" wholesale.

**Several apps in one process (Nexus modules): scope the window helpers.** Both registries and
`destroyAll` assumed the app was alone in its process, and in Nexus one module's "Close All
Windows" would have closed the launcher and every other module. A module now:
- names its windows with a prefix (`convolution.main`) and sets `.raveWindowScope(.prefix(…))`
  on its scene roots, so `RAVEWindowManagerView` lists only its windows;
- passes the same scope to `RAVEWindowScenes.destroyAll(except:in:)` / `hasWindows(besides:in:)`;
- makes its own `RAVEWindowSessionRegistry(mainWindowID:)` and sets `.raveWindowSessions(_:)`,
  so `registerAsMainWindow()` and `captureOpenWindowAction()` count its main window.

The scene ids come from `RAVEWindowScenes.sceneID(of:)`, which reads SwiftUI's undocumented
`com.apple.SwiftUI.sceneID` from the session's `userInfo` (read on visionOS 27: each group's
id, windows and immersive spaces, present before a scene draws). If it goes away, scoped calls
match nothing and close nothing. A standalone app changes nothing: the defaults are `.process`
and `.shared`. `RAVEOpenMainWindowIntent` stays on `.shared`, the host app's.

Labels are re-pushed on change (`RAVEWindowLabel` is `Equatable`) so a row can carry a live
subtitle — Longwave's connection names, Stash's media titles. The action closures are taken
once, which is correct: a window's identity never changes after it opens.

**Longwave has not been migrated yet** — it still runs its own `WindowSessionRegistry` +
`SessionsView`. The API here was shaped against both apps, but its migration is not
mechanical: Longwave's registry does double duty, since `sessions` is also read for
*functional* decisions (the Native window hides its inline audio UI while the popped-out
audio window is alive). That consumer needs a home before the local copy can go, and the
Mac target compiles the same sources.

**Player controls are shared; playback clocks are not.** `RAVEPlayerControls`
accepts `RAVEPlayerControlState`, commands and a feature accessory row. Hypnos's
FilmPlayer, its general video transport and Raven's browser-driven stereo bar
use it. Native SwiftUI scrubbing seeks only on release. Scrub and accessory
scroll lifecycles must hold the host's auto-hide timer; labels need the explicit
`ravePlayerControlLabel()` hit area. RealityKit pictures put these controls in
an ornament, not a 2D overlay inside the picture's depth region.
**A playhead that moves many times a second goes in a `RAVEPlayerClock`, not
the state.** In the state, every report renders the whole bar again, and the
strip then measures all six ways of filling its row (`ViewThatFits`): a video
window's 30 reports a second held the Vision Pro's main thread at 83-98 % with
the bar up (2026-11-14). Given a clock, only the timeline reads it, and it
draws the playhead rounded to what it can show (`PlayerTimelineRow.step`: a
second at most, a point of the scrubber at least) through an equatable view;
with the clock frozen the same scene used 24 %. A clock SwiftUI can't observe
(a CoreMedia timebase) passes a `refresh` interval. **The moving row is drawn
over a hidden still copy of itself** (the state without the playhead, constant
scrub bindings), so a step of the playhead lays out that row alone: as a plain
child of the strip's `VStack`, every step re-ran the strip's layout and its six
`ViewThatFits` rows, 35-50 ms on the Vision Pro, a stall once a second in
Hypnos's HUD (2026-11-15). Anything else on the bar that changes during
playback (the `details` readout) still re-lays the strip out, so feed it only
real changes.
The control sizes itself, so hosts need no width: an ornament proposes none and
takes the ideal, which once collapsed the bar to ~237pt (`PlayerControlsWidth`
answers natural width on visionOS, a compact one elsewhere so measure-then-fit
hosts such as Hypnos's iOS ornament shim lay it at full width). A host that
wants it as wide as its window frames it.

Two layouts. `.stacked` (Raven, tvOS) is timeline, transport, accessory row.
`.strip` (Hypnos's players, 2026-10-23) is two rows: the timeline across the
whole width with the time left, then previous/next (`RAVEPlayerNavigation`)
around the transport, volume, the state's `details` readout ("1920×1080 ·
23.976 fps", `VideoPictureFormat` in RAVEMediaCore) and the accessories, then
`pinned` and More. Accessories carry a priority 0…3 and read
`ravePlayerAccessoryRoom`: the strip tries six fits (`StripFit`) from most to
least, dropping accessories by priority, then the details, then
previous/next, and More shows what the chosen fit left out (the host reads
the same room with `ravePlayerControlsInMenu`). It replaced a one-row
`.compact` bar whose accessories collapsed into More all at once, which is
what hid most of Hypnos's buttons. `markedRanges` draws skippable segments
just under the track (iOS, macOS), or on visionOS, whose slider track is a pill as tall as the slider, as a line inside
it clipped to its rounded ends, so a segment running to either end of the film is cut by the curve.

### RAVEConsole — separate from RAVEUI on purpose

Two of the five consuming apps want a log viewer and have **no tab bar at all** to hang one
off (Spatialcraft; Lambda renders through CompositorServices). Hence a
separate target rather than a corner of `RAVEUI`.

**The console tails DebugTrace's `DebugLogBuffer`, not `OSLogStore`.** Every RAVE target
that logs, and every app, logs through `DebugLogger`, a drop-in for `os.Logger` with the same
methods and `privacy:` spelling. It keeps each line in an in-memory ring and forwards it to
the unified log. Don't go back to `OSLogStore` for the live view, for two reasons measured
on 2026-09-29:
- Every read makes `logd` scan the whole system archive (~1.9 s flat on macOS 27, charged to
  `logd`). A 1 s poll slowed visionOS apps to a crawl.
- The OS keeps no `.debug` lines and drops `.info` ones within minutes, so a console opened
  late showed almost nothing.

Lines from code still on plain `os.Logger` (Apple frameworks, anything unmigrated) don't
appear in the console. Debug traces carry them in `system-log.txt`, in development builds.

- **Polling is reference-counted.** `addViewer()`/`removeViewer()` gate the twice-a-second
  pull from the buffer. The store's copy is released when the last viewer leaves; the shared
  buffer is not, because traces read it.
- **The screen and the clipboard differ.** Rows show `message` (private values in full in
  development mode). Copy exports `exportMessage` (private values withheld, redactor
  applied), because a clipboard usually ends up in an LLM chat.

The toolbar carries DebugTrace's `DebugTraceButton`. `RAVEConsole` links the whole DebugTrace
product (it reads `DebugLogBuffer` and the redactor, and hosts `DebugTraceUI`), and so does
`RAVEBrowser` (its tool surface is a set of `DebugEndpoint`s). **The other logging targets
(`RAVENet`, `RAVEMedia`, `RAVECamera`, `RAVESpatialAudio`, `RAVEFilm`, `RAVEDeviceSetup`,
`RAVEConsent`, `RAVECompanion`, `RAVEGitHub`) link only DebugTrace's `DebugLog` product**: `DebugLogger`, the privacy labels
and the sink hub, with no dependencies. Their lines reach the in-app console and traces
because the app links DebugTrace, which adds its sinks to the same hub; a new target that
only logs does the same, and one that needs `DebugSurface`, the redactor or the UI links
`DebugTrace`. This is why `RAVEConsent` is not weighed down by the trace builder. Neither
product links a RAVE package, so this adds no cycle.

**`RAVESystemMonitor`/`RAVESystemMonitorView` are Spatial Stash's GPU memory monitor,
generalised.** That app built it to compare lossy against lossless texture storage — a
question only `MTLDevice.currentAllocatedSize` answers — and it lived there as an
app-specific window. It moved here, not into Engine's `RAVEDiagnostics` (which stays
scoped to frame timing), because "how much memory does this feature actually cost" is a
question every app with a log viewer eventually asks, and every app that wants this
already links `RAVEConsole`. `RAVESystemReading` adds two facts the original monitor did
not read: `physicalMemory` (so a gauge is sized to what is actually installed rather than
a hardcoded per-model constant) and `thermalState` (so a decode/encode-heavy feature that
looks like a memory problem is not mistaken for one when it is actually throttling). Raven
is the first consumer without its own Metal renderer to hand over — it passes a fresh
`MTLCreateSystemDefaultDevice()` rather than nil, since on a single-GPU platform that still
reads the same process-wide allocation everything else is charged against.

`RAVESystemMonitorScreen` takes `onPopOut` as well as `onClose`, in that order, so it is
called exactly like `RAVEConsoleScreen`: a tab passes `onPopOut`, the pop-out window
passes neither, a section switcher passes `onClose`. Spatial Home added it — it had bound
a pop-out action to `onClose` and got a button labelled "Close" that opened a window. A
monitor is most useful *beside* the thing it measures, so the pop-out belongs here as much
as it does on the console.

### RAVEMedia — HDR lives in `Sources/RAVEMedia/HDR`, once (2026-11-13)

**Before adding HDR handling to an app, use these; don't write PQ maths, a gamut matrix, an "is this
HDR" test or a display-criteria view again.** An audit that day found five HDR detections, three
criteria builders and four criteria host views across the apps. The builders stay with their players
(each carries its own frame-rate logic); the hosts are all `RAVEDisplayCriteriaStatement` now.

- **The display convention** is extended linear Display P3 with 1.0 = SDR white (the window's own
  white) and highlights above 1. It is what Convolution's HDR stills were verified in on the headset,
  and what RealityKit stores colour textures in (measured on macOS: an sRGB red image reads back from
  a `TextureResource` as 0.8223, 0.0332, 0.0171). So an sRGB frame blitted into a RealityKit texture
  unconverted shows with P3's wider primaries.
- `HDRColorMath` (RAVEMediaCore, Foundation only): PQ and HLG, gamut and YCbCr matrices derived from
  the primaries, reference white 203 nits, `Rolloff`. The Metal shader is generated from its
  constants, so there is no second copy to drift.
- `RAVEFrameSignal`: what a decoded `CVPixelBuffer` is (layout, transfer, primaries, matrix, stated
  peak).
- `RAVEFrameConverter`: a Metal pass from BGRA, half-float or 8/10-bit biplanar frames (SDR, PQ, HLG)
  into the display convention. A half-float target keeps HDR, rolled off to the headroom; an 8-bit
  sRGB target gets a proper SDR picture.
- `RAVEFrameTexture`: video on a mesh of your own with HDR (a curved screen; `VideoPlayerComponent`
  draws its own flat one). **A `LowLevelTexture` cannot carry the `.hdrColor` semantic**
  (`TextureResource(from:)` reports nil, `replace(with:)` turns an `.hdrColor` resource `.raw`), which
  is why frames are converted rather than tagged. Unlit material, tone mapping off.
- `RAVEHDRStill`: Convolution's HDR photo decode and headroom tone map (gain maps, PQ, HLG stills),
  baked for `RAVEStereoPhotoView`.
- `RAVEHDRLayer.allowHDR(on:)`, `.raveDisplayCriteria(...)`, `RAVEDisplayHeadroom`: what a layer-based
  player needs (see `~/Projects/.claude/rules/visionos-video-players.md`).
- **Every view that states display criteria owns a `RAVEDisplayCriteriaStatement`** (or uses
  `.raveDisplayCriteria`, which wraps one). It never clears criteria another player in the same window
  stated since; the hand-written hosts it replaced (RAVEFilm's two, Hypnos's flat and 3D players) set
  nil on the way out, so a handover between two players in one window could leave the arriving
  picture without criteria, which dims it while it plays.
- **Headroom is two numbers on iOS and macOS.** `RAVEDisplayHeadroom.potential` is the most the
  screen can ever show; decode to it (`lastKnownPotential` is its thread-safe copy for decoders, kept
  fresh by `refresh()`). `current(for:)` is what it shows right now, which falls as brightness rises.
  A `CAMetalLayer` clips above it (Core Animation tone-maps only a plain layer's image), so a Metal
  view rolls its highlights off to it on every draw and redraws when it moves; Convolution's
  `MetalImageView` is the example. visionOS reports neither and both are the measured 2.5.

Not verified on the headset yet: that visionOS's RealityKit stores textures as macOS's does (the P3
finding), and how a half-float live texture's highlights compare with the flat extended-range view.
Longwave's curved screen is the first consumer; its `hdr.referenceWhiteNits` and `hdr.headroom`
tunables are there for that check.

### RAVEMedia — the pump pulls frames through a seam, not from AVPlayer

**Where the code is now (2026-10-10):** the pipeline described below moved to
`~/Projects/vergence` (`VergenceApple`: depth providers, converter, cache, model
store, pump, frame sources, subtitles, Metal warp and shaders, decoder recovery;
`VergenceCore`: the portable maths). RAVEMedia keeps the RealityKit/SwiftUI player
(`Pseudo3DStereoEngine`, `RAVEExternalStereoVideoView`), the audio policy and EQ,
and re-exports Vergence, so the type names below still resolve through
`import RAVEMedia`. Vergence logs through `VergenceLog`; `RAVEMediaLog.routeVergenceLogs()`
(called by the engine's init and by Hypnos at launch) sends those lines to DebugLog's `DebugLogger`
with each value's privacy intact. The depth cache's cap is `VergencePolicy.depthCacheCap`.

The audio EQ (`Audio/`, 2026-11-11; Hypnos is the consumer, Longwave's and Raven's were the
originals) reaches a file-backed `AVPlayerItem` through an `MTAudioProcessingTap` and HLS, which no
tap reaches, through `EQStreamPlayback`: the host's `RAVEAudioEQ.streamSource` reads and decodes the
stream's audio and an `AVSampleBufferAudioRenderer` plays it through the EQ on the item's timebase
while the player is muted under it. Hosts attach with `item.attachAudioEQ(player:)` once the item
has its player, and read `AVPlayer.listenerIsMuted`, not `isMuted`, for a mute button.

This is Spatial Stash's fake-3D pipeline, moved wholesale: monocular depth (Depth
Anything V2) drives a per-eye warp that turns mono video into windowed stereo in an
ordinary Shared-Space window. Unlike the other targets it is **not** a convergence of
two implementations — it has one consumer today and a second (Raven, the browser)
being built against it, which is why the seams below exist before their second caller
does.

**`PumpFrameSource` is the reason this is a package.** `StereoPump` used to hold an
`AVPlayerItemVideoOutput` and pull `copyPixelBuffer(forItemTime:)` directly. It now
asks a `PumpFrameSource` for "the newest frame you have not given me yet".
`AVPlayerFrameSource` is that pull, unchanged; a browser pushes decoded WebCodecs
frames into a single-slot buffer instead, with no AVPlayer anywhere. Sources must
return nil rather than repeat a frame — a tick that re-warps the same frame costs a
full GPU pass and enqueues a duplicate.

`attach(frameSource:)` is the entry point for that second case, and it is not a
variant of `load(url:…)` — it opens no player at all. The consequence is worth
stating because it looks like a bug from the outside: an engine driven this way
publishes **no** transport. `play()`/`pause()`/`seek(to:)` act on a nil player and do
nothing, `currentTime` reads 0, and `onPlaybackUpdate` never fires. That is correct —
whatever produced the frames owns the clock, and in Raven's case it is a `<video>`
inside a web page that also owns the audio. It is realtime-depth only for the same
reason: cached depth needs a stable per-video identity and a conversion pass up
front, and arbitrary browsing has neither.

**Packed stereo is the same pump with a crop for a warp.** A video that already holds
both eyes (side by side or over/under, each at full or half resolution) passes
`packedStereo: PackedStereoLayout` to `load(url:…)` or `attach(frameSource:…)`.
The pump then cuts each eye out of the decoded frame (`videoPackedEyeFragmentShader`,
which also stretches a half-resolution eye back out) instead of warping, needs no depth
model, and reports one eye's display size so the plane fits the picture, not the packed
frame. Everything after the eye targets (420f pool, colour tags, tagged-buffer enqueue)
is shared with fake-3D, so it streams like any video and never converts to MV-HEVC.
Mirroring a stereo pair swaps the eyes as well as flipping (`eyeRegion(_:mirrored:)`);
a flip alone inverts the depth. The layout is read at load/attach, so changing it
means loading again (for an external source, a new source; re-attaching invalidates
the old one). This is the portfolio's live 3D path, Hypnos's video window first.

**Subtitles are drawn into the eyes, not over the plane** (`StereoSubtitles.swift`).
SwiftUI over the stereo plane never shows in front of it, and a panel beside it sits at
the window's depth while the content reads nearer. The host hands the engine a
`StereoSubtitleFrame` (`setSubtitles`, or `subtitles:` on
`RAVEExternalStereoVideoView`) whose `render` closure returns images sized for the eye;
the pump draws them into both eyes with crossed disparity after the warp/crop. Depth:
fake-3D's warp bounds every pixel's shift at `(1 - convergence) × strength`, so the text
sits a margin in front of that; a packed pair is block-matched behind the text
(`stereoSubtitleMatch`, 90th-percentile nearest patch). A cue holds its depth, moving
only forward. The text's white is written in the frame's transfer function: PQ/HLG get
`hdrWhiteNits` (default 203, BT.2408), SDR plain white. Both margins are untuned on device.

**Decoding can be taken away; every renderer and decoder must recover.** While another
app has an immersive space open (and on other occasions), visionOS withdraws video
decoding: `AVSampleBufferVideoRenderer` goes `.failed` with
`requiresFlushToResumeDecoding`, and a `VTDecompressionSession` returns
`kVTInvalidSessionErr`. Neither recovers on its own; unflushed, the picture froze on its
last frame for good with audio and transport running (device, 2026-10-07).
**`DecoderRecovery`** (RAVEMedia) is the shared answer, also used by Longwave's
desktop stream. The client supplies only `recover` (flush or drop its session, then get a
key frame: re-seek, re-show, or ask the sender). The helper owns everything else:
- noticing the loss even with no frames flowing: the renderer's
  `requiresFlushToResumeDecodingDidChangeNotification`, and app/scene return;
- waiting while the app is backgrounded;
- retrying about once a second, since a flush while still locked out fails again;
- the key-frame gate (`admit`), which asks again if only delta frames arrive;
- an attempt limit that only counts unexplained failures, because withdrawn resources
  must never end playback.

`recover` always runs asynchronously on the helper's queue: the renderer posts its
notification from inside `flush`/`enqueue`, which clients run under their own locks.
Users: `StereoPump` (flush and queue its frames again, the one on screen first), `FilmVideoPlayer` (flush and
re-seek through `onDecodingInterrupted`, so `FilmPlayer` re-anchors the Atmos clock).
`SampleBufferFrameSource` restarts its own session at the next keyframe. Any new player
here needs the same; RAVEFilm depends on RAVEMedia for it.

**Plane fit details.** The plane is positioned in scene space (`setPosition(_,
relativeTo: nil)`), refits on any scale change above 0.001 (a 0.02 threshold left it ~4 %
oversized after a window resize), and with `setSquareCorners(true)` overscans by
`squareCornerOverscan` so the window edge squares the screen mesh's rounded corners; that
needs the window to be the picture alone. `PackedStereoLayout.correctingResolution`
overrules a wrong half/full tag from the frame's shape (Jellyfin calls a plain `.3D.SBS.`
file half side by side).

**The pump stops ticking while the app is backgrounded.** visionOS refuses GPU
submission from a background app, so every command buffer a tick builds is aborted with
`kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted`. An `AVPlayer`-driven
pump never revealed this, because backgrounding pauses the player and a paused player
yields no new frames — the failure needs a source that keeps producing while the app is
away, which is exactly what a web page's `<video>` does (it keeps decoding and playing
audio). Measured on device before the guard: ~6,800 aborted command buffers in 20 seconds,
each preceded by a depth inference. `StereoPump` watches `VergenceAppLifecycle`'s two
notifications and returns early from `tick()`; the timer keeps running rather than being
cancelled, so `stop()` never has to be ordered against a notification.

**A frame's time is its own presentation time, and faster than 1× real-time depth is held
to the 1× frame rate.** `AVPlayerFrameSource` hands over `itemTimeForDisplay`, not the time the
tick asked for: that one trails the frame by up to a tick, so cached depth could match the next
frame's, and the gaps between frames were the ticks' spacing, which read a 24 fps film as 59 to
120 fps and made every keeping-up report an overload (Hypnos, 2026-10-22). The source's frame
rate is the shortest gap seen twice (`SourceFrameSpacing`). A depth source that infers per frame
(`limitsToSourceFrameRate`) has the pump drop frames at a faster speed so it shows no more than
the 1× rate, evenly (`FrameRateCap`, paced on the video's timeline with the source's
`playbackRate(hostTime:)`; a wall-clock allowance came out uneven), and `RealtimeDepthSource`
times its held map in wall time. `StereoPerformance.measured` counts against the 1× rate and the
pump's ticks, so a report means the same at any speed. Pure, testable on macOS:
`StereoPacing.swift`, `StereoPacingTests`.

**The pump works ahead of the display, and real-time depth runs beside it (2026-10-22).** It used to
take the frame due *now*, wait for its map, warp, transfer, and show it, so the picture sat a tick
(~33 ms) behind the sound, and the half-rate-depth hold never engaged: it reused a map only within
1/35 s of the last inference *starting*, and a whole tick was longer than that. A 60 fps YouTube
video in real-time AI 3D showed 43-52 % of its frames (Vision Pro M5: map 24-28 ms, warp ~5,
transfer ~2). Now:
- A `LookaheadFrameSource` (`AVPlayerFrameSource`) hands frames out early. The pump takes each
  frame in turn (`LookaheadPull`; asking for the newest skipped the frames a slow map held up)
  75 ms ahead for real-time depth, 40 ms for cached or packed, and queues the eyes for the host time
  the frame is due (`dueHostTime`, read backwards off `itemTime(forHostTime:)`, since the output
  has no inverse). Push sources (Raven, `SampleBufferFrameSource`) have no clock: with real-time
  depth each frame shows a fixed 40 ms after it came (`pushDelay`; shown once drawn, a frame
  reusing a map would land right after the frame before, in pairs), and a newer frame is let go
  while two still wait for depth.
- `RealtimeDepthSource` infers on its own serial queue and copies each map out of the provider's
  two-deep ring into a pooled texture (`DepthTexturePool`), since a frame taken ahead may still be
  waiting to be drawn when the ring wraps. `HeldDepthPolicy` lets the next frame shown within
  1/35 s reuse the map (≤1 frame old) unless its 48×48 luma grid (`LumaSignature`, shared with the
  converter's static-frame skip) differs by the refiner's cut threshold (0.12 of the range) or more: a cut gets its own map
  (half that also caught fast motion, and the extra maps left frames late). A frame whose
  map isn't ready waits, so a slow model shows fewer frames, never older depth.
- The pump reads transport off the clock rather than being told: frames queued for a time the
  clock no longer keeps (pause, stall, speed) are flushed and queued again (`LookaheadClock`);
  a playhead that moves further than the rate explains, or at all while paused, is a seek, and
  everything taken ahead is dropped. It never asks for a time at or before the last frame taken:
  the output answers "new" for any frame that differs from the last one it handed out, so a
  paused pump asking for the playhead would get a frame it already has.
- A paused frame keeps the depth it was drawn with (`PumpFrameDepth.keepAlive` holds a cached
  frame's texture view or the pooled map), because looking a cache frame up again after the
  reader moved on rebuilds the reader, which draws flat. While playing, a setting change shows on
  frames drawn from then on, up to `lead` later; subtitles are drawn into frames as they are drawn,
  so a cue shows up to `lead` after its time.

**All per-frame GPU work is off-main, and that is not a style choice.** An earlier
version pumped on the main actor and blocked it with `waitUntilCompleted` ~90×/s,
which starved Core Animation commits (backboardd render-watchdog SIGKILL) and the
main-queue AVPlayer prepare callbacks. The pump owns its own `MTLCommandQueue` for
the same reason: warp work must never queue behind the host's image uploads.

**The shaders are a target source, not a declared resource.** `StereoShaders.metal`
sits under Vergence's `Sources/VergenceApple/Stereo/` so Xcode compiles it into the target's own
`default.metallib`; nothing here ever calls a bare `device.makeDefaultLibrary()`,
which would search the *app* bundle and silently find no kernels. Two consequences
worth knowing before touching it:

- The SwiftPM CLI ignores `.metal` entirely, so it synthesises no `Bundle.module`.
  `VergenceMetal` therefore locates `Vergence_VergenceApple.bundle` by hand. Under
  `swift build` it finds nothing and every caller degrades to "fake-3D unavailable",
  which on a Mac test host is the truth. Do not "fix" this by declaring the metal
  file as a resource — that copies it instead of compiling it.
- `stereoQuadVertex` is a verbatim copy of the app's `imageVertexShader`. A Metal
  library cannot span module boundaries, so the duplication is structural; both must
  keep producing a top-left-origin fullscreen quad.

**`RAVEDepthModelSetupView` is shared; the preference it writes is not.** The variant
catalogue, the Hugging Face download and the progress UI are one view now, because two
apps had written the same twenty lines of SwiftUI in front of the same
`DepthModelManager`. What stayed app-side is what a choice *means*: Spatial Stash sets
both roles and adds a note about its own push script, Raven sets the realtime role only
and has no settings screen at all. `onSelect` fires only once the model is genuinely
installed — a failed download leaves the sheet up with its error rather than dismissing
into a conversion that cannot run.

**Two things the host must supply.** `RAVEMediaPolicy.depthCacheCap` gives the depth
cache its byte budget — unset means *never evict*, so a host that forgets it grows the
cache without bound. Spatial Stash wires it to `CacheBudget.cap(for: .depth,)` in
`AppModel.init`. `RAVEMediaLog` keeps `Bundle.main.bundleIdentifier` as its subsystem
so `RAVEConsole` still sees these lines; only the categories are the package's own.

**Stills: `CoreMLDepthProvider.stillDepth(for: CGImage)`** returns a CPU
`StillDepthMap` (8-bit, near = 255, p2…p98-normalized, cropped to the image's own
region of Vision's `.scaleFit` letterbox). It deliberately bypasses the video
stabilizer: its temporal EMA would blend one image's depth into the next. Same
one-caller-at-a-time rule as the video entry points, which is why apps go through
**`RAVEStillDepthEstimator.shared`** (`Stills/`) rather than a provider of their own:
one inference at a time, newest request first, cancelled requests dropped before
they reach the model, model released after 20 s idle.

**Stereo still photos: `RAVEStereoPhotoView`** (visionOS) uses Vergence's shared
mesh warp and keeps extended-P3 half-float colour through adjustments and warp. The two
eyes are half-float `.hdrColor` textures on one plane whose Shader Graph material picks
a texture per eye (Camera Index Switch into an unlit surface, tone map off;
`StereoStillMaterial` writes the USDA at first use). `RAVEVideoPlaneView` still places
and scales the entity; the plane draws the corner radius itself. SDR and HDR stills take
the same path: values above 1 reach the panel as the flat EDR view's do, and SDR white is
the window's white. Matched the flat view exactly on device (2026-11-02, `photoHDRTest
flipRK` and a real HDR photo). **Don't go back to `VideoPlayerComponent` for stills:** its
PQ rendering tone mapped to the declared peak (CLLI 312 dimmed the sun, 1000 flattened the
picture), its HLG rendering rolled highlights off from a nominal 4.9x peak (muted beside
the flat view), and an SDR frame needed transfer tags tuned against the window's white,
while the frames themselves were exact (decoded back on the Mac). Cost: about 90 MB for a
2309x2160 photo's two eyes (device `_memory`).
`onReady` lets the caller hide its flat
fallback only after enqueue; hide stereo / show flat for menus and transitions.
Bakes are serialized across windows and bounded by `StillStereoResolution` after
the host's own dynamic/global/per-image resolution rules. Photo-quality estimator
requests use the pre-process model role and preserve floating-point depth; thumbnails
keep the byte-map real-time path. `aiPhotoSeparateBoundaries` is a debug A/B default
for the antialiased disconnected renderer, off until headset validation. Hypnos's
photo viewer and photo slideshows use this view. Rebuild on content/depth/resolution
or settled adjustment changes, never per frame.

**AI 3D for stills: `RAVEAIDepthPhotoView`** (visionOS, `Stills/`) shows a picture as a
mesh displaced by its `StillDepthMap` (`RAVEDepthMesh`): one inference and one
RealityKit mesh, the cheap alternative to `ImagePresentationComponent`. The host lays
it over its flat picture (same rect; the mesh floats 1 pt off the plane), puts an
input layer at `inputTargetZ` in front because the RealityView swallows taps even
with hit testing off, and lifts any overlay above that. Opacity fades are stepped
on `OpacityComponent` (SwiftUI's don't reach it); adjustments are baked into the
texture and re-baked once the sliders settle. Consumers: Hypnos (photo viewer,
slideshows, and through `RAVEDepthMesh` its 3D Depth thumbnails) and RoboFrame's
slideshows.

**Depth is anchored, not normalized per frame** (`DepthRefinement.swift` in Vergence's `VergenceCore`,
`DepthAnchorGPU.swift`). Apple's Core ML Depth Anything V2 normalizes each map to
its own min…max, so a subject walking up to the camera used to push the unchanged
room back ("depth breathing"; measured with the real model on a composited clip:
a background patch fell from 0.59 to 0.18 in 0.4 s). Studio conversion holds the
environment across a shot; the pipeline now does the same, realtime and cached:
- **Anchor fit.** Pixels whose luma didn't change since the last inference, and
  that the previous frame put farther than 0.9 in shot space in *both* frames
  (`anchorCeiling`), are the same surfaces at the same depth. A reduced-major-axis
  fit over them (`DepthAlignmentSums.fit`, not least squares: an OLS slope is
  diluted by jitter in x, and chained frame to frame that bias collapses depth)
  measures the model's renormalization. The ceiling matters: without it a near
  subject's pixels — and pixels it has just covered whose luma happened to match
  — pinned the frame's maximum and dragged the slope below 1.
- **Locked scale/shift** (`DepthScaleShiftTracker`): carried through the fits and
  relaxed toward the frame's own p2–p98 range — slowly (3 s) while the frame
  overflows the budget (subject close: hold the room), faster (0.6 s) while it
  underfills (subject gone), 0.5 s when nothing anchored. Cuts (`DepthCutDetector`,
  shared with the converter, plus a mean-luma jump) and seeks reset it.
- **Depth budget** (`DepthBudget.studio`, knees 0.08/0.7): the warp shows depth
  through a tanh toe/shoulder S-curve instead of `saturate` (`pseudo3DDepthBudget`,
  `VideoStereoUniforms.depthBudget`, carried per frame on `PumpFrameDepth.budget`).
  Content past the near end plateaus just short of the glass, so convergence 1.0
  still means nothing crosses the window. `.legacy` (0, 1) is the old clamp.
- **Static-pixel hold** (realtime `depthAnchorApply`): the global affine can't undo
  the model reshuffling the background non-affinely when a subject enters, so a
  pixel whose image didn't change blends toward the new estimate at α 0.03
  (τ ≈ 1.3 s); moving pixels keep the old motion-adaptive EMA. This is what took
  the background's largest frame-to-frame step from 0.164 to 0.009.
- **Edge refinement live.** Realtime now uses the joint bilateral (r8, σ4, luma
  σ 0.06) instead of the plain gaussian, so it takes the dense warp grid like
  cached depth (edge-snapped depth stairsteps on the moderate grid).
  The dense grid is not enough on its own: at model resolution the depth texel
  lattice (~3.7 px at 1080p) quantizes the warped silhouette just as the
  converter's v3 note describes, and near subjects stairstepped once this shipped
  (the gaussian had hidden the lattice by ramping every edge over several texels).
  So the refiner ends, as the converter does, with a guided ×2 joint-bilateral
  upsample (r6, σ3) against a 2× luma guide and hands the warp the 2× map;
  anchoring and the EMA stay at model res. `RealtimeDepthEdgeTests` measures the
  bilinear crossing against a disc's true edge: 1080p row-to-row wobble 0.43 →
  0.22 px, worst 3.23 → 1.80 px. An area-filtered guide (for 4K's 7× decimation)
  was tried and measured no better, so the single-tap guide stays.

Realtime runs two waited command buffers per inference (guide + bilateral +
anchor reduce + range fold + histogram; then apply) — on an M-series Mac the
whole call measured 34.7 ms vs 33.5 ms for the old stabilized one, i.e. ~1 ms of
added work; device cost is unmeasured. `DepthRefinement.isEnabled`
(`depthRefinementEnabled`, default on; Hypnos → Settings → Stable Depth) is read
when a `RealtimeDepthSource` is built. The converter always refines (v5): it fits
consecutive refined maps in stage B, aligns each temporal-window neighbour into the
center frame's units (`slotScale/slotBias` in `depthTemporalEncode`), and its
post-pass (`DepthShotMapping`) runs one tracker per half-rate lattice, then smooths
the shot-space range with a centered [1, 2, 1] that also ties the lattices together.
Measurement harness: `DepthRefinementHarnessTests` (needs `xcodebuild test` for the
metallib, a model and a frame directory; see its header). Untuned on device: the
knees, the hold/recover times, the static α, the anchor ceiling, and whether the
dense grid's cost fits the live tick.

**Convergence stays fixed at 1.0.** A midground (tracked-median) convergence was
considered again and left out: clamped so the nearest content never crosses the
window, it reduces to tracking the frame's nearest depth, which slides the whole
scene back whenever a subject approaches — the breathing the anchor removes,
reintroduced as a convergence pull.

**What deliberately stayed in the app:** the SwiftUI view (window-chrome constants,
gestures), the binding of transport to a per-app playback model (the engine publishes
`RAVEPlaybackState` and knows nothing about what consumes it), and the audio *session*
category — `AudioSessionConfig.configureMixedPlayback` is a whole-app decision about
stealing audio focus, while the per-player spatial-audio policy moved here with the
engine that applies it.

**Wire-format constraint:** `DepthCacheStore.pipelineVersion` keys every cache entry.
Changing the converter's output — including the histogram percentile, which is
interpolating rather than the nearest-rank one `RAVEDiagnostics` uses — invalidates
every conversion on every device. `Pseudo3DSettings.init(from:)` has the same
constraint for persisted JSON, including its normalisation of the retired `0.45`
convergence default.

**Clocked compressed-picture taps.** `SampleBufferFrameSource` takes samples
from RAVEFilm's `FilmVideoPlayer.onSampleBuffer` hook and its timebase. It
prefetches compressed samples, decodes in DTS order on the pump queue with
100ms lookahead for B frames, and presents the latest decoded PTS due on the
host clock. It never seeks or owns audio. `onFlush` resets its generation so
old-seek callbacks cannot paint new playback. `PumpFrameSource`'s BGRA contract
is enforced by VideoToolbox output attributes. macOS tests use a synthetic
H.264 B-frame fixture to verify timing, reset and duplicate suppression.
A sample that already holds a pixel buffer skips decoding and is converted
to BGRA with a `VTPixelTransferSession`.

**Pictures the platform can't decode.** `FilmVideoPlayer.load(_: FilmPictureSource)`
replaces the plugin's segments with frames an app decodes itself (Hypnos's
`MVCPictureSource`: Blu-ray MVC 3D via the local `vergence` package, formerly mvc3d). Frames are
uncompressed sample buffers in film time, starting exactly at the seek
target, fed to the same display layer and timebase, so `FilmPlayer`'s audio
anchoring is unchanged; only `pictureAheadSeconds` (0.75 s) is queued, as
each is megabytes. Audio tracks: `FilmServerClient.audioTracks(languages:)` (the plugin's `Tracks`,
empty from an older plugin) and `audioStream`, sent on every audio request;
`FilmPlayer.load` starts on the plugin's default for `FilmServerClient.deviceLanguages`,
and `selectAudioTrack(_:)` swaps only the audio at the playhead (the stages rebuild
because `player.audio` changes). `FilmPictureFrame.stereo` carries the frame-packed picture
for the stereo tap. `FilmVideoPlayer.isLoaded` replaces `index != nil` as the
"a picture is loaded" test.

**Picture tiers.** The plugin's index lists lower tiers by height
(`FilmVideoIndex.pictureHeights`, e.g. `[1440, 1080]`; empty from an older
plugin and always empty for a download, whose client never sends `height`).
They are HEVC transcodes cut on the same index, so `FilmVideoPlayer` can change
tier at any segment: `load(_:startAt:pictureHeight:)` opens at one, and
`setPictureHeight(_:)` fetches the new tier's segment at the playhead and its
init (segment first, so the plugin's run there writes the init) while the old
picture plays, then flushes (`onFlush` too) and feeds from the playhead's
keyframe interval with the frames before it hidden. It never parks or
re-anchors the timebase, so the audio clock is untouched; a seek still priming
is repeated in the new tier instead, so `FilmPlayer`'s wait on `isPrimed` holds.

`RAVEExternalStereoVideoView` mounts a host-owned frame source in visionOS
using the measured 90pt video recess. The host must reserve ornament space and
keep its transport attached to its own clock. A compressed tap currently adds
a second decode session while the original HDR layer remains mounted; changing
this or claiming HDR fidelity/performance requires device measurements.

### RAVESpatialAudio — PHASE, because of what the system gives it

RealityKit's spatial audio exists on tvOS 26, but the system applies AirPods
head tracking and the personalized spatial audio profile only to
AVAudioEngine, AUSpatialMixer and PHASE, each behind an entitlement
(`com.apple.developer.coremotion.head-pose`,
`com.apple.developer.spatial-audio.profile-access`). Without them the head
tracking flag is accepted and silently does nothing. PHASE won over
AVAudioEnvironmentNode for its built-in room reverb, which the send
meta-parameter changes live.

Things measured on an Apple TV (2026-09-27) that the stage's defaults
encode:

- **Output is forced binaural.** Left automatic, PHASE chose plain panning
  on an AirPlay HomePod pair.
- **Each pull stream has its own sample timeline and can stall at start.**
  Timestamps carry a valid sample and host time. A caller keeping streams
  sample-locked aligns by host time and must survive a stall:
  `RAVEHostClockAligner` does both (re-anchors past 50 ms of drift). It was
  RAVEFilm's `AtmosObjectAudio`'s own code until Longwave became the second
  consumer (2026-10-04); both use it now.
- **Calibration is `.relativeSpl` at 0 dB, distance rolloff 0.** The caller
  owns levels. LambdaVision's PHASE attempt on visionOS was deafening, but
  that was the visionOS system spatializer, which is why visionOS doesn't
  use this stage.

A game can feed it the same way: one pull-stream source per mixer channel.
**`RAVEChannelFeed` is that path for a live source** (Longwave's Moonlight
surround, decoded Opus pushed from moonlight-common-c's thread): the producer
pushes interleaved frames, each channel pulls through its own handler, and a
`RAVEStreamTimeline` primes a jitter cushion, re-primes when it runs dry and
skips forward past a ceiling. It adds the cushion and no other buffering;
the render quantum must fit inside the cushion. `addSpeakers(_:feed:)` lays
a `RAVESpeakerLayout` out as sources in WAVE channel order (fronts ±30°, 5.1
surrounds ±110°, 7.1 sides ±90° and backs ±135°, LFE as a dry bed).
LambdaVision's parked `PhaseAudioEngine` is sample-asset based and would
need its channels turned into streams first.

**visionOS** gets `systemRendering: true` (`PHASEEngine.RenderingMode.client`,
visionOS 26+: rendered in the system audio server, with its head tracking and
personalized profile). Longwave is the first visionOS consumer and uses it;
unheard on a headset as of 2026-10-04, so whatever it measures belongs here.

### RAVECompanion — Longwave's wire format, shared

Moved out of Longwave on 2026-11-01 so other apps can pair with a computer the same way:
spatial-ai-character talks to Longwave's Companion (today through the Longwave app, see its
`docs/codex-voice.md`). Its wire format is also planned for pairing headsets and workers with Vergence's
analysis coordinator, through a Rust port tested against `longwave-golden.json`
(`Hypnos/docs/plans/analysis-workers.md`). What matters
when touching it:

- **The bytes are fixed.** The Windows Companion (`Longwave/CompanionWindows/backend/Devices/`)
  implements the same knock tag, exchange, grant sealing, PSK schedule and identify proof, and
  every paired device holds a token derived under them. `longwave-golden.json` holds values the
  Longwave code produced before the move; `RAVECompanionTests` must keep matching them. JSON key
  order is not part of the format (compare parsed objects), field names are (`macID`,
  `headsetID`, `sshPublicKey` stay as Longwave named them).
- **A namespace per host app.** `RAVECompanionNamespace` holds the Bonjour stems, the HKDF
  labels, the link scheme and the direct pairing port. An app talking to Longwave's Companion
  uses `.longwave`; an app with its own host defines its own, so the two never answer each other.
  Each service type must be in the app's `NSBonjourServices`.
- **Grants are the app's**, a `String`-backed enum; the library is generic over it
  (`RAVEPairingMessage<Grant>`, `RAVECompanionKeyring<Grant>`, the client and server).
- **The host's approval UI is the app's**: `RAVEPairingServer.approve` is an async callback with
  `isPeerLost` and the deadline, so a modal dialog can close itself when the device goes away
  (Longwave's NSAlert does). `onApprovalCancelled` fires if the exchange ends while it is up.
- **TLS 1.2 PSK only** (`RAVECompanionChannel`): Network.framework's boringssl discards an
  external PSK under TLS 1.3. A server can't learn which PSK a connection used, hence the
  identify proof over an RFC 5705 exporter with an empty context.
- Longwave keeps its names through typealiases and small adapters (`Shared/CompanionPairing.swift`,
  `Shared/CompanionDevices.swift`, `CompanionLocator.swift`…). Its watch target compiles
  `CompanionDevices.swift` but can't link RAVESDK (no watchOS), so that file falls back to a
  plain `CompanionIdentify` struct under `#if !canImport(RAVECompanion)`.
- **`RAVECompanionHTTPClient`** speaks HTTP/1.1 over a channel's TLS-PSK connection, for a host
  whose API answers on its paired channel (Vergence's coordinator: `VergenceAPI/v1`, port 8421).
  URLSession can't offer an external PSK. It sends no identify message and no Authorization:
  it is for hosts that read the device from the PSK identity (OpenSSL can; a Network.framework
  server can't, so a Swift host would still need the identify proof). Keep-alive with a small
  pool, Content-Length or chunked bodies, a reused connection the host closed is retried once.
- Not moved: Longwave's device registry (legacy shared token, SSH keys in `authorized_keys`),
  the Projects channel's own per-agent PSKs, and the audio/native/inject clients and servers.
  The authenticated audio client is the next candidate (spatial-ai-character needs it).

### RAVEDeviceSetup — the QR code is the only channel the key travels on (and a file's words the other)

Written so Hypnos could provision an Apple TV (no AirDrop, no Files app, a Siri Remote
for typing API keys); the app on both ends is the same app, and the payload is any
`Codable` the app defines. The protocol is in `RAVESetupCode.swift`'s header. What
matters when touching it:

- **The receiver's public key is only ever in the QR code**, never in the Bonjour
  record. That is the whole authentication story: a sender that didn't see the screen
  can't seal a payload the receiver opens, and the receiver drops such a connection
  without replying and keeps waiting. Every `start()` makes a new key pair; `stop()`
  discards it.
- **HPKE, not TLS-PSK.** A short code as a TLS pre-shared key can be brute-forced
  offline from one recorded handshake; a QR code has room for a whole X25519 key. The
  reply is sealed under a secret both sides export from the HPKE context, so the
  sender's "sent" means the receiver really opened it.
- **No permissions on the sender.** The system Camera opens the app's own URL scheme
  (`<scheme>://setup?...`) on iPhone/iPad; everywhere else `RAVESetupScanPhotoButton`
  reads a picked photo through the out-of-process `PhotosPicker` and Vision. No camera
  or photo-library prompt either way.
- **The sender connects to the named Bonjour instance directly**, with no browse, so it
  enumerates nothing else on the network.
- **Each consumer declares its `bonjourType` under `NSBonjourServices`** and has an
  `NSLocalNetworkUsageDescription`. Without the first, the receiver can't advertise and
  the sender can't resolve.
- `swift test` runs real transfers over Bonjour on the host, including a forged key
  being dropped while the receiver keeps waiting.

**`RAVESealedFile`, the same payload through a file (2026-11-09).** For two devices that can't see
each other, two apps on one device (Convolution and its copy inside Nexus have different
containers and keychains), or a setup kept in a folder. The scheme is Apparition's
`.apparitionkey` (`core/src/share.rs`), so a change to one should be looked at against the other:

- **Five words from the EFF short wordlist 2.0** (`RAVESealedWords`, 1,295 words without "yo-yo",
  about 51.7 bits), shown on the sending device and **never in the file**. Read back as typed or
  dictated: any case or separators, each word known by its first three letters.
- **Argon2id (64 MiB, four passes, one lane) then ChaCha20-Poly1305.** CryptoKit has no Argon2,
  so `CRAVEArgon2` is Monocypher 4.0.2 vendored whole (BSD-2-Clause or CC0; only `crypto_argon2` is
  called). It blocks for about a second, so `RAVESealedFile` runs it detached.
- **The header is the associated data**, as one line per field in a fixed order
  (`File.authenticatedHeader`), not as JSON, so no encoder's key order matters. Only `from` is
  readable without the words, so the receiver can say whose file it is.
- **The cost settings travel in the file**, so a later version can raise them; a file asking for more
  than 256 MiB or 16 passes is refused before anything is derived.
- The app names its kind of file in `format`, and a file of another format is refused first.
- **The tests include a file made by another implementation** (Python's `cryptography`, with the cost
  turned down) that must open, and the same inputs must give the same sealed bytes. Regenerate it
  if the header layout changes, never the other way round.

### RAVECamera — the frame WebKit never gives you

A convergence of Longwave's Broadcast tab (`BroadcastCaptureSession` +
`BroadcastVideoEncoder`) and Raven's screen-share extension (`ScreenBroadcastEncoder` +
`AVCCBuilder`). The trigger was a measurement, and it is the reason to keep the capture
half here rather than treating it as Longwave's: **on visionOS, `AVCaptureSession`
delivers the Persona as a landscape 1920×1080 frame, and WebKit's `getUserMedia` delivers
the same sensor reframed** — 720×1280 portrait for a 16:9 ask, 1080×1080 for an
unconstrained one, never the native frame. Raven's camera proxy therefore captures with
`RAVEPersonaCamera` itself and feeds the page H.264, which made the capture session and
the encoder shared code by definition.

Design points worth keeping:

- **Its own product, not a corner of RAVEMedia.** Two consumers are ReplayKit broadcast
  extensions (Longwave's `LongwaveBroadcast`, Raven's `RavenBroadcast`) that want the
  encoder and nothing else; linking Core ML and Metal shaders into an extension to encode
  a screen would be the wrong shape.
- **`RAVEH264Encoder` emits AVCC access units verbatim and leaves the RTP shaping to the
  caller.** That is the one thing the two original encoders genuinely disagreed on: a
  WebCodecs decoder wants the buffer exactly as VideoToolbox produced it, RTP wants it
  split into NAL units with SPS/PPS prepended to each IDR. Longwave's
  `BroadcastVideoEncoder` is now a thin wrapper doing the latter with `RAVEAVCC.nalUnits`.
  The tuning — realtime, no B-frames, 1 s GOP, lazy session from the first frame — was
  identical in both and paid for on device.
- **`RAVEAVCC` is `AVCCConfig`'s inverse**, and Raven's `AVCCRoundTripTests` pins them
  together because the parser stayed in Raven (it belongs to the page→app decode side).
  The builder's own layout tests are here in `RAVECameraTests`.
- **Builds on macOS so `swift test` reaches the container arithmetic.** AVFoundation and
  VideoToolbox exist there; only `AVCaptureSession`'s interruption notifications are
  iOS-family and are guarded `#if os(iOS) || os(visionOS)`.
- **The camera is device-exclusive across processes.** WebKit's capture runs in another
  process, so a page holding the camera and this session cannot both have it — whichever
  starts second is interrupted with `videoDeviceInUseByAnotherClient`. Raven's page script
  stops the WebKit track *before* asking for this session; the type documents the rule,
  the caller has to honour it.

- **`RAVEVideoFraming` is the one wire format for encoded video between two processes on a
  device**, lifted from Raven's `BroadcastFraming` (2026-10-17) when the virtual camera needed
  the same thing. Each stream opens with its own magic (`RVN1` screen share, `RVC1` camera), so
  a client on the wrong port fails on the first bytes. The config carries the frame size
  (trailing, read as 0×0 when absent) and there is a `keyframeRequest` for the control
  direction.
- **`RAVEVirtualCamera` exists because visionOS has no virtual capture device.**
  spatial-ai-character publishes its performed avatar (`RAVEVirtualCameraPublisher`, loopback
  port 46415) and Raven's camera proxy subscribes (`RAVEVirtualCameraSubscriber`) instead of
  starting the Persona. The publisher listens and the subscriber dials, because a camera exists
  before anyone opens it; `onSubscribersChanged` is the owner's cue to render only while
  someone watches. Anything local can dial loopback, so the owner must show when it is being
  watched. Flow control is Raven's relay rule: never drop a lone delta, drop to the next
  keyframe and ask for it at once. `swift test` runs it over real sockets.
- **`RAVEInProcessCamera` is the same camera without the socket**, for a proxy in the
  publishing app itself (spatial-ai-character's call window). Same API as the publisher, and
  `makeFeed()` hands out `RAVECameraFeed`s, so the proxy cannot tell it from loopback. A late
  joiner gets the config and waits for the keyframe the owner is asked for. `publish` comes
  from the encoder's thread: all state is behind one lock, and deliveries are enqueued on each
  feed's serial queue while holding it, which is what keeps each stream in publish order. Its
  tests also pass under `--sanitize=thread`.
- **The feeds** (`RAVECameraFeed`, lifted from Raven 2026-10-17): `RAVEPersonaCameraFeed`
  (capture → HEVC, chosen for decode latency in WebKit's `VideoDecoder`, not bitrate; 2 s
  GOP), `RAVEVirtualCameraFeed` (a loopback subscription). Buffer-owning classes count
  themselves in `RAVELiveObjects`, which an app's memory heartbeat prints: a count that only
  goes up is a leak named outright.

### RAVEFaceTracking — the Persona's face is the system's face tracking

visionOS gives apps no face tracking, but the one camera an app gets is the Persona, and the
Persona's face is the system's live reading of the wearer's from the headset's inner cameras.
So reading the Persona's face with Vision is face tracking, at one remove.

- **The Persona follows the face through `.cameraAnchor()`.** A SwiftUI view marked
  `.cameraAnchor()` (visionOS 2.0+, SwiftUI's own API) is the virtual camera for the Persona
  stream, so the Persona is drawn from it. Attach that view to a RealityKit head anchor
  (`AnchorEntity(.head)`) and the Persona stays on the wearer's face through head movement.
  Confirmed on the headset. Only one anchor may be active per scene: give the host window's
  root `.cameraAnchor(isActive: false)`. Recreating the scene turns the feed window-relative,
  so keep the window and restart only capture. spatial-ai-character's `FaceCameraWindow` and
  `docs/face-tracking.md` are the working setup.

- **Sides are geometric, never Vision's names.** Vision's `leftEye` is the eye on the image's
  left (checked on a portrait and its mirror image, macOS 27), so the solver assigns sides by
  position and a `mirroredImage` flag says which way round the picture is. An ordinary camera
  shows the face's left on the image's right; whether the Persona frame does is checked on the
  headset by a wink.
- **Measures, not points.** Across distances are in eye spacings, up/down distances in the eye
  line's height above the nose's base; both shrink together as the face turns or tilts, so
  ratios hold. Each measure is read against a rest face: learnt from robust percentiles of the
  last 300 frames (eyes' upper quarter, lips' lower part), or held on purpose (`calibrate`).
- **Vision cannot show a wink; the face mesh reader can.** Vision's landmark model fits both
  eyes as one shape: on the headset the two eyes' openings agreed within 0.005 in every frame of
  a two-minute recording, a held wink included (both 0.13 against a rest of 0.19), while the
  Persona picture showed one eye shut. `RAVEPersonaFaceTracker.reader = .mesh` reads with
  MediaPipe's Face Landmarker instead (BlazeFace, the 478-point mesh, the blend shape model;
  Apache-2.0; converted to Core ML, `Sources/RAVEFaceTracking/ModelSource/README.md` has the
  source, the route and the numbers). Its landmarks carry the model's 51 ARKit scores, and
  `FaceSolver` takes the shapes from those: each against its learnt or calibrated rest value,
  blinks on their own scale (`modelBlinkStart`, `modelBlinkFull`; a shut eye scores 0.55 to
  0.75), sides swapped for a mirror image, the same 1€ smoothing. The outlines are still
  measured, for the pupils' look (the mesh's iris centres) and the readout. Default is Vision
  until the mesh is checked on a Persona; a failed model load falls back to Vision and says so in
  `stats().lastError`. Switching reader needs `clearCalibration()`: the two measure differently.
- **The mesh reader follows the face.** The detector runs only to find a face; after that each
  frame's crop comes from the last frame's points, as MediaPipe does on video. About 3 ms a
  frame on an M2's CPU (Vision: 9 ms). CPU by default, so it never queues behind an app's other
  models; `FaceMeshReader(meshUnits:)` moves the mesh model.
- **The blend shape model is sensitive to the crop and noisiest mid-range.** A still portrait
  shifted a pixel or two with noise moves a brow score that rests near 0.8 by ±0.09, one that
  rests near 0 by nothing. So scores are read against their rest value with a dead zone and are
  not stretched to reach 1 from a high rest value (that multiplied the noise four or five times).
  The brows have their own, `modelBrowDeadZone` (0) and `modelBrowCutoff` (3 Hz): unfiltered on
  trial since 2026-11-13, to see whether a Persona's brows hold still without it. They are also
  the one set of scores that is stretched: `modelBrowUpRange` (0.08) and `modelBrowDownRange`
  (0.45) are the score past rest that counts as fully up or down, since a Persona's brows barely
  move the model's scores (worn: down topped out near 0.5, outer up near 0.07).
  `Tuning.modelBrows = false` takes the brows from the mesh's outlines instead, which wander a
  third as far as Vision's on a face whose brows show, and badly under a fringe.
- **The visionOS simulator's Vision is broken for this.** The default context fails ("Could
  not create inference context"); pinned to the CPU with faces found first it runs, but every
  landmark comes back around 10¹². The tracker rejects landmarks off the picture, so the
  simulator reports no face. Real Vision on the Mac works through the same file path (about
  17 ms a frame at 960×1200 after a 2 s first load): `FACE_IMAGE=… swift test --filter
  PersonaFaceTrackerTests`.
- **The v2 OSC names** follow VRCFaceTracking's simplified parameters for its avatar
  templates (`FT/v2/JawOpen`, `EyeLidLeft` 0 shut / 0.75 open / 1 wide, `SmileFrownLeft`
  −1…1, …); check against an avatar's own parameters before trusting one that doesn't move.
  `/tracking/eye/LeftRightPitchYaw` is in VRChat's convention (degrees, pitch down, yaw right),
  matching Longwave's broker, which already sends `CenterPitchYaw`.

### RAVELauncher — the screen is shared, what a tile does is not

Lifted from Apparition's visionOS Home tab (2026-11-05) because a second launcher is planned:
a host app that runs Longwave, Hypnos and spatial-ai-character as modules in one process so they
share one immersive space (`~/Memory/Projects/project/super-app-module-host-scoping.md`). The
two disagree on everything a tile *does*. Apparition opens installed apps by URL and starts JIT
sessions; the host opens a module in its own process. So a tile is just buttons:
`RAVELauncherAction.perform` is async, gets a `RAVELauncherContext` (its `open` is SwiftUI's
`openURL`, so the screen builds on macOS and tvOS too), and returns the status line to show.

Things that look arbitrary and aren't:

- **The shortcut JSON is Apparition's** (`launcher.shortcuts.v1`, field names, `Date` as the
  default `JSONEncoder` double, icons as `<uuid>.img` files beside the list). Apparition passes its
  old key and folder; a test decodes a stored blob. Rename nothing.
- **A request must carry an icon** (https `icon` or `icon-data` ≤ 128 KB, ≤ 1024 px). A bare
  letter tile is indistinguishable from another app's, and the owner is only a claim: a custom URL
  can't authenticate its sender, so the sheet says "this request says it will open with …" and
  shows the destination behind a wrapper link (`raven://open?url=…`).
- **A target may not use the launcher's own scheme**, so a shortcut can't drive the launcher
  (Apparition's JIT launch). The link editor doesn't forbid it: the person typing it is the owner.
- **No cross-app scene activation exists.** Apparition's spike found `activateSceneSession`
  addresses only the caller's own scenes; a tile reaches another app's main window only through a
  URL that app routes itself (`docs/LAUNCHERS_PLAN.md` in Apparition).

### RAVESearch — one matcher, configured per corpus

Worldcast ranked episodes by title and description; Hypnos ranked a music library by name, artist and album. The
matcher was the same code twice, so it is here once and **what differs is configuration, not a fork**:

- **Weights** are per field, in the order of `RAVEFuzzyDocument.fields` (Worldcast `[3, 1]`, Hypnos `[3, 1.5, 1]`).
  A match scores its tier (0.3 to 1) times the weight of the best field it is in; the first field is the
  *primary* one (the title, the name).
- **`RAVEFuzzyOptions` defaults are Worldcast's**, because its ranking is pinned by parity tests against its backend's
  JS: no exact/prefix bonus, a +2 phrase bonus, no closed-up words. Hypnos turns on `primaryExactBonus` 6,
  `primaryPrefixBonus` 3 (typing a title, or its start, is what was meant) and `joinPrimaryWords` ("AC/DC" is also
  "acdc"). A new corpus picks its own; don't change a default to suit one.
- **`priority`** orders equal scores (lower first, then input order). Worldcast uses the negated date; Hypnos the kind
  (artist, album, song) and then name length.
- The ID type is a generic parameter, so a hit carries whatever the app keys items by.
- Candidates come from an inverted word → items list, so cost follows the matched vocabulary, not total text. Measured
  -O, 57k songs: ~0.4 s to build, 40–60 ms a search.
- `RAVEFuzzyText.snippet` highlights what `searchWithMatches` matched. On Linux Foundation has no
  `inlinePresentationIntent`, so the excerpt is the same without the bold.
- It is an in-memory index. Building from a server and saving it between launches is the app's job (Hypnos's
  `MusicSearchStore`); the index is cheap enough to rebuild from the saved names at launch.

### RAVEUI — the mini player is a drawing, not a player

Longwave drew a mini player for a streamed Mac's audio and Hypnos drew a second for its music library. They differed
in what they were bound to, so the views take everything as parameters: the cover as a view, labels as text, controls
as a view (usually `RAVEPlayerControls` in `.strip` layout, which is the transport both apps use). Nothing here
loads artwork, owns a clock or talks to a session.

- `RAVEMiniPlayerPanel` is the iTunes mini player: cover across the full width, title / subtitle / detail, an optional
  actions row, the transport. `RAVEMiniPlayerPlaceholder` is its shape with nothing playing.
- `RAVEMiniPlayerBar` is the compact bar that hangs over a library: cover and labels in one tappable row (it opens the
  full player), controls under it, glass on visionOS and material elsewhere. The host animates its insertion.
- **Both take their labels as text or as a view** (`labels:`; `RAVEMiniPlayerTextLabels` / `RAVEMiniPlayerBarTextLabels`
  are what the text versions draw). A host that makes the names tappable or the title flickable (Hypnos's
  `MusicTrackLabels`) draws its own. The bar's row opens the player through `onTapGesture`, not a `Button`, so buttons
  and gestures inside the labels win over it instead of being swallowed; `accessibilityTitle` names the row for a
  screen reader.
- `RAVEMiniPlayerLayout.artworkHeight` / `topSlack` are Longwave's cover rules: the pane is the shape of the art, never
  taller than a square; on visionOS a window reserves `topSlack` of transparent space above its glass so it keeps one
  height while the cover changes shape (visionOS anchors a window's *centre* when its content resizes, so letting the
  window follow the content makes the controls drift from track to track).
- The window or popover chrome (glass, `containerBackground`) is the host's; the bar brings its own surface.
- Consumers: Hypnos (`MusicMiniPlayerView`, `MusicMiniPlayerWindowView`). Longwave's `AudioPlayerPanel` still has
  its own copy (it also carries a tech-info overlay on the cover and a volume row, both expressible through the
  `artwork` and `actions` slots) and is the next to adopt it; build `LongwaveMac` and `LongwaveiOS` when it does.

### RAVEHealthWorkout — the session earns its place in Health before anything is written

Plan: `~/Projects/spatial-ai-character/docs/vr-fitness-plan.md`. Things that look arbitrary and aren't:

- **`HKWorkoutBuilder.addSamples` saves to Health at once, and `discardWorkout` leaves those samples
  there** (SDK header). So nothing is written until the session would be kept (`minimumDuration`, 2 min, and
  `minimumKilocalories`, 1 kcal, both from the start), then full samples go to the builder every
  `flushInterval` (5 min), and `discard` deletes what was written. A game opened and closed leaves no trace.
- **Intervals merge into samples of up to a minute** (`binDuration`, a new one after a 10 s gap): the estimator
  reports every frame or second, Health keeps every sample as a row. Totals stay exact. Intervals may not run
  backwards (an overlap is trimmed, its energy scaled with it), and faster than 30 kcal/min is an estimator fault,
  refused rather than capped.
- **Recovery is the app's persistence, not HealthKit's.** A builder dies with its process. `onStateChange` hands
  out `RAVEWorkoutSessionState` (Codable; its field names are a stored format); `resume(from:)` starts a fresh
  builder at the session's start and attaches the samples already saved, by UUID. The workout carries
  `HKMetadataKeySyncIdentifier` `rave.workout.<session id>`, and `finish` first looks for one already saved under
  it, so a crash between saving and clearing the persisted state doesn't save a second workout. One window is
  left: a crash between `addSamples` succeeding and the state recording their ids leaves those samples in Health
  outside the workout.
- **No RAVEConsent.** That is for personal data leaving the app for a model or a server. Writing the app's own
  estimate to Health and reading the weight for an on-device estimate stay between the app and Health, whose
  own per-type sheet is the consent. Sending a session, the weight or the read-back to a model asks through
  RAVEConsent then, in the app (spatial-ai-character's `bodyData` kind).
- **Denied, undetermined or unavailable Health is a logged no-op**, a `RAVEWorkoutFinishResult`, never a throw.
  `.notDetermined` keeps the session so the app can ask and finish again; `.failed` (HealthKit errored) keeps it
  for a retry.
- **The integration test can't run here.** HealthKit is available in the visionOS 27 simulator, but a package
  test runs in `xctest`, which has no `com.apple.developer.healthkit` entitlement: `requestAuthorization` fails
  with HealthKit error 4 (checked 2026-11-21). Saving and reading back a workout needs a host app with the
  entitlement, and a person to answer Health's sheet once. The recorder's logic is tested against a stand-in
  backend (`RAVEWorkoutRecorderTests`).
- An app needs the HealthKit capability and `NSHealthShareUsageDescription` / `NSHealthUpdateUsageDescription`.

## Viewer HUDs (visionOS)

`RAVEViewerHUDScene` plus `.raveViewerHUDWindow()` lend the same live viewer
hosting view to a head-following RealityKit attachment. Convolution's photo,
shared-photo and slideshow windows and RoboFrame's slideshow use it. Supply
app model environments to both content and wrapper (the source scene renders
controls); keep window registration outside. `RAVEViewerHUDButton` enters HUD;
`raveViewerControls` uses a scene ornament in
a window and an inline bar in HUD. Return is always available in the HUD and
in the source window. One viewer owns the HUD; cancellation and system dismissal
restore its view. Never instantiate a second player for the handoff.

Native window actions cross this hosting boundary through `raveWindowShell`;
immersive actions are on `raveViewerHUD`. Pass explicit values, never copy
`EnvironmentValues` wholesale. Use the HUD space's phase while it owns the view.
Window geometry requests must stop in HUD (photo navigation reapplies deferred
aspect changes on return). RealityKit content that only draws in a window or
directly in an immersive space (an `ImagePresentationComponent`'s spatial modes
are transparent inside the attachment, device 2026-11-14) is lent to the HUD's
space through `portal.spatialContent`; the space places it over the viewer's
area (measured in the attachment, a sibling of the screen so it doesn't count
in the screen's scale) and calls `fitSpatialContent` with that area in metres. A host that adds
its own content to the HUD space (a forearm sleeve) uses `spaceDidOpen`, which
hands it an empty entity in the space, and `spaceDidClose`; `returnToWindow()`
leaves the HUD from code (a sleeve button), the way the bar's Return does.
`barControl` puts the owner's own control in place of the bar's size slider
(Hypnos's photo HUD: the picture's opacity). **Popovers from the owner's controls
in the HUD** go through `ravePlayerPopover` to the portal's `presentation`, which
the space draws in its own attachment over the right of the viewer (beside it was
out of the eyes' reach in a head-following HUD), sized by angle
(`presentationPointAngle`, 1 mrad a point), not the HUD's scale: at that scale the
controls were too small to hit (device, 2026-11-14). A tap on the picture or the
space closing dismisses it. A plain `.popover` there never shows.
**Its chrome is one row under the viewer, laid out like Hypnos's cinema HUD and a
visionOS window bar** (2026-11-14): the white grab bar in the middle (it drags
across the view and in depth, 0.5-3 m), the owner's `barControl` on its left, and
Recenter (straight ahead at the same distance) and Window as round icon buttons on
its right. It used to put the grab bar above the viewer and the buttons in a glass
bar of their own. The deeper difference stays: the cinema HUD eases after the head
(`CinemaHUDFollow`) inside `HUDFraming`'s limits, this one is anchored rigidly.
`showsMoveHandle` (default on) hides the grab bar, keeping its place, which
reads as stray window chrome over a picture that fills the HUD; `chromeFollowsControls`
(default off) fades the bottom bar with the owner's `raveViewerControls(visible:)`.
Don't move a RealityView through the HUD: one taken there and back drew white. Use a declared SwiftUI `Attachment` for HUD controls:
runtime-created component attachments render but are absent from the simulator's
XCUITest tree. The wrapper owns the window ornament and receives its content
through a preference: a native ornament inside the borrowed UIKit hierarchy
loses its scene registration on return. Keep the media hierarchy's identity;
refresh its hosting root only for scene changes, to avoid a chrome-preference
feedback loop. A persistent container owns the content hosting controller and
suppresses temporary appearance forwarding; move that container's controller
and view together. Leaving the old controller parent while moving only its
view crashes Metal-backed photo viewers with UIViewControllerHierarchyInconsistency.
Send disappearance to the content only when its source window actually closes.
Keep SceneStorage-backed action capture, URL handlers and approval presenters
outside the wrapper so they remain attached to the SwiftUI scene lifecycle.

## Retained window content

Hypnos's main gallery uses `raveRetainedWindowContent(sceneID:value:)` inside
`raveWindowPushHost`. It owns one UIKit window and hosting controller for the
logical gallery. A claimed push hides that UIKit window, sets its `windowScene`
to nil, and dismisses the empty SwiftUI scene. Close, Gallery/Videos and Pop Out
return paths open a fresh UUID shell and move the same UIKit window into it.
The grid hierarchy, navigation model and scroll offset stay in memory; no
invisible system scene is required. Players and their accessory scenes retain
their own identities.

**Create the hosting controller asynchronously, outside SwiftUI's update
transaction.** Creating it in `makeUIViewController` adopts the source's state
graph: retaining the controller then still loses `@State` when its source scene
closes. The simulator regression test caught this as Videos returning on
Pictures. Do not replace the retained controller's `rootView` on reattachment.
Forward explicit actions/scene values through `raveWindowShell`; copying all of
`EnvironmentValues` across roots carries source graph and scene-storage state.
Scene-specific geometry must also read the current shell. Grids can use its
`presentationID` to skip their usual scroll-to-last-item restoration on a live
reattachment.

Programmatic closes use `raveDismissWindow` (Hypnos's `DismissWindowProxy`),
which restores the gallery and waits for its shell to attach before dismissing
the player. A raw `dismissWindow()` issued immediately after opening Pop Out
can be silently dropped as closing the last live scene. System close still
restores the caller through the scene-disconnect observer.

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

**Localization (`scripts/l10n/`).** Shared localization tooling and conventions live in
`scripts/l10n/`: `languages.json` (the canonical 14-language list), `glossary.json`
(do-not-translate terms and app-specific forbidden words), and `check-l10n.py` (validates
`.xcstrings` catalogs for missing languages, stale entries, format specifier mismatches,
and forbidden terms; pass `--english-only` during English extraction). Every SwiftPM package
declares `defaultLocalization: "en"`, and each UI target owns its own `.xcstrings` catalog.
Consuming apps must declare the same languages in their main bundle for package translations
to take effect.

An app opts in with an `l10n.json` at its repo root (Apparition's is the reference): `app` (for
forbidden terms), `languages` (the subset it ships so far), `catalogs` (path, owning targets, and
`"sync": false` for catalogs Xcode doesn't fill from source, such as InfoPlist and AppShortcuts),
`sync` (project or workspace, scheme, configuration, destinations, extra build settings), and
`doNotTranslate` and `translatorNotes` for the translator. The workflow, all from the app's repo:

1. `sync-catalog.py --config l10n.json` builds every destination in the shipping configuration
   into `build/dd-l10n` and runs `xcrun xcstringstool sync`, which is what Xcode's editor does on
   build and `xcodebuild` doesn't. It removes stale entries (they ship otherwise) and writes
   `build/l10n/locations.json`. Sync only from the public build: a sideload or internal build's
   strings would land in the public catalog. `xcstringstool sync` merges a table only into the
   catalog whose file name matches it; with another name it exits 0 and adds nothing.
2. `export-untranslated.py --config l10n.json --lang de [--chunk 200]` writes work files under
   `build/l10n/work/`: each item has an id, the English, the comment, file:line and the source
   line. `--lang en` lists strings counting one number that still need English plural forms.
3. The translator writes an answers file `{"<id>": "...", "<id>": {"one": ..., "other": ...}}`.
4. `import-translations.py --config l10n.json --work W --answers A` checks specifiers (positional
   reordering allowed), plural categories, glossary terms and forbidden words, writes what passes
   as `needs_review`, and lists the rest. A review pass exports with `--review` and imports with
   `--state translated --accept-unchanged`.
5. `check-l10n.py --config l10n.json` must pass; `needs_review` is a warning unless
   `--require-reviewed`.

Each language's work and answers files are separate, and only the import writes the catalog, so
one agent per language can translate in parallel; run the imports one after another.

Non-Xcode surfaces use one plain JSON catalog each. Set `"kind": "json"` alongside its
path in `catalogs`. Xcode catalogs default to `"kind": "xcstrings"`. The JSON catalog
maps stable keys to English, optional translator context, and per-language translations.

```json
{
  "library.openDevice": {
    "en": "Open {device}",
    "comment": "Button that opens the selected device.",
    "translations": {
      "de": { "value": "{device} öffnen", "state": "translated" }
    }
  }
}
```

Keep each named placeholder, including repeated occurrences. Order can vary by language.
Export, import, and check use the same glossary and review workflow as Xcode. Sync skips
JSON catalogs. Ship the catalog with the surface and fall back to `en` for a missing
translation. A destination that needs a different Xcode scheme (such as a standalone
watchOS app) can override the default scheme using `sync.destinationSchemes` with the
destination string as its key.

**Commits are unsigned.** This is a personal (Ixion) repo, so its pre-push hook requires
signed commits and signing needs a physical key touch. Commit unsigned and leave signing
and pushing to the user.
