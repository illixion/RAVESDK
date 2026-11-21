//
//  RAVEWorkoutHealth.swift
//  RAVEHealthWorkout
//
//  Everything that touches HealthKit: authorization, the workout builder,
//  and the two reads (the latest body mass for the estimator's weight, and
//  what other sources wrote during a session, for calibration).
//
//  Platform facts (visionOS 27.2 / iOS 27.2 / macOS 27 SDKs, 2026-11-21):
//  - `HKWorkoutBuilder(healthStore:configuration:device:)` with
//    `beginCollection(at:)`, `addSamples(_:)`, `endCollection(at:)` and
//    `finishWorkout()` is available on visionOS (it inherits iOS 12).
//    `HKWorkoutSession` and `HKLiveWorkoutBuilder` are
//    `API_UNAVAILABLE(visionos)`, so this never uses them, on any platform:
//    the energy is ours, from motion, not the system's.
//  - `addSamples` saves each sample to Health at once, and `discardWorkout`
//    leaves saved samples in place. Hence the ledger writes nothing until a
//    session has earned saving, and `discard` deletes what it wrote.
//  - tvOS has no HealthKit framework; there every call here reports
//    `.unavailable`. Native macOS has the framework and compiles all of
//    this, but `isHealthDataAvailable()` is false there (no Health store on a
//    Mac), so it reports `.unavailable` at run time too.
//
//  An app needs the HealthKit capability (`com.apple.developer.healthkit`)
//  and `NSHealthShareUsageDescription` / `NSHealthUpdateUsageDescription` in
//  its Info.plist; without the entitlement every request fails, which is
//  logged and reported, never a crash.
//

import DebugLog
import Foundation
#if canImport(HealthKit)
import HealthKit
#endif

/// Whether this app may write workouts and active energy to Health.
/// HealthKit reveals write access but never read access: a refused read just
/// looks like no data.
public enum RAVEWorkoutWriteAccess: String, Sendable, Equatable {
    case authorized
    case denied
    /// Not asked yet: call `requestAuthorization`.
    case notDetermined
    /// No Health store on this device (tvOS, a Mac).
    case unavailable
}

public enum RAVEWorkoutAuthorizationOutcome: Sendable, Equatable {
    /// The sheet was shown, or had been answered before. Check
    /// `writeAccess()` for the answer to writing.
    case requested
    case unavailable
    /// HealthKit refused the request itself (a missing entitlement, say).
    case failed(String)
}

/// The latest weigh-in, from any source.
public struct RAVEBodyMassReading: Sendable, Equatable {
    public var kilograms: Double
    public var date: Date

    public init(kilograms: Double, date: Date) {
        self.kilograms = kilograms
        self.date = date
    }
}

public struct RAVEHeartRateReading: Sendable, Equatable {
    public var date: Date
    public var beatsPerMinute: Double

    public init(date: Date, beatsPerMinute: Double) {
        self.date = date
        self.beatsPerMinute = beatsPerMinute
    }
}

/// What other sources (an Apple Watch, mostly) wrote during a session's time
/// range, to calibrate the motion estimate against. This app's own samples
/// are left out.
public struct RAVEWorkoutCalibrationReadback: Sendable, Equatable {
    public var heartRate: [RAVEHeartRateReading]
    public var activeEnergy: [RAVEEnergyInterval]
    /// The writers' names as Health shows them ("Ixion's Apple Watch").
    public var sources: [String]

    public init(heartRate: [RAVEHeartRateReading] = [], activeEnergy: [RAVEEnergyInterval] = [], sources: [String] = []) {
        self.heartRate = heartRate
        self.activeEnergy = activeEnergy
        self.sources = sources
    }

    public var averageHeartRate: Double? {
        heartRate.isEmpty ? nil : heartRate.reduce(0) { $0 + $1.beatsPerMinute } / Double(heartRate.count)
    }

    /// Other sources' energy inside the range. Their samples may straddle
    /// its edges; those are counted by the share of their time inside.
    public var kilocalories: Double { activeEnergy.reduce(0) { $0 + $1.kilocalories } }
}

