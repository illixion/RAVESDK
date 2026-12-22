---
paths:
  - "Sources/RAVEUI/**"
  - "Tests/RAVEUITests/**"
---

# RAVEUI

| Target | Purpose |
|---|---|
| `RAVEUI` | Ornament tab bar, the Home ornament for pop-out windows (`raveHomeOrnament`), hover effects, grid column layout, window-session registry, window manager, window push (`ravePushWindow` + `raveWindowPushHost`: SwiftUI's `pushWindow` replacement since visionOS 27 stopped honouring the system one; ordinary callers hide in place, while UUID-keyed galleries opt into `raveRetainedWindowContent` to park their live UIKit window without a scene and return it in a fresh shell at the user; ornaments hide via `\.raveIsPushedAway`), shared player controls, `textFieldTapTarget()` (focus a text field from its row padding), `raveScreenTitle(_:)` + `RAVEScreenHeading` (a screen title that scrolls with the content on tvOS, where the bar's large title stays put over it; use them instead of a bare `navigationTitle` on any screen tvOS shows), subtitles (`RAVESubtitleTrack` parses WebVTT/SRT; `RAVESubtitleOverlay` draws a track on a host clock, for players that own their picture), mini player views (`RAVEMiniPlayerPanel`, `RAVEMiniPlayerBar`, `RAVEMiniPlayerPlaceholder`, `RAVEMiniPlayerLayout`: the drawing of an audio mini player, bound to nothing), `RAVEAppsBesideSpace` + `RAVEAppsBesideTriggerWindow` + `appsBesideSpace(_:)` (keep other apps' windows visible beside an open immersive space by flashing a window after it opens: an undocumented visionOS 27.2 behaviour; spatial-ai-character, Longwave), `RAVEVolumeFit` + `RAVEModelSize` + `RAVEModelSizePicker` (size and place a model in a volumetric window: life size, 50 % or fit, clamped and saying so when the volume is too small; `.origin` keeps a character's feet-centre origin, `.footprintCenter` centres a prop or scan; `apply` takes the volume in scene space and fits in the parent's, since a volume's content root isn't at the scene origin; lifted from spatial-ai-character for AnythingUSDZ), `RAVEModelTurn` + `RAVEModelTurnControls` + `raveModelTurnGesture(yaw:)` (turn that model: drag it round or step it an eighth of a turn from the ornament; `apply(…, yaw:)` turns before fitting so it stays on the floor; both apps' volumes) |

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
