---
paths:
  - "Sources/RAVECompanion/**"
  - "Tests/RAVECompanionTests/**"
---

# RAVECompanion

| Target | Purpose |
|---|---|
| `RAVECompanion` | Pair a device with a companion computer and talk to it over authenticated channels: Bonjour announcement and knock (ports open only while a paired device asks), numeric-comparison pairing, a token per device with grants, TLS-PSK channels with per-connection identity proofs, the address link, the host's pairing server, presence (macOS) and port listener. Lifted from Longwave; its wire format, which the Windows Companion shares, is pinned by golden vectors |

### RAVECompanion — Longwave's wire format, shared

Moved out of Longwave on 2026-11-01 so other apps can pair with a computer the same way:
spatial-ai-character talks to Longwave's Companion (today through the Longwave app, see its
`docs/codex-voice.md`). Its wire format is also planned for pairing headsets and workers with Vergence's
analysis coordinator, through a Rust port tested against `longwave-golden.json`
(`Hypnos/docs/plans/analysis-workers.md`). What matters
when touching it:

- **The bytes are fixed.** The Windows Companion (`Longwave/CompanionWindows/backend/Devices/`)
  implements the same knock tag, exchange, grant sealing, PSK schedule and identify proof, and
  every paired device holds a token derived under them. `longwave-golden.json` holds values the
  Longwave code produced before the move; `RAVECompanionTests` must keep matching them. JSON key
  order is not part of the format (compare parsed objects), field names are (`macID`,
  `headsetID`, `sshPublicKey` stay as Longwave named them).
- **A namespace per host app.** `RAVECompanionNamespace` holds the Bonjour stems, the HKDF
  labels, the link scheme and the direct pairing port. An app talking to Longwave's Companion
  uses `.longwave`; an app with its own host defines its own, so the two never answer each other.
  Each service type must be in the app's `NSBonjourServices`.
- **Grants are the app's**, a `String`-backed enum; the library is generic over it
  (`RAVEPairingMessage<Grant>`, `RAVECompanionKeyring<Grant>`, the client and server).
- **The host's approval UI is the app's**: `RAVEPairingServer.approve` is an async callback with
  `isPeerLost` and the deadline, so a modal dialog can close itself when the device goes away
  (Longwave's NSAlert does). `onApprovalCancelled` fires if the exchange ends while it is up.
- **TLS 1.2 PSK only** (`RAVECompanionChannel`): Network.framework's boringssl discards an
  external PSK under TLS 1.3. A server can't learn which PSK a connection used, hence the
  identify proof over an RFC 5705 exporter with an empty context.
- Longwave keeps its names through typealiases and small adapters (`Shared/CompanionPairing.swift`,
  `Shared/CompanionDevices.swift`, `CompanionLocator.swift`…). Its watch target compiles
  `CompanionDevices.swift` but can't link RAVESDK (no watchOS), so that file falls back to a
  plain `CompanionIdentify` struct under `#if !canImport(RAVECompanion)`.
- **`RAVECompanionHTTPClient`** speaks HTTP/1.1 over a channel's TLS-PSK connection, for a host
  whose API answers on its paired channel (Vergence's coordinator: `VergenceAPI/v1`, port 8421).
  URLSession can't offer an external PSK. It sends no identify message and no Authorization:
  it is for hosts that read the device from the PSK identity (OpenSSL can; a Network.framework
  server can't, so a Swift host would still need the identify proof). Keep-alive with a small
  pool, Content-Length or chunked bodies, a reused connection the host closed is retried once.
- Not moved: Longwave's device registry (legacy shared token, SSH keys in `authorized_keys`),
  the Projects channel's own per-agent PSKs, and the audio/native/inject clients and servers.
  The authenticated audio client is the next candidate (spatial-ai-character needs it).
