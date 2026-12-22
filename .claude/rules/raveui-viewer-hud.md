---
paths:
  - "Sources/RAVEUI/RAVEViewerHUD*.swift"
  - "Sources/RAVEUI/RAVERetainedWindowContent.swift"
  - "Sources/RAVEUI/RAVEWindowPush.swift"
  - "Sources/RAVEUI/RAVEPlayerPopover.swift"
---

# RAVEUI — viewer HUD and retained windows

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