/// What the recorder needs from Health, so tests can stand in for it.
protocol RAVEWorkoutBackend: Sendable {
    var isAvailable: Bool { get }
    func writeAccess() -> RAVEWorkoutWriteAccess
    func makeBuilder(configuration: RAVEWorkoutConfiguration) -> any RAVEWorkoutBuilding
    /// The workout saved earlier under this sync identifier, if any.
    func workoutID(syncIdentifier: String) async -> UUID?
    /// Deletes this app's samples by id. Best effort.
    func deleteSamples(_ ids: [UUID]) async throws
}

/// One `HKWorkoutBuilder`'s life.
protocol RAVEWorkoutBuilding: Sendable {
    func begin(at start: Date) async throws
    /// Saves the intervals as active-energy samples, returning their ids in order.
    func add(_ intervals: [RAVEEnergyInterval]) async throws -> [UUID]
    /// Associates samples already in Health (saved by an earlier builder)
    /// with this one. Returns how many were found.
    func reattach(_ ids: [UUID]) async throws -> Int
    func finish(at end: Date, metadata: RAVEWorkoutMetadata, syncIdentifier: String) async throws -> UUID?
    func discard()
}

enum RAVEWorkoutLog {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.illixion.ravehealthworkout"
    static let workout = DebugLogger(subsystem: subsystem, category: "workout")
}

enum RAVEWorkoutHealthError: Error, LocalizedError {
    case unavailable
    var errorDescription: String? { "Health data is not available on this device" }
}

/// Health as the recorder and the estimator use it. One per app is enough;
/// it holds a single `HKHealthStore`.
public struct RAVEWorkoutHealth: Sendable {
    #if canImport(HealthKit)
    let store: HKHealthStore
    #endif

    public init() {
        #if canImport(HealthKit)
        store = HKHealthStore()
        #endif
    }

    #if canImport(HealthKit)
    /// Shares an `HKHealthStore` the app already holds.
    public init(store: HKHealthStore) {
        self.store = store
    }
    #endif

    /// Whether this device has a Health store at all.
    public static var isAvailable: Bool {
        #if canImport(HealthKit)
        HKHealthStore.isHealthDataAvailable()
        #else
        false
        #endif
    }

    public var isAvailable: Bool { Self.isAvailable }

    // MARK: - Authorization

    /// Asks to write workouts and active energy, and to read body mass (the
    /// estimator's weight). With `includingCalibration`, also to read heart
    /// rate and active energy, for `calibration(from:to:)`. Health shows its
    /// sheet only for what it has not asked about before.
    public func requestAuthorization(includingCalibration: Bool = true) async -> RAVEWorkoutAuthorizationOutcome {
        #if canImport(HealthKit)
        guard isAvailable else { return .unavailable }
        let energy = HKQuantityType(.activeEnergyBurned)
        var read: Set<HKObjectType> = [HKQuantityType(.bodyMass)]
        if includingCalibration { read.formUnion([HKQuantityType(.heartRate), energy]) }
        do {
            try await store.requestAuthorization(toShare: [HKObjectType.workoutType(), energy], read: read)
            RAVEWorkoutLog.workout.info("Health authorization requested; write access \(writeAccess().rawValue, privacy: .public)")
            return .requested
        } catch {
            RAVEWorkoutLog.workout.error("Health authorization failed: \(error, privacy: .public)")
            return .failed(error.localizedDescription)
        }
        #else
        return .unavailable
        #endif
    }

    /// Writing needs both the workout type and active energy.
    public func writeAccess() -> RAVEWorkoutWriteAccess {
        #if canImport(HealthKit)
        guard isAvailable else { return .unavailable }
        let statuses = [store.authorizationStatus(for: HKObjectType.workoutType()),
                        store.authorizationStatus(for: HKQuantityType(.activeEnergyBurned))]
        if statuses.contains(.sharingDenied) { return .denied }
        if statuses.contains(.notDetermined) { return .notDetermined }
        return .authorized
        #else
        return .unavailable
        #endif
    }

