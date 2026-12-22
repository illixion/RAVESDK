---
paths:
  - "Sources/RAVEMedia/Stereo/**"
---

# RAVEMedia — stereo pump: timing and GPU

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
