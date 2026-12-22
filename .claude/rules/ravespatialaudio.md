---
paths:
  - "Sources/RAVESpatialAudio/**"
  - "Tests/RAVESpatialAudioTests/**"
---

# RAVESpatialAudio

| Target | Purpose |
|---|---|
| `RAVESpatialAudio` | A PHASE sound stage fed by pull streams: positioned sources, head-locked beds, head-tracked listener, live room reverb; `RAVEChannelFeed` (live multichannel PCM → host-aligned per-channel pull streams), `RAVEHostClockAligner`, `RAVESpeakerLayout` (2.0/5.1/7.1). RAVEFilm re-exports it (tvOS film audio); Longwave's Moonlight surround feeds it |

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
