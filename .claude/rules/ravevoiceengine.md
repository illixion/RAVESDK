---
paths:
  - "Sources/RAVEVoiceEngine/**"
  - "Tests/RAVEVoiceEngineTests/**"
---

# RAVEVoiceEngine

| Target | Purpose |
|---|---|
| `RAVEVoiceEngine` | One `AVAudioEngine` per process for voice: Apple's voice processing (echo cancellation, noise suppression, AGC) on the microphone, which every client shares, and an output every voice player plays through, so the cancellation hears all of them. Captures subscribe as a realtime sink (each IO buffer, the render thread) or a buffer tap; outputs hand over their nodes and a `connect` closure, and move to each new engine (releasing the microphone needs a fresh one). The session is moved only as far as needed and never back (`.playAndRecord` + `.mixWithOthers` once anything captures). Consumers: Raven's call bridge (`CallAudioEngine`), spatial-ai-character's speech, mouth and dictation; under Nexus they share the one instance, which is the point. Longwave's microphone uplink and dictation are the next candidates. Measured 2026-11-13: the headset's plain microphone cancels nothing, voice processing does not turn other apps down, and system-wide echo cancellation (`prefersEchoCancelledInput`) is not on visionOS |
