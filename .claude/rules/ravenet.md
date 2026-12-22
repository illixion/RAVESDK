---
paths:
  - "Sources/RAVENet/**"
  - "Tests/RAVENetTests/**"
---

# RAVENet

| Target | Purpose |
|---|---|
| `RAVENet` | WebSocket transport: reconnect, keepalive, path gating, wake probing. Also builds on Linux (see below) |

### RAVENet — the transport never decides it is ready

This merges two independently-hardened clients (Spatial Stash's `RemoteWebSocketClient`,
Spatial Home's `HAConnection`). The seam that makes it work: **readiness is app-declared.**
Stash promotes on the first inbound frame; Home promotes on a parsed `auth_ok`. Neither
rule generalises, so:

- the app calls `markReady()` — the only place `retryCount` resets, and where keepalive starts
- frame and state events carry a socket `generation`; app calls pass it back so decisions
  about a replaced socket are discarded. Internal pings capture their socket and recheck
  ownership/readiness/cancellation after building a frame; deadlines and backoff retries
  retain their owner too.
- `requiresHandshake` gates normal sends until ready and permits one `sendHandshake`
  response per socket. A request-timeout deadline recovers a silent handshake. The app
  calls `rejectHandshake` for a protocol rejection: `handshakeRetryLimit` bounds clean
  retries (Spatial Home uses one); repeated rejection halts until explicit `start()`.
  The rejection budget resets after a minute of healthy traffic, not merely `auth_ok`.
- fatal-vs-retryable comes from the app's `failurePolicy` closure
- even the keepalive ping frame is app-supplied (the two apps send different shapes)

It moves `String` frames and nothing else. Message framing, auth handshakes,
request/response correlation and subscriptions all live above it, in the app.

An `actor`, so it serves both concurrency conventions in the app fleet without either
converting. `RAVETransportFailure` decomposes the error into domain/code/description rather
than carrying `any Error`, because `Error` is not `Sendable` and this crosses an actor
boundary.

The **stale-completion guard** after `await task.receive()` — checking `task === webSocketTask`
on *both* the success and error paths — is load-bearing. Only one of the two source
implementations had it on both.

`probeOrReconnect()` is what a scene-phase wake should call, not `forceReconnectNow()`:
visionOS flutters `scenePhase` on gaze shifts, and unconditionally reconnecting churns the
server. `forceReconnectNow()` deliberately does *not* reset `retryCount` — resetting it
there is a reconnect-storm generator.
