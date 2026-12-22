---
paths:
  - "Sources/RAVEMedia/HDR/**"
  - "Sources/RAVEMediaCore/HDRColorMath.swift"
  - "Sources/RAVEMediaCore/VideoDynamicRange.swift"
  - "Tests/RAVEMediaTests/HDRFrameConversionTests.swift"
---

# RAVEMedia — HDR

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
