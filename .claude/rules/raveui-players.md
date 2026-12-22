---
paths:
  - "Sources/RAVEUI/RAVEPlayerControls.swift"
  - "Sources/RAVEUI/RAVEPlayerPopover.swift"
  - "Sources/RAVEUI/RAVEScrubPreview.swift"
  - "Sources/RAVEUI/RAVEMiniPlayer.swift"
  - "Tests/RAVEUITests/RAVEMiniPlayerTests.swift"
---

# RAVEUI — player controls and mini player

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
