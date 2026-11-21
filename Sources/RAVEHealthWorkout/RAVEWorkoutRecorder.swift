//
//  RAVEWorkoutRecorder.swift
//  RAVEHealthWorkout
//
//  Records a play session as a Health workout (`fitnessGaming` by default,
//  as Oculus Move did): start, energy intervals from the motion estimator as
//  they come, finish. The estimator lives in RAVEEngine and this package never
//  imports it; the two meet in the app, which passes plain intervals here.
//
//  The life of a session:
//  - `start` opens a ledger (`RAVEWorkoutSessionState`). Nothing touches
//    Health yet.
//  - `addEnergy` validates each interval and merges it into minute-long
//    samples. Once the session is long enough and has enough energy that it
//    would be saved, full samples are added to an `HKWorkoutBuilder` every
//    `flushInterval` (each add saves them to Health at once).
//  - `finish` adds the rest and saves the workout, or discards a session
//    that is too short or nearly empty, deleting anything it already wrote.
//  - Every change is reported through `onStateChange`. An app that persists
//    it can `resume(from:)` after being suspended and killed, and finish or
//    discard the session in the new process: samples already in Health are
//    found again by id and attached to a fresh builder, and the workout's
//    sync identifier stops a repeated finish from saving it twice.
//
//  Consent: this does not go through RAVEConsent, on purpose. RAVEConsent is
//  for personal data leaving the app's hands for a model or a server. Saving
//  the app's own estimate to Health, and reading the wearer's weight for an
//  on-device estimate, keep the data on the device and between the app and
//  Health; Health's own authorization sheet is the consent for both, and it
//  is per type and revocable in Settings. An app that later sends a session
//  (or the weight, or the calibration read-back) to a model asks through
//  RAVEConsent at that point, as spatial-ai-character's `bodyData` does.
//
//  Denied or unavailable Health is a no-op with a logged reason, never a
//  crash or a thrown error at the call site.
//

import DebugLog
import Foundation

/// How a `finish` ended.
public enum RAVEWorkoutFinishResult: Sendable, Equatable {
    /// Saved. The id is nil when Health saved it but would not return the
    /// object because the device was locked.
    case saved(workoutID: UUID?)
    /// Too short or too little energy: nothing is left in Health.
    case discarded(RAVEWorkoutDiscardReason)
    /// Not written, and the session is over.
    case notSaved(RAVEWorkoutNotSavedReason)
    /// HealthKit failed while saving. The session is kept: call `finish`
    /// again (it resumes where it stopped) or `discard`.
    case failed(String)

    public var workoutID: UUID? {
        if case .saved(let id) = self { return id }
        return nil
    }
}

public enum RAVEWorkoutNotSavedReason: String, Sendable, Equatable {
    /// No session was running.
    case notRecording
    /// No Health store on this device.
    case unavailable
    /// The wearer turned writing off in Health.
    case denied
    /// Writing was never asked for. The session is kept, so the app can
    /// call `RAVEWorkoutHealth.requestAuthorization` and `finish` again.
    case notDetermined
}

