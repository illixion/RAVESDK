---
paths:
  - "Sources/RAVEDeviceSetup/**"
  - "Tests/RAVEDeviceSetupTests/**"
  - "Sources/CRAVEArgon2/**"
---

# RAVEDeviceSetup

| Target | Purpose |
|---|---|
| `RAVEDeviceSetup` | Hand an app's configuration, secrets included, to the same app on another device: the receiver shows a QR code carrying a fresh public key, the sender seals its payload to it (HPKE) and sends it over Bonjour. Or through a file, `RAVESealedFile`: sealed under five EFF words (Argon2id, ChaCha20-Poly1305) for AirDrop, Files, or two apps on one device |

### RAVEDeviceSetup — the QR code is the only channel the key travels on (and a file's words the other)

Written so Hypnos could provision an Apple TV (no AirDrop, no Files app, a Siri Remote
for typing API keys); the app on both ends is the same app, and the payload is any
`Codable` the app defines. The protocol is in `RAVESetupCode.swift`'s header. What
matters when touching it:

- **The receiver's public key is only ever in the QR code**, never in the Bonjour
  record. That is the whole authentication story: a sender that didn't see the screen
  can't seal a payload the receiver opens, and the receiver drops such a connection
  without replying and keeps waiting. Every `start()` makes a new key pair; `stop()`
  discards it.
- **HPKE, not TLS-PSK.** A short code as a TLS pre-shared key can be brute-forced
  offline from one recorded handshake; a QR code has room for a whole X25519 key. The
  reply is sealed under a secret both sides export from the HPKE context, so the
  sender's "sent" means the receiver really opened it.
- **No permissions on the sender.** The system Camera opens the app's own URL scheme
  (`<scheme>://setup?...`) on iPhone/iPad; everywhere else `RAVESetupScanPhotoButton`
  reads a picked photo through the out-of-process `PhotosPicker` and Vision. No camera
  or photo-library prompt either way.
- **The sender connects to the named Bonjour instance directly**, with no browse, so it
  enumerates nothing else on the network.
- **Each consumer declares its `bonjourType` under `NSBonjourServices`** and has an
  `NSLocalNetworkUsageDescription`. Without the first, the receiver can't advertise and
  the sender can't resolve.
- `swift test` runs real transfers over Bonjour on the host, including a forged key
  being dropped while the receiver keeps waiting.

**`RAVESealedFile`, the same payload through a file (2026-11-09).** For two devices that can't see
each other, two apps on one device (Convolution and its copy inside Nexus have different
containers and keychains), or a setup kept in a folder. The scheme is Apparition's
`.apparitionkey` (`core/src/share.rs`), so a change to one should be looked at against the other:

- **Five words from the EFF short wordlist 2.0** (`RAVESealedWords`, 1,295 words without "yo-yo",
  about 51.7 bits), shown on the sending device and **never in the file**. Read back as typed or
  dictated: any case or separators, each word known by its first three letters.
- **Argon2id (64 MiB, four passes, one lane) then ChaCha20-Poly1305.** CryptoKit has no Argon2,
  so `CRAVEArgon2` is Monocypher 4.0.2 vendored whole (BSD-2-Clause or CC0; only `crypto_argon2` is
  called). It blocks for about a second, so `RAVESealedFile` runs it detached.
- **The header is the associated data**, as one line per field in a fixed order
  (`File.authenticatedHeader`), not as JSON, so no encoder's key order matters. Only `from` is
  readable without the words, so the receiver can say whose file it is.
- **The cost settings travel in the file**, so a later version can raise them; a file asking for more
  than 256 MiB or 16 passes is refused before anything is derived.
- The app names its kind of file in `format`, and a file of another format is refused first.
- **The tests include a file made by another implementation** (Python's `cryptography`, with the cost
  turned down) that must open, and the same inputs must give the same sealed bytes. Regenerate it
  if the header layout changes, never the other way round.
