---
paths:
  - "Sources/RAVEMedia/Stills/**"
---

# RAVEMedia — stills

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
