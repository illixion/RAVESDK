---
paths:
  - "Sources/RAVEHome/**"
  - "Tests/RAVEHomeTests/**"
---

# RAVEHome

| Target | Purpose |
|---|---|
| `RAVEHome` | Home Assistant and HomeKit behind one `HomeBackend` protocol (extracted from Spatial Home, 2026-11-10; Hypnos's sleep timer is the second consumer). `HAConnection` (the HA WebSocket protocol on RAVENet's `RAVEWebSocketTransport`), `HomeKitConnection` (`HMHomeManager` lazily created in `activate()`, each `HMService` mapped to an `HAEntity`; **native macOS has no HomeKit module, so there it is a stub that reports "unavailable"** via `#if canImport(HomeKit)`), `HAEntity` (the universal accessory snapshot), `EntityIcon` / `DomainDisplayName` / `WeatherCondition`, `HAConfig`. On top: `HomeDesiredState` (what to put an accessory in, and `options(for:)` so a picker never offers "Lock" for a lamp), `HomeBackend.apply(_:toEntity:)` (awaitable, throws, unlike the fire-and-forget commands), `HomeActionTarget` (a saved action with the name, room and icon it had when picked, so it renders offline) and `HomeActionRunner` (runs a list, waits for readiness, retries once, returns outcomes). No UI and no persistence: the app stores the HA token in its Keychain. Logs through `DebugLog` only (URLs, ids and names `.private`, tokens `.sensitive`). HomeKit needs the `com.apple.developer.homekit` entitlement and a profile that carries it, which the wildcard sideload profile does not |