    // MARK: - Reads

    /// The most recent body-mass sample from any source, for the estimator's
    /// weight. Nil when there is none, or reading was refused (Health does
    /// not say which).
    public func latestBodyMass() async -> RAVEBodyMassReading? {
        #if canImport(HealthKit)
        guard isAvailable else { return nil }
        do {
            let sample = try await HKSampleQueryDescriptor(
                predicates: [.quantitySample(type: HKQuantityType(.bodyMass))],
                sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)], limit: 1
            ).result(for: store).first
            guard let sample else {
                RAVEWorkoutLog.workout.info("No body mass in Health (none, or reading refused)")
                return nil
            }
            return RAVEBodyMassReading(kilograms: sample.quantity.doubleValue(for: .gramUnit(with: .kilo)),
                                       date: sample.endDate)
        } catch {
            RAVEWorkoutLog.workout.error("Body mass read failed: \(error, privacy: .public)")
            return nil
        }
        #else
        return nil
        #endif
    }

    /// Heart rate and active energy that other sources wrote between `start`
    /// and `end`. A read helper only: nothing here changes a saved workout.
    public func calibration(from start: Date, to end: Date) async -> RAVEWorkoutCalibrationReadback {
        #if canImport(HealthKit)
        guard isAvailable, end > start else { return RAVEWorkoutCalibrationReadback() }
        let own = HKSource.default().bundleIdentifier
        let range = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
        let bpm = HKUnit.count().unitDivided(by: .minute())
        var result = RAVEWorkoutCalibrationReadback()
        var sources = Set<String>()
        do {
            let beats = try await HKSampleQueryDescriptor(
                predicates: [.quantitySample(type: HKQuantityType(.heartRate), predicate: range)],
                sortDescriptors: [SortDescriptor(\.startDate)]
            ).result(for: store)
            for sample in beats where sample.sourceRevision.source.bundleIdentifier != own {
                result.heartRate.append(RAVEHeartRateReading(date: sample.startDate,
                                                             beatsPerMinute: sample.quantity.doubleValue(for: bpm)))
                sources.insert(sample.sourceRevision.source.name)
            }
            let energy = try await HKSampleQueryDescriptor(
                predicates: [.quantitySample(type: HKQuantityType(.activeEnergyBurned), predicate: range)],
                sortDescriptors: [SortDescriptor(\.startDate)]
            ).result(for: store)
            for sample in energy where sample.sourceRevision.source.bundleIdentifier != own {
                let whole = RAVEEnergyInterval(start: sample.startDate, end: sample.endDate,
                                               kilocalories: sample.quantity.doubleValue(for: .kilocalorie()))
                // An instantaneous sample has no duration to scale by; keep it whole.
                if let inside = whole.duration > 0 ? whole.clipped(from: start, to: end) : whole {
                    result.activeEnergy.append(inside)
                }
                sources.insert(sample.sourceRevision.source.name)
            }
        } catch {
            RAVEWorkoutLog.workout.error("Calibration read failed: \(error, privacy: .public)")
        }
        result.sources = sources.sorted()
        RAVEWorkoutLog.workout.info("Calibration read: \(result.heartRate.count, privacy: .public) heart rates, \(result.activeEnergy.count, privacy: .public) energy samples from \(result.sources.count, privacy: .public) sources")
        return result
        #else
        return RAVEWorkoutCalibrationReadback()
        #endif
    }
}

extension RAVEWorkoutHealth: RAVEWorkoutBackend {
    func makeBuilder(configuration: RAVEWorkoutConfiguration) -> any RAVEWorkoutBuilding {
        #if canImport(HealthKit)
        HealthKitWorkoutBuilder(store: store, configuration: configuration)
        #else
        UnavailableWorkoutBuilder()
        #endif
    }

