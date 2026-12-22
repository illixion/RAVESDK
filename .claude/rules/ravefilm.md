---
paths:
  - "Sources/RAVEFilm/**"
  - "Sources/RAVEFilmLab/**"
  - "Tests/RAVEFilmTests/**"
  - "scripts/run-film-lab.sh"
---

# RAVEFilm

| Target | Purpose |
|---|---|
| `RAVEFilm` | The film player: HEVC/Dolby Vision picture on a host-clock timebase plus Atmos objects as spatial sources, fed by a `FilmAudioSource`: Hypnos's Jellyfin Atmos Objects plugin (`FilmServerClient`), or any source that can describe its sound as a scene, such as Hypnos's `DiscAudioSource`, which serves a disc's 5.1 as five pinned objects plus an LFE bed. Pictures come from the plugin's segments or a `FilmPictureSource`. A `FilmServerClient` built with a `FilmOfflineStore` answers every plugin request from a copy on the device (Hypnos's Library downloads), so offline playback runs the streamed code path. `FilmServerClient.encoding` fetches either the lossless FLAC groups or the plugin's compressed per-segment bundle (`FilmAudioBundle`: a mono AAC/Opus stream per channel, decoded in memory in parallel, loudest first, quietest dropped past a deadline); with a `governor` (`FilmAudioGovernor`, "Auto") each segment's encoding follows what the link has carried (every large transfer, the picture's included, is timed from first byte to last), capped by the path (the app supplies cost and an interface generation), stepping down at once and up after a quiet spell, and sending a total `budget` when even the lowest tier won't fit; the streamer fetches compressed segments up to 8 ahead of its decoded slots (`FilmStreamingAudioSource`, 48 MB of bytes), so a link that drops for a tunnel doesn't reach the sound. `AtmosObjectAudio` sizes its slot count to a 256 MB budget so large scenes don't balloon memory. `FilmPlayer.setSpeed` plays at another speed with the objects time-stretched at their own pitch (`FilmTimeStretch`: WSOLA whose splices every channel's callback shares, so the objects stay sample-locked). A film's picture can also come from another player: `FilmAVPlayerFollower` makes `FilmPlayer` follow an `AVPlayer` (`loadFollowing`, the picture a clock only via `FilmVideoPlayer.loadClock`; anchored on the item timebase's rate changes and time jumps, the player run on the host clock with its volume held at 0, held through the host's own hold while a segment is missing): Hypnos's video window plays object-audio films this way. Never observe a CMTimebase notification on `.main` (CoreMedia posts it holding the timebase's lock: a deadlock). `RAVEFilmLab` is its Mac bench (`scripts/run-film-lab.sh`) |
