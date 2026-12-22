---
paths:
  - "Sources/RAVEFaceTracking/**"
  - "Tests/RAVEFaceTrackingTests/**"
---

# RAVEFaceTracking

| Target | Purpose |
|---|---|
| `RAVEFaceTracking` | The wearer's face from their Persona. `RAVEPersonaFaceTracker` captures the Persona camera (`RAVEPersonaCamera`) or loops a file, reads one frame at a time (late frames dropped) with the model `reader` names, and keeps the newest `FaceLandmarks`: Vision's `DetectFaceLandmarksRequest` (`.vision`, the default), or MediaPipe's face mesh and blend shape model through Core ML (`.mesh`, `FaceMeshReader`, three bundled models, 4.9 MB), which tells a wink from a blink. `FaceSolver` (framework-free) measures them in the face's own frame against a learnt or calibrated rest face and gives ARKit's 52 `FaceBlendShape`s (the ones a 2D face shows: lids, brows, jaw, smile/frown, pucker/funnel, stretch, mouth side) plus an `EyeLook` from the pupils; landmarks that carry a model's own scores (`modelShapes`, the mesh reader's) give the shapes from those instead, against their own rest values. `VRChatFaceOSC` turns a reading into OSC messages: VRChat's own eye tracking and avatar parameters (VRCFaceTracking v2 names or ARKit names). Consumers: spatial-ai-character (perform mode's avatar face); Longwave's PC VR path is the planned second (VRChat over OSC). macOS 15+ for the Vision API |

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
