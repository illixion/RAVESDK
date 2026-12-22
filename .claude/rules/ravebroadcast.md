---
paths:
  - "Sources/RAVEBroadcast/**"
  - "Tests/RAVEBroadcastTests/**"
---

# RAVEBroadcast

| Target | Purpose |
|---|---|
| `RAVEBroadcast` | Publishing to an RTSP server (mediamtx): `RAVERTSPPublisher` (ANNOUNCE/SETUP/RECORD, interleaved RTP over one TCP connection, Basic auth, optional RTSPS with a pinned certificate, RTCP sender reports, OPTIONS keepalive), `RAVEH264Packetizer` / `RAVEOpusPacketizer` (RFC 6184 FU-A, RFC 7587), `RAVESDPBuilder`, `RAVEBroadcastVideoEncoder` (RAVECamera's encoder reshaped for RTP: raw NALs, SPS/PPS in-band before each IDR) and `RAVEOpusEncoder` (AudioToolbox's native Opus; explicit RTP timestamps for a source on its own clock), and `RAVEOBSClient` (obs-websocket v5 to OBS on any host: challenge auth, serialized requests, a connect timeout; helpers for a near-live Media Source, a capture source's async delay filter and audio sync offset). Lifted from Longwave's `BroadcastCore` (2026-11-10) and companion `OBSWebSocketClient` (2026-11-14) when spatial-ai-character's program feed became their second consumer; Longwave still compiles its own copies until it switches. Builds on every declared platform |
