---
paths:
  - "Sources/RAVENet/**"
  - "Sources/RAVEMediaCore/**"
  - "Sources/RAVESlideshowCore/**"
---

# Linux portable targets

### Linux: the portable targets

`RAVENet`, `RAVEMediaCore` and `RAVESlideshowCore` build and test on Linux,
for RoboFrame's Pi kiosk (`RoboFrame/swift-kiosk`, whose protocol client is
RoboFrame's own `RoboFrameKit`, built on `RAVENet`). When the
manifest is evaluated on Linux it drops every other target and product (the
`#if os(Linux)` block at the end of `Package.swift`), so a plain `swift build` /
`swift test` there works; add a target to that list only once it builds there.

- Logging goes through DebugTrace's dependency-free `DebugLog` product, which builds on
  Linux: `RAVENetLogMessage` is `DebugLogMessage` on every platform and `RAVENetOSLogger`
  is a `DebugLogger`. On Linux the facility's system sink writes to stderr (info and up
  unless `RAVE_LOG_DEBUG=1`, every non-`.public` value withheld unless
  `RAVE_LOG_PRIVATE=1`). It replaced RAVENet's own stand-in message type and stderr
  logger (2026-10-31). The package manifest keeps `DebugLog` in the Linux target set
  because DebugTrace's own manifest drops everything but `DebugLog` there.
- `ws://` on Linux goes through `RAVEPOSIXWebSocket`, RAVENet's own RFC 6455
  client on a plain TCP socket: FoundationNetworking's `URLSessionWebSocketTask`
  (libcurl) keeps most of a core busy while a socket is open, even an idle
  one. `wss://` still uses the task (no TLS in the POSIX client).
  `RAVEWebSocketConnection` picks one; the transport sees the same shape either
  way. There is no `NWPathMonitor`, so the path counts as always satisfied.
- Test with the `swift:6.2.4-noble` Docker image (arm64, matching the Pi). The
  RoboFrame worktree's packages have to be copied under `~` first: Colima
  doesn't share `/private/tmp`.