    func workoutID(syncIdentifier: String) async -> UUID? {
        #if canImport(HealthKit)
        guard isAvailable else { return nil }
        let predicate = HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeySyncIdentifier,
                                                    allowedValues: [syncIdentifier])
        let found = try? await HKSampleQueryDescriptor(predicates: [.workout(predicate)], sortDescriptors: [], limit: 1)
            .result(for: store).first
        return found?.uuid
        #else
        return nil
        #endif
    }

    func deleteSamples(_ ids: [UUID]) async throws {
        #if canImport(HealthKit)
        guard !ids.isEmpty else { return }
        let samples = try await HealthKitWorkoutBuilder.samples(ids, in: store)
        guard !samples.isEmpty else { return }
        try await store.delete(samples)
        #else
        throw RAVEWorkoutHealthError.unavailable
        #endif
    }
}

#if canImport(HealthKit)

final class HealthKitWorkoutBuilder: RAVEWorkoutBuilding {
    private let store: HKHealthStore
    private let builder: HKWorkoutBuilder

    init(store: HKHealthStore, configuration: RAVEWorkoutConfiguration) {
        self.store = store
        let workout = HKWorkoutConfiguration()
        workout.activityType = HKWorkoutActivityType(rawValue: configuration.activityTypeRawValue) ?? .fitnessGaming
        workout.locationType = .indoor
        builder = HKWorkoutBuilder(healthStore: store, configuration: workout, device: .local())
    }

    func begin(at start: Date) async throws {
        try await builder.beginCollection(at: start)
    }

    func add(_ intervals: [RAVEEnergyInterval]) async throws -> [UUID] {
        guard !intervals.isEmpty else { return [] }
        let type = HKQuantityType(.activeEnergyBurned)
        let samples = intervals.map {
            HKQuantitySample(type: type, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: $0.kilocalories),
                             start: $0.start, end: $0.end, device: .local(), metadata: nil)
        }
        try await builder.addSamples(samples)
        return samples.map(\.uuid)
    }

    func reattach(_ ids: [UUID]) async throws -> Int {
        let samples = try await Self.samples(ids, in: store)
        if !samples.isEmpty { try await builder.addSamples(samples) }
        return samples.count
    }

    func finish(at end: Date, metadata: RAVEWorkoutMetadata, syncIdentifier: String) async throws -> UUID? {
        try await builder.endCollection(at: end)
        var values: [String: Any] = [
            HKMetadataKeyIndoorWorkout: true,
            HKMetadataKeySyncIdentifier: syncIdentifier,
            HKMetadataKeySyncVersion: 1,
        ]
        if let brand = metadata.brandName { values[HKMetadataKeyWorkoutBrandName] = brand }
        if let app = metadata.appName { values[RAVEWorkoutMetadata.appKey] = app }
        for (key, value) in metadata.extra where !key.hasPrefix("HK") { values[key] = value }
        try await builder.addMetadata(values)
        // Nil with no error: saved, but the device is locked so the workout
        // object can't be read back.
        return try await builder.finishWorkout()?.uuid
    }

    func discard() {
        builder.discardWorkout()
    }

    static func samples(_ ids: [UUID], in store: HKHealthStore) async throws -> [HKQuantitySample] {
        guard !ids.isEmpty else { return [] }
        let predicate = HKQuery.predicateForObjects(with: Set(ids))
        return try await HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: HKQuantityType(.activeEnergyBurned), predicate: predicate)],
            sortDescriptors: [SortDescriptor(\.startDate)]
        ).result(for: store)
    }
}

#else

struct UnavailableWorkoutBuilder: RAVEWorkoutBuilding {
    func begin(at start: Date) async throws { throw RAVEWorkoutHealthError.unavailable }
    func add(_ intervals: [RAVEEnergyInterval]) async throws -> [UUID] { throw RAVEWorkoutHealthError.unavailable }
    func reattach(_ ids: [UUID]) async throws -> Int { throw RAVEWorkoutHealthError.unavailable }
    func finish(at end: Date, metadata: RAVEWorkoutMetadata, syncIdentifier: String) async throws -> UUID? {
        throw RAVEWorkoutHealthError.unavailable
    }
    func discard() {}
}

#endif
