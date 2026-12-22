---
paths:
  - "Sources/RAVEDebugAccess/**"
  - "Tests/RAVEDebugAccessTests/**"
  - "Sources/RAVEDebugHelper/**"
  - "Tools/rave-debug"
---

# RAVEDebugAccess

| Target | Purpose |
|---|---|
| `RAVEDebugAccess` | Debugging an app from a paired computer, for an app that ships outside the App Store and offers its DebugTrace server as a setting. RAVECompanion's pairing with the roles turned round: the app on the device approves (six digits) and mints, the computer asks. `RAVEDebugAccess` (the app's side: paired computers in the Keychain as this-device-only, the pairing while the app's pairing screen is open, and `transport`, a `DebugTraceServer.Transport` of TLS 1.2 with a pre-shared key per computer plus an identify proof), `RAVEDebugAccessProtocol` (its own namespace `ravedebug`, ports 8692-8711, the opaque Bonjour record with one tag per paired computer) and, on macOS, `RAVEDebugPairedApps` / `RAVEDebugPairing` / `RAVEDebugProxy`, which the `rave-debug` executable (`Tools/rave-debug` builds and runs it) wraps: `pair`, `list`, `proxy`, `forget`. DebugTrace's `debugtrace-mcp` runs it, being dependency-free Python that can't do TLS-PSK. The one target that links both `RAVECompanion` and `DebugTraceServer`; here because DebugTrace can't import RAVESDK. The app owns every screen and when the server runs. First consumer: Apparition |
