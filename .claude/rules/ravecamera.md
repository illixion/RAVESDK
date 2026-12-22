---
paths:
  - "Sources/RAVECamera/**"
  - "Tests/RAVECameraTests/**"
---

# RAVECamera

| Target | Purpose |
|---|---|
| `RAVECamera` | The Persona camera through `AVCaptureSession`, a realtime H.264 encoder, AVCC helpers, the loopback video framing, a virtual camera one app publishes and another subscribes to, and the camera feeds a page's camera proxy relays (`RAVECameraFeed`: the Persona, a loopback subscription, `RAVEInProcessCamera`) |

### RAVECamera — the frame WebKit never gives you

A convergence of Longwave's Broadcast tab (`BroadcastCaptureSession` +
`BroadcastVideoEncoder`) and Raven's screen-share extension (`ScreenBroadcastEncoder` +
`AVCCBuilder`). The trigger was a measurement, and it is the reason to keep the capture
half here rather than treating it as Longwave's: **on visionOS, `AVCaptureSession`
delivers the Persona as a landscape 1920×1080 frame, and WebKit's `getUserMedia` delivers
the same sensor reframed** — 720×1280 portrait for a 16:9 ask, 1080×1080 for an
unconstrained one, never the native frame. Raven's camera proxy therefore captures with
`RAVEPersonaCamera` itself and feeds the page H.264, which made the capture session and
the encoder shared code by definition.

Design points worth keeping:

- **Its own product, not a corner of RAVEMedia.** Two consumers are ReplayKit broadcast
  extensions (Longwave's `LongwaveBroadcast`, Raven's `RavenBroadcast`) that want the
  encoder and nothing else; linking Core ML and Metal shaders into an extension to encode
  a screen would be the wrong shape.
- **`RAVEH264Encoder` emits AVCC access units verbatim and leaves the RTP shaping to the
  caller.** That is the one thing the two original encoders genuinely disagreed on: a
  WebCodecs decoder wants the buffer exactly as VideoToolbox produced it, RTP wants it
  split into NAL units with SPS/PPS prepended to each IDR. Longwave's
  `BroadcastVideoEncoder` is now a thin wrapper doing the latter with `RAVEAVCC.nalUnits`.
  The tuning — realtime, no B-frames, 1 s GOP, lazy session from the first frame — was
  identical in both and paid for on device.
- **`RAVEAVCC` is `AVCCConfig`'s inverse**, and Raven's `AVCCRoundTripTests` pins them
  together because the parser stayed in Raven (it belongs to the page→app decode side).
  The builder's own layout tests are here in `RAVECameraTests`.
- **Builds on macOS so `swift test` reaches the container arithmetic.** AVFoundation and
  VideoToolbox exist there; only `AVCaptureSession`'s interruption notifications are
  iOS-family and are guarded `#if os(iOS) || os(visionOS)`.
- **The camera is device-exclusive across processes.** WebKit's capture runs in another
  process, so a page holding the camera and this session cannot both have it — whichever
  starts second is interrupted with `videoDeviceInUseByAnotherClient`. Raven's page script
  stops the WebKit track *before* asking for this session; the type documents the rule,
  the caller has to honour it.

- **`RAVEVideoFraming` is the one wire format for encoded video between two processes on a
  device**, lifted from Raven's `BroadcastFraming` (2026-10-17) when the virtual camera needed
  the same thing. Each stream opens with its own magic (`RVN1` screen share, `RVC1` camera), so
  a client on the wrong port fails on the first bytes. The config carries the frame size
  (trailing, read as 0×0 when absent) and there is a `keyframeRequest` for the control
  direction.
- **`RAVEVirtualCamera` exists because visionOS has no virtual capture device.**
  spatial-ai-character publishes its performed avatar (`RAVEVirtualCameraPublisher`, loopback
  port 46415) and Raven's camera proxy subscribes (`RAVEVirtualCameraSubscriber`) instead of
  starting the Persona. The publisher listens and the subscriber dials, because a camera exists
  before anyone opens it; `onSubscribersChanged` is the owner's cue to render only while
  someone watches. Anything local can dial loopback, so the owner must show when it is being
  watched. Flow control is Raven's relay rule: never drop a lone delta, drop to the next
  keyframe and ask for it at once. `swift test` runs it over real sockets.
- **`RAVEInProcessCamera` is the same camera without the socket**, for a proxy in the
  publishing app itself (spatial-ai-character's call window). Same API as the publisher, and
  `makeFeed()` hands out `RAVECameraFeed`s, so the proxy cannot tell it from loopback. A late
  joiner gets the config and waits for the keyframe the owner is asked for. `publish` comes
  from the encoder's thread: all state is behind one lock, and deliveries are enqueued on each
  feed's serial queue while holding it, which is what keeps each stream in publish order. Its
  tests also pass under `--sanitize=thread`.
- **The feeds** (`RAVECameraFeed`, lifted from Raven 2026-10-17): `RAVEPersonaCameraFeed`
  (capture → HEVC, chosen for decode latency in WebKit's `VideoDecoder`, not bitrate; 2 s
  GOP), `RAVEVirtualCameraFeed` (a loopback subscription). Buffer-owning classes count
  themselves in `RAVELiveObjects`, which an app's memory heartbeat prints: a count that only
  goes up is a leak named outright.
