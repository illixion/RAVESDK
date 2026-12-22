---
paths:
  - "Sources/RAVEHealthWorkout/**"
  - "Tests/RAVEHealthWorkoutTests/**"
---

# RAVEHealthWorkout

| Target | Purpose |
|---|---|
| `RAVEHealthWorkout` | A play session saved to Health as a workout (`fitnessGaming`, active energy), like Oculus Move. `RAVEWorkoutRecorder` (an actor: `start`, `addEnergy(start:end:kilocalories:)` with plain intervals, `finish(at:metadata:)` → the workout's UUID, `discard`, `resume(from:)`) over `HKWorkoutBuilder`, since visionOS has no `HKWorkoutSession`/`HKLiveWorkoutBuilder`; `RAVEWorkoutSessionState` (Codable ledger an app persists to finish after a relaunch); `RAVEWorkoutHealth` (authorization, write access, the latest body mass, and a read-back of other sources' heart rate and energy over a session for calibration). The motion→kcal estimator is RAVEEngine's and is never imported: the app joins them. Builds everywhere; on tvOS (no HealthKit) and native macOS (no Health store) it reports `.unavailable`. First consumer Longwave (PCVR), then spatial-ai-character |

### RAVEHealthWorkout — the session earns its place in Health before anything is written

Plan: `~/Projects/spatial-ai-character/docs/vr-fitness-plan.md`. Things that look arbitrary and aren't:

- **`HKWorkoutBuilder.addSamples` saves to Health at once, and `discardWorkout` leaves those samples
  there** (SDK header). So nothing is written until the session would be kept (`minimumDuration`, 2 min, and
  `minimumKilocalories`, 1 kcal, both from the start), then full samples go to the builder every
  `flushInterval` (5 min), and `discard` deletes what was written. A game opened and closed leaves no trace.
- **Intervals merge into samples of up to a minute** (`binDuration`, a new one after a 10 s gap): the estimator
  reports every frame or second, Health keeps every sample as a row. Totals stay exact. Intervals may not run
  backwards (an overlap is trimmed, its energy scaled with it), and faster than 30 kcal/min is an estimator fault,
  refused rather than capped.
- **Recovery is the app's persistence, not HealthKit's.** A builder dies with its process. `onStateChange` hands
  out `RAVEWorkoutSessionState` (Codable; its field names are a stored format); `resume(from:)` starts a fresh
  builder at the session's start and attaches the samples already saved, by UUID. The workout carries
  `HKMetadataKeySyncIdentifier` `rave.workout.<session id>`, and `finish` first looks for one already saved under
  it, so a crash between saving and clearing the persisted state doesn't save a second workout. One window is
  left: a crash between `addSamples` succeeding and the state recording their ids leaves those samples in Health
  outside the workout.
- **No RAVEConsent.** That is for personal data leaving the app for a model or a server. Writing the app's own
  estimate to Health and reading the weight for an on-device estimate stay between the app and Health, whose
  own per-type sheet is the consent. Sending a session, the weight or the read-back to a model asks through
  RAVEConsent then, in the app (spatial-ai-character's `bodyData` kind).
- **Denied, undetermined or unavailable Health is a logged no-op**, a `RAVEWorkoutFinishResult`, never a throw.
  `.notDetermined` keeps the session so the app can ask and finish again; `.failed` (HealthKit errored) keeps it
  for a retry.
- **The integration test can't run here.** HealthKit is available in the visionOS 27 simulator, but a package
  test runs in `xctest`, which has no `com.apple.developer.healthkit` entitlement: `requestAuthorization` fails
  with HealthKit error 4 (checked 2026-11-21). Saving and reading back a workout needs a host app with the
  entitlement, and a person to answer Health's sheet once. The recorder's logic is tested against a stand-in
  backend (`RAVEWorkoutRecorderTests`).
- An app needs the HealthKit capability and `NSHealthShareUsageDescription` / `NSHealthUpdateUsageDescription`.