public actor RAVEWorkoutRecorder {
    public typealias StateHandler = @Sendable (RAVEWorkoutSessionState?) -> Void

    public let configuration: RAVEWorkoutConfiguration
    /// The session in progress, nil when none. Persist it from
    /// `onStateChange` rather than polling this.
    public private(set) var state: RAVEWorkoutSessionState?

    private let backend: any RAVEWorkoutBackend
    private let onStateChange: StateHandler?
    private let log = RAVEWorkoutLog.workout

    /// The builder for this process's part of the session. Its life is the
    /// process's, so it is not in `state`; after a resume a new one begins
    /// and the samples saved by the last one are attached to it.
    private var builder: (any RAVEWorkoutBuilding)?
    private var attached: Set<UUID> = []
    private var flushTask: Task<Void, Never>?
    private var loggedWriteBlock = false

    /// - Parameters:
    ///   - health: the Health access to write through; one per app is enough.
    ///   - onStateChange: called after every change with the state to
    ///     persist, or nil once the session is over. Called on the recorder's
    ///     executor: keep it quick (an encode and a `UserDefaults` write).
    public init(health: RAVEWorkoutHealth = RAVEWorkoutHealth(),
                configuration: RAVEWorkoutConfiguration = .default,
                onStateChange: StateHandler? = nil) {
        self.init(backend: health, configuration: configuration, onStateChange: onStateChange)
    }

    init(backend: any RAVEWorkoutBackend, configuration: RAVEWorkoutConfiguration, onStateChange: StateHandler?) {
        self.backend = backend
        self.configuration = configuration
        self.onStateChange = onStateChange
    }

    public var isRecording: Bool { state != nil }
    public var totalKilocalories: Double { state?.totalKilocalories ?? 0 }

    // MARK: - Session

    /// Starts a session. False (and logged) when one is already running:
    /// finish or discard it first.
    @discardableResult
    public func start(at date: Date = Date()) -> Bool {
        guard state == nil else {
            log.error("Workout start refused: a session is already recording")
            return false
        }
        let session = RAVEWorkoutSessionState(start: date, configuration: configuration)
        state = session
        builder = nil
        attached = []
        loggedWriteBlock = false
        log.notice("Workout started, session \(session.id, privacy: .private(mask: .hash))")
        changed()
        return true
    }

    /// Takes over a session persisted by an earlier process, with the rules
    /// it began under. Then add energy, `finish` or `discard` as usual.
    @discardableResult
    public func resume(from saved: RAVEWorkoutSessionState) -> Bool {
        guard state == nil else {
            log.error("Workout resume refused: a session is already recording")
            return false
        }
        guard saved.version <= RAVEWorkoutSessionState.currentVersion else {
            log.error("Workout resume refused: state version \(saved.version, privacy: .public) is newer than this build")
            return false
        }
        state = saved
        builder = nil
        attached = []
        loggedWriteBlock = false
        log.notice("Workout resumed, session \(saved.id, privacy: .private(mask: .hash)), \(saved.entries.count, privacy: .public) samples, \(saved.entries.filter { $0.savedID != nil }.count, privacy: .public) already in Health")
        changed()
        return true
    }

    /// Records energy spent between `start` and `end`. Intervals may come in
    /// any size; they must not run backwards in time (a part before the last
    /// one's end is cut off, its energy with it).
    @discardableResult
    public func addEnergy(start: Date, end: Date, kilocalories: Double) -> RAVEEnergyIntervalVerdict {
        guard state != nil else { return .notRecording }
        let verdict = state!.add(RAVEEnergyInterval(start: start, end: end, kilocalories: kilocalories))
        switch verdict {
        case .accepted:
            break
        case .trimmed:
            log.debug("Energy interval trimmed to follow the last one")
        default:
            log.info("Energy interval refused: \(verdict.rawValue, privacy: .public)")
        }
        changed()
        scheduleFlush()
        return verdict
    }

    /// Ends the session at `end` and saves it, or discards it under the
    /// configured minimums. `metadata` names what was played; the workout is
    /// always marked indoor (`HKMetadataKeyIndoorWorkout`).
    public func finish(at end: Date = Date(), metadata: RAVEWorkoutMetadata = RAVEWorkoutMetadata()) async -> RAVEWorkoutFinishResult {
        await flushTask?.value
        guard var session = state else { return .notSaved(.notRecording) }

        let effectiveEnd = session.effectiveEnd(for: end)
        if effectiveEnd > end {
            log.info("Workout end moved \(effectiveEnd.timeIntervalSince(end), format: .fixed(precision: 0), privacy: .public) s later, to cover samples already in Health")
        }
        session.seal(at: effectiveEnd)
        state = session
        changed()

        if let reason = session.discardReason(endingAt: effectiveEnd) {
            log.notice("Workout discarded: \(reason.rawValue, privacy: .public), \(effectiveEnd.timeIntervalSince(session.start), format: .fixed(precision: 0), privacy: .public) s, \(session.totalKilocalories, format: .fixed(precision: 1), privacy: .private) kcal")
            await removeEverything()
            return .discarded(reason)
        }
        guard backend.isAvailable else {
            log.notice("Workout not saved: no Health store on this device")
            close()
            return .notSaved(.unavailable)
        }
        switch backend.writeAccess() {
        case .authorized:
            break
        case .denied:
            log.notice("Workout not saved: writing to Health is turned off")
            builder?.discard()
            close()
            return .notSaved(.denied)
        case .notDetermined:
            log.notice("Workout not saved yet: Health access was never requested; session kept")
            return .notSaved(.notDetermined)
        case .unavailable:
            close()
            return .notSaved(.unavailable)
        }

        // A finish that crashed after saving: the workout is already there.
        if let existing = await backend.workoutID(syncIdentifier: session.syncIdentifier) {
            log.notice("Workout was already saved before a relaunch: \(existing, privacy: .private(mask: .hash))")
            close()
            return .saved(workoutID: existing)
        }

        do {
            let builder = try await activeBuilder(for: session)
            try await save(indices: Array(session.entries.indices), with: builder)
            let id = try await builder.finish(at: effectiveEnd, metadata: metadata,
                                              syncIdentifier: session.syncIdentifier)
            let saved = state?.entries.count ?? 0
            log.notice("Workout saved: \(id, privacy: .private(mask: .hash)), \(effectiveEnd.timeIntervalSince(session.start), format: .fixed(precision: 0), privacy: .public) s, \(saved, privacy: .public) samples, \(session.totalKilocalories, format: .fixed(precision: 1), privacy: .private) kcal")
            close()
            return .saved(workoutID: id)
        } catch {
            // The builder may be half-way through; a retry starts a fresh one
            // and re-attaches what is already in Health.
            log.error("Workout save failed, session kept for a retry: \(error, privacy: .public)")
            self.builder = nil
            attached = []
            return .failed(error.localizedDescription)
        }
    }

    /// Ends the session without saving, and deletes any samples it already
    /// wrote to Health.
    public func discard() async {
        await flushTask?.value
        guard state != nil else { return }
        log.notice("Workout discarded by the app")
        await removeEverything()
    }

    /// Waits for a background flush to end. For tests.
    func settle() async {
        await flushTask?.value
    }

    // MARK: - Writing

    private func scheduleFlush() {
        guard flushTask == nil, let session = state, !session.flushableIndices().isEmpty else { return }
        flushTask = Task { await self.flush() }
    }

    private func flush() async {
        defer { flushTask = nil }
        guard let session = state else { return }
        let indices = session.flushableIndices()
        guard !indices.isEmpty else { return }
        guard backend.writeAccess() == .authorized else {
            if !loggedWriteBlock {
                log.notice("Samples kept in memory: Health write access is \(self.backend.writeAccess().rawValue, privacy: .public)")
                loggedWriteBlock = true
            }
            return
        }
        do {
            let builder = try await activeBuilder(for: session)
            try await save(indices: indices, with: builder)
        } catch {
            log.error("Sample flush failed, kept for the next one: \(error, privacy: .public)")
            self.builder = nil
            attached = []
        }
    }

    /// The builder for this process, begun at the session's start, with the
    /// samples earlier processes saved attached.
    private func activeBuilder(for session: RAVEWorkoutSessionState) async throws -> any RAVEWorkoutBuilding {
        let builder: any RAVEWorkoutBuilding
        if let existing = self.builder {
            builder = existing
        } else {
            builder = backend.makeBuilder(configuration: session.configuration)
            try await builder.begin(at: session.start)
            self.builder = builder
        }
        let earlier = session.entries.compactMap(\.savedID).filter { !attached.contains($0) }
        if !earlier.isEmpty {
            let found = try await builder.reattach(earlier)
            attached.formUnion(earlier)
            if found < earlier.count {
                log.error("\(earlier.count - found, privacy: .public) of \(earlier.count, privacy: .public) saved samples were not found in Health")
            }
        }
        return builder
    }

    /// Saves the unsaved entries among `indices` and records their ids.
    /// Entries only ever append, so indices stay valid across the await.
    private func save(indices: [Int], with builder: any RAVEWorkoutBuilding) async throws {
        guard let session = state else { return }
        let pending = indices.filter { session.entries[$0].savedID == nil }
        guard !pending.isEmpty else { return }
        let ids = try await builder.add(pending.map { session.entries[$0].interval })
        guard state?.id == session.id else { return }
        for (index, id) in zip(pending, ids) {
            state?.entries[index].savedID = id
            attached.insert(id)
        }
        log.info("Added \(ids.count, privacy: .public) energy samples to the workout")
        changed()
    }

    private func removeEverything() async {
        let saved = state?.entries.compactMap(\.savedID) ?? []
        builder?.discard()
        if !saved.isEmpty {
            do {
                try await backend.deleteSamples(saved)
                log.info("Deleted \(saved.count, privacy: .public) energy samples of the discarded session")
            } catch {
                log.error("Could not delete \(saved.count, privacy: .public) samples of a discarded session: \(error, privacy: .public)")
            }
        }
        close()
    }

    private func close() {
        state = nil
        builder = nil
        attached = []
        changed()
    }

    private func changed() {
        onStateChange?(state)
    }
}
