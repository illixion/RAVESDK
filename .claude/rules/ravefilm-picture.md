---
paths:
  - "Sources/RAVEFilm/FilmVideoPlayer.swift"
  - "Sources/RAVEFilm/FilmPictureSource.swift"
  - "Sources/RAVEFilm/FilmPlayer.swift"
  - "Sources/RAVEFilm/FilmServerClient.swift"
  - "Sources/RAVEMedia/Stereo/RAVEExternalStereoVideoView.swift"
---

# RAVEFilm — pictures and stereo taps

**Clocked compressed-picture taps.** `SampleBufferFrameSource` takes samples
from RAVEFilm's `FilmVideoPlayer.onSampleBuffer` hook and its timebase. It
prefetches compressed samples, decodes in DTS order on the pump queue with
100ms lookahead for B frames, and presents the latest decoded PTS due on the
host clock. It never seeks or owns audio. `onFlush` resets its generation so
old-seek callbacks cannot paint new playback. `PumpFrameSource`'s BGRA contract
is enforced by VideoToolbox output attributes. macOS tests use a synthetic
H.264 B-frame fixture to verify timing, reset and duplicate suppression.
A sample that already holds a pixel buffer skips decoding and is converted
to BGRA with a `VTPixelTransferSession`.

**Pictures the platform can't decode.** `FilmVideoPlayer.load(_: FilmPictureSource)`
replaces the plugin's segments with frames an app decodes itself (Hypnos's
`MVCPictureSource`: Blu-ray MVC 3D via the local `vergence` package, formerly mvc3d). Frames are
uncompressed sample buffers in film time, starting exactly at the seek
target, fed to the same display layer and timebase, so `FilmPlayer`'s audio
anchoring is unchanged; only `pictureAheadSeconds` (0.75 s) is queued, as
each is megabytes. Audio tracks: `FilmServerClient.audioTracks(languages:)` (the plugin's `Tracks`,
empty from an older plugin) and `audioStream`, sent on every audio request;
`FilmPlayer.load` starts on the plugin's default for `FilmServerClient.deviceLanguages`,
and `selectAudioTrack(_:)` swaps only the audio at the playhead (the stages rebuild
because `player.audio` changes). `FilmPictureFrame.stereo` carries the frame-packed picture
for the stereo tap. `FilmVideoPlayer.isLoaded` replaces `index != nil` as the
"a picture is loaded" test.

**Picture tiers.** The plugin's index lists lower tiers by height
(`FilmVideoIndex.pictureHeights`, e.g. `[1440, 1080]`; empty from an older
plugin and always empty for a download, whose client never sends `height`).
They are HEVC transcodes cut on the same index, so `FilmVideoPlayer` can change
tier at any segment: `load(_:startAt:pictureHeight:)` opens at one, and
`setPictureHeight(_:)` fetches the new tier's segment at the playhead and its
init (segment first, so the plugin's run there writes the init) while the old
picture plays, then flushes (`onFlush` too) and feeds from the playhead's
keyframe interval with the frames before it hidden. It never parks or
re-anchors the timebase, so the audio clock is untouched; a seek still priming
is repeated in the new tier instead, so `FilmPlayer`'s wait on `isPrimed` holds.

`RAVEExternalStereoVideoView` mounts a host-owned frame source in visionOS
using the measured 90pt video recess. The host must reserve ornament space and
keep its transport attached to its own clock. A compressed tap currently adds
a second decode session while the original HDR layer remains mounted; changing
this or claiming HDR fidelity/performance requires device measurements.
