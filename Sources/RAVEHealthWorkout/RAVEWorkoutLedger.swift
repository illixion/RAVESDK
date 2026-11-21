//
//  RAVEWorkoutLedger.swift
//  RAVEHealthWorkout
//
//  The pure half of the recorder: what an energy interval is, which ones are
//  accepted, how they become a few Health samples, when a session is worth
//  saving, and the Codable state an app persists to finish a session after a
//  relaunch. Foundation only, so every rule here is tested on the host and
//  builds on every platform, tvOS included, where HealthKit does not exist.
//
//  Why samples are binned: the estimator (RAVEEngine) reports energy as often
//  as it likes, a second or less. Health keeps every sample as its own row and
//  draws it in the workout's chart, so a two-hour session written as is would
//  be thousands of rows. Consecutive intervals merge into one sample of up to
//  `binDuration` (a minute by default, about what a Watch writes), which keeps
//  the total exact and the curve's shape at a minute's resolution.
//

import Foundation

/// Energy the wearer spent between two moments, as the estimator reports it.
public struct RAVEEnergyInterval: Codable, Sendable, Equatable {
    public var start: Date
    public var end: Date
    public var kilocalories: Double

    public init(start: Date, end: Date, kilocalories: Double) {
        self.start = start
        self.end = end
        self.kilocalories = kilocalories
    }

    public var duration: TimeInterval { end.timeIntervalSince(start) }

    /// The part of this interval inside `[from, to]`, its energy scaled by the
    /// share of time kept (the estimator's rate is taken as even across it).
    /// Nil when nothing of it is inside.
    func clipped(from: Date?, to: Date?) -> RAVEEnergyInterval? {
        let s = max(start, from ?? start)
        let e = min(end, to ?? end)
        guard e > s else { return nil }
        if s == start, e == end { return self }
        let share = e.timeIntervalSince(s) / duration
        return RAVEEnergyInterval(start: s, end: e, kilocalories: kilocalories * share)
    }
}

/// Why an interval was not taken, or what was done to it. Logged by case
/// name, never with its values.
public enum RAVEEnergyIntervalVerdict: String, Codable, Sendable, Equatable {
    case accepted
    /// Part of it lay before the session's start or under the last accepted
    /// interval; that part was cut off, its energy with it.
    case trimmed
    /// End not after start, or nothing left after trimming.
    case empty
    /// A NaN or infinite date or energy.
    case notFinite
    case negativeEnergy
    /// Faster than `maximumKilocaloriesPerMinute`: an estimator fault, not a
    /// workout. Kept out rather than capped, so a fault never reaches Health.
    case implausibleRate
    /// After the session ended, or with no session running.
    case notRecording
}

/// Why a finished session was not saved.
public enum RAVEWorkoutDiscardReason: String, Codable, Sendable, Equatable {
    /// Shorter than `minimumDuration`.
    case tooShort
    /// Less energy than `minimumKilocalories`.
    case tooLittleEnergy
}

/// One Health sample in waiting, and its id once it is in Health.
public struct RAVEWorkoutSampleEntry: Codable, Sendable, Equatable {
    public var interval: RAVEEnergyInterval
    /// The `HKQuantitySample`'s UUID once it was added to the builder (which
    /// saves it to Health at once). Nil while it is only in this ledger.
    public var savedID: UUID?

    public init(interval: RAVEEnergyInterval, savedID: UUID? = nil) {
        self.interval = interval
        self.savedID = savedID
    }
}

/// The recorder's rules. Codable so they travel inside the session state: a
/// session recovered after a relaunch is judged by the rules it began under.
public struct RAVEWorkoutConfiguration: Codable, Sendable, Equatable {
    /// `HKWorkoutActivityType.rawValue`; `fitnessGaming` (76) by default, as
    /// Oculus Move saved. A raw value so the pure half needs no HealthKit.
    public var activityTypeRawValue: UInt
    /// A session shorter than this is discarded, not saved. Two minutes:
    /// opening a game and backing out is not a workout.
    public var minimumDuration: TimeInterval
    /// A session with less energy than this is discarded (a seated session
    /// the estimator scored at almost nothing).
    public var minimumKilocalories: Double
    /// The longest Health sample the intervals merge into.
    public var binDuration: TimeInterval
    /// Two intervals further apart than this start a new sample, so a pause
    /// shows as a gap in the chart instead of being smeared across it.
    public var mergeGap: TimeInterval
    /// Once a session is worth saving, buffered samples are added to Health
    /// whenever they cover this much time. Zero keeps everything until
    /// `finish`.
    public var flushInterval: TimeInterval
    /// Intervals faster than this are refused. 30 kcal/min is well above an
    /// elite runner's (about 20).
    public var maximumKilocaloriesPerMinute: Double

