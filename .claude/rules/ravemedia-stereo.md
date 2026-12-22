---
paths:
  - "Sources/RAVEMedia/Stereo/**"
  - "Sources/RAVEFilm/FilmVideoPlayer.swift"
---

# RAVEMedia — stereo pump: seams and recovery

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
