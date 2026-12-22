---
paths:
  - "Sources/RAVEMedia/**"
  - "Tests/RAVEMediaTests/**"
---

# RAVEMedia

| Target | Purpose |
|---|---|
| `RAVEMedia` | Core ML depth, the offline depth converter, and the windowed-stereo warp. Now a thin RealityKit/SwiftUI player over `~/Projects/vergence` (public, cross-platform), which holds the pipeline: the Apple engine in `VergenceApple`, and the Foundation-only half in `VergenceCore` (`PackedStereoLayout`, `Pseudo3DSettings`, `DepthRefinement`/anchoring/budget/shot mapping, `DepthHistogram`), which RAVEMedia re-exports (`VergenceExports.swift`) so `import RAVEMedia` still reaches them; their tests run there. Vergence is optional for the package: without a `../vergence` checkout, Package.swift leaves out RAVEMedia, RAVESlideshow, RAVEFilm and RAVEFilmLab (`needsVergence`), so apps that use none of them resolve without it; add a target that imports RAVEMedia to that set |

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