    public init(activityTypeRawValue: UInt = 76, minimumDuration: TimeInterval = 120,
                minimumKilocalories: Double = 1, binDuration: TimeInterval = 60, mergeGap: TimeInterval = 10,
                flushInterval: TimeInterval = 300, maximumKilocaloriesPerMinute: Double = 30) {
        self.activityTypeRawValue = activityTypeRawValue
        self.minimumDuration = minimumDuration
        self.minimumKilocalories = minimumKilocalories
        self.binDuration = binDuration
        self.mergeGap = mergeGap
        self.flushInterval = flushInterval
        self.maximumKilocaloriesPerMinute = maximumKilocaloriesPerMinute
    }

    public static let `default` = RAVEWorkoutConfiguration()
}

/// A session in progress, everything needed to finish it in another process.
/// Persist it whenever the recorder reports a change (`onStateChange`), and
/// hand it to `RAVEWorkoutRecorder.resume(from:)` after a relaunch.
///
/// The field names are a stored format: rename none, add only optionals or
/// defaulted fields.
public struct RAVEWorkoutSessionState: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version: Int
    /// The session's own id. Also the workout's `HKMetadataKeySyncIdentifier`
    /// (`rave.workout.<id>`), so a finish repeated after a crash finds the
    /// workout it already saved instead of saving a second one.
    public let id: UUID
    public let start: Date
    public var configuration: RAVEWorkoutConfiguration
    /// Closed samples, oldest first.
    public var entries: [RAVEWorkoutSampleEntry]
    /// The sample still taking intervals.
    public var open: RAVEEnergyInterval?
    /// The end of the last accepted interval: nothing may start before it.
    public var lastEnd: Date?
    /// How many intervals were refused or trimmed, for the debug status.
    public var refusedCount: Int
    public var trimmedCount: Int

    public init(id: UUID = UUID(), start: Date, configuration: RAVEWorkoutConfiguration = .default) {
        version = Self.currentVersion
        self.id = id
        self.start = start
        self.configuration = configuration
        entries = []
        open = nil
        lastEnd = nil
        refusedCount = 0
        trimmedCount = 0
    }

    public var syncIdentifier: String { "rave.workout.\(id.uuidString)" }

    public var totalKilocalories: Double {
        entries.reduce(open?.kilocalories ?? 0) { $0 + $1.interval.kilocalories }
    }

    /// How long the session has run, as far as its energy goes.
    public var recordedDuration: TimeInterval { (lastEnd ?? start).timeIntervalSince(start) }

    /// Whether anything is in Health already (samples are saved as they are
    /// added to the builder).
    public var hasSavedSamples: Bool { entries.contains { $0.savedID != nil } }

    // MARK: - Taking intervals

    /// Validates `interval`, trims it to what may be recorded and merges it
    /// into the open sample, closing that one when it is full or the gap is
    /// too wide.
    @discardableResult
    public mutating func add(_ interval: RAVEEnergyInterval) -> RAVEEnergyIntervalVerdict {
        let verdict = Self.admit(interval, after: lastEnd ?? start, configuration: configuration)
        switch verdict {
        case .rejected(let reason):
            refusedCount += 1
            return reason
        case .admitted(let kept, let trimmed):
            if trimmed { trimmedCount += 1 }
            merge(kept)
            lastEnd = kept.end
            return trimmed ? .trimmed : .accepted
        }
    }

    enum Admission: Equatable {
        case admitted(RAVEEnergyInterval, trimmed: Bool)
        case rejected(RAVEEnergyIntervalVerdict)
    }

    /// The validation rules, apart from any state: `floor` is the session's
    /// start or the last accepted end.
    static func admit(_ interval: RAVEEnergyInterval, after floor: Date,
                      configuration: RAVEWorkoutConfiguration) -> Admission {
        let s = interval.start.timeIntervalSinceReferenceDate
        let e = interval.end.timeIntervalSinceReferenceDate
        guard s.isFinite, e.isFinite, interval.kilocalories.isFinite else { return .rejected(.notFinite) }
        guard interval.kilocalories >= 0 else { return .rejected(.negativeEnergy) }
        guard interval.end > interval.start else { return .rejected(.empty) }
        // The rate is judged on the interval as reported: trimming scales
        // energy and time together, so it cannot change the verdict.
        let perMinute = interval.kilocalories / (interval.duration / 60)
        guard perMinute <= configuration.maximumKilocaloriesPerMinute else { return .rejected(.implausibleRate) }
        guard let kept = interval.clipped(from: floor, to: nil) else { return .rejected(.empty) }
        return .admitted(kept, trimmed: kept != interval)
    }

    private mutating func merge(_ interval: RAVEEnergyInterval) {
        if var current = open {
            let gap = interval.start.timeIntervalSince(current.end)
            let span = interval.end.timeIntervalSince(current.start)
            if gap <= configuration.mergeGap, span <= configuration.binDuration {
                current.end = interval.end
                current.kilocalories += interval.kilocalories
                open = current
                return
            }
            entries.append(RAVEWorkoutSampleEntry(interval: current))
        }
        open = interval
    }

    /// Moves the open sample into `entries`.
    public mutating func closeOpen() {
        if let open { entries.append(RAVEWorkoutSampleEntry(interval: open)) }
        open = nil
    }

    // MARK: - Saving rules

    /// Whether the session, ended at `end`, would be discarded, and why.
    /// Duration counts from the start to `end`, not to the last energy: a
    /// quiet stretch at the end is still time played.
    public func discardReason(endingAt end: Date) -> RAVEWorkoutDiscardReason? {
        if end.timeIntervalSince(start) < configuration.minimumDuration { return .tooShort }
        if totalKilocalories < configuration.minimumKilocalories { return .tooLittleEnergy }
        return nil
    }

    /// Whether the session has already earned saving: long enough and with
    /// enough energy that a finish now would keep it. Before that nothing is
    /// written to Health, so a session that ends early leaves no trace there.
    public var isCommitted: Bool { discardReason(endingAt: lastEnd ?? start) == nil }

    /// Indices of closed samples to add to Health now: none before the
    /// session is committed, then all unsaved ones once they cover
    /// `flushInterval`.
    public func flushableIndices() -> [Int] {
        guard configuration.flushInterval > 0, isCommitted else { return [] }
        let unsaved = entries.indices.filter { entries[$0].savedID == nil }
        let covered = unsaved.reduce(0.0) { $0 + entries[$1].interval.duration }
        return covered >= configuration.flushInterval ? unsaved : []
    }

    /// The workout's end for a finish asked for at `requested`: never before a
    /// sample already in Health (HealthKit refuses a workout that ends before
    /// its samples) nor before the start.
    public func effectiveEnd(for requested: Date) -> Date {
        let savedEnd = entries.filter { $0.savedID != nil }.map(\.interval.end).max()
        return max(requested, savedEnd ?? requested, start)
    }

    /// Closes the open sample and trims unsaved samples to end by `end`
    /// (energy scaled with the time kept). Call with `effectiveEnd(for:)`.
    public mutating func seal(at end: Date) {
        closeOpen()
        entries = entries.compactMap { entry in
            guard entry.savedID == nil else { return entry }
            return entry.interval.clipped(from: nil, to: end).map { RAVEWorkoutSampleEntry(interval: $0) }
        }
        if let lastEnd, lastEnd > end { self.lastEnd = end }
    }
}

/// Values a caller adds to the saved workout.
public struct RAVEWorkoutMetadata: Sendable, Equatable {
    /// What was played: "Beat Saber". Saved as `HKMetadataKeyWorkoutBrandName`,
    /// which Fitness shows under the workout's name.
    public var brandName: String?
    /// The app that recorded it, saved under `RAVEWorkoutApp`. Health already
    /// shows the app as the source; this survives a renamed bundle.
    public var appName: String?
    /// Further string values under the app's own keys. Keys must not start
    /// with "HK", which HealthKit reserves.
    public var extra: [String: String]

    public init(brandName: String? = nil, appName: String? = nil, extra: [String: String] = [:]) {
        self.brandName = brandName
        self.appName = appName
        self.extra = extra
    }

    public static let appKey = "RAVEWorkoutApp"
}
