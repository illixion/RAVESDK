import Foundation
import Testing
@testable import RAVEHealthWorkout

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
private func interval(_ from: TimeInterval, _ to: TimeInterval, _ kcal: Double) -> RAVEEnergyInterval {
    RAVEEnergyInterval(start: at(from), end: at(to), kilocalories: kcal)
}

@Suite struct RAVEWorkoutLedgerTests {
    // MARK: Validation

    @Test func rejectsBadIntervals() {
        var state = RAVEWorkoutSessionState(start: t0)
        #expect(state.add(interval(10, 10, 1)) == .empty)
        #expect(state.add(interval(20, 10, 1)) == .empty)
        #expect(state.add(interval(0, 10, -1)) == .negativeEnergy)
        #expect(state.add(interval(0, 10, .nan)) == .notFinite)
        #expect(state.add(interval(0, 10, .infinity)) == .notFinite)
        // 10 kcal in 10 s is 60 kcal/min.
        #expect(state.add(interval(0, 10, 10)) == .implausibleRate)
        #expect(state.refusedCount == 6)
        #expect(state.totalKilocalories == 0)
        #expect(state.lastEnd == nil)
    }

    @Test func trimsWhatPrecedesTheStartOrTheLastInterval() {
        var state = RAVEWorkoutSessionState(start: t0)
        // Half of it before the start: half the energy is kept.
        #expect(state.add(interval(-10, 10, 2)) == .trimmed)
        #expect(state.totalKilocalories == 1)
        #expect(state.lastEnd == at(10))
        // Overlaps the last one by half.
        #expect(state.add(interval(5, 15, 2)) == .trimmed)
        #expect(abs(state.totalKilocalories - 2) < 1e-9)
        // Wholly under the last one: nothing left.
        #expect(state.add(interval(0, 12, 1)) == .empty)
        #expect(state.trimmedCount == 2)
        #expect(state.refusedCount == 1)
    }

    @Test func zeroEnergyIsAcceptedButCountsForNothing() {
        var state = RAVEWorkoutSessionState(start: t0)
        #expect(state.add(interval(0, 10, 0)) == .accepted)
        #expect(state.totalKilocalories == 0)
    }

    // MARK: Merging

    @Test func mergesIntoMinuteSamplesAndKeepsTheTotal() {
        var state = RAVEWorkoutSessionState(start: t0)
        // 150 one-second intervals of 0.1 kcal.
        for s in 0..<150 { state.add(interval(TimeInterval(s), TimeInterval(s + 1), 0.1)) }
        #expect(state.entries.count == 2)
        #expect(state.entries.map(\.interval.duration) == [60, 60])
        #expect(state.open?.duration == 30)
        #expect(abs(state.totalKilocalories - 15) < 1e-9)
        state.closeOpen()
        #expect(state.entries.count == 3)
        #expect(state.open == nil)
    }

    @Test func aGapStartsANewSample() {
        var state = RAVEWorkoutSessionState(start: t0)
        state.add(interval(0, 5, 0.5))
        state.add(interval(10, 15, 0.5))   // 5 s gap: merged
        state.add(interval(40, 45, 0.5))   // 25 s gap: new sample
        #expect(state.entries.count == 1)
        #expect(state.entries[0].interval == interval(0, 15, 1))
        #expect(state.open == interval(40, 45, 0.5))
    }

    @Test func aLongIntervalIsItsOwnSample() {
        var state = RAVEWorkoutSessionState(start: t0)
        state.add(interval(0, 10, 1))
        state.add(interval(10, 310, 20))
        #expect(state.entries == [RAVEWorkoutSampleEntry(interval: interval(0, 10, 1))])
        #expect(state.open == interval(10, 310, 20))
    }

    // MARK: Saving rules

    @Test func shortOrEmptySessionsAreDiscarded() {
        var state = RAVEWorkoutSessionState(start: t0)
        state.add(interval(0, 60, 5))
        #expect(state.discardReason(endingAt: at(119)) == .tooShort)
        #expect(state.discardReason(endingAt: at(120)) == nil)

        var quiet = RAVEWorkoutSessionState(start: t0)
        quiet.add(interval(0, 600, 0.5))
        #expect(quiet.discardReason(endingAt: at(600)) == .tooLittleEnergy)

        let custom = RAVEWorkoutConfiguration(minimumDuration: 30, minimumKilocalories: 0)
        var lenient = RAVEWorkoutSessionState(start: t0, configuration: custom)
        lenient.add(interval(0, 40, 0))
        #expect(lenient.discardReason(endingAt: at(40)) == nil)
    }

    @Test func nothingFlushesBeforeTheSessionIsCommitted() {
        let config = RAVEWorkoutConfiguration(minimumDuration: 120, minimumKilocalories: 1, flushInterval: 60)
        var state = RAVEWorkoutSessionState(start: t0, configuration: config)
        // Two full minutes of samples, but under the 120 s minimum until the second closes.
        state.add(interval(0, 60, 0.3))
        state.add(interval(60, 119, 0.3))
        state.add(interval(119, 121, 0.01))  // closes the second sample
        #expect(state.entries.count == 2)
        #expect(!state.isCommitted)            // 0.61 kcal
        #expect(state.flushableIndices().isEmpty)
        state.add(interval(121, 170, 1))
        #expect(state.isCommitted)
        #expect(state.flushableIndices() == [0, 1])

        // Once the first is saved, the 59 s left unsaved are under the 60 s flush interval.
        state.entries[0].savedID = UUID()
        #expect(state.flushableIndices().isEmpty)
    }

    @Test func zeroFlushIntervalKeepsEverythingUntilFinish() {
        var state = RAVEWorkoutSessionState(start: t0, configuration: .init(flushInterval: 0))
        for m in 0..<10 { state.add(interval(TimeInterval(m * 60), TimeInterval(m * 60 + 60), 5)) }
        #expect(state.isCommitted)
        #expect(state.flushableIndices().isEmpty)
    }

    @Test func sealTrimsUnsavedSamplesButNotSavedOnes() {
        var state = RAVEWorkoutSessionState(start: t0)
        state.add(interval(0, 60, 6))
        state.add(interval(60, 120, 6))
        state.add(interval(120, 180, 6))
        state.entries[0].savedID = UUID()
        #expect(state.effectiveEnd(for: at(30)) == at(60))   // never before a saved sample
        #expect(state.effectiveEnd(for: at(-5)) == at(60))
        #expect(state.effectiveEnd(for: at(150)) == at(150))
        state.seal(at: at(150))
        #expect(state.open == nil)
        #expect(state.entries.count == 3)
        #expect(state.entries[2].interval == interval(120, 150, 3))
        #expect(abs(state.totalKilocalories - 15) < 1e-9)
        #expect(state.lastEnd == at(150))

        var empty = RAVEWorkoutSessionState(start: t0)
        #expect(empty.effectiveEnd(for: at(-5)) == t0)
        empty.seal(at: t0)
        #expect(empty.entries.isEmpty)
    }

    // MARK: Codable

    @Test func stateRoundTrips() throws {
        var state = RAVEWorkoutSessionState(start: t0, configuration: .init(minimumDuration: 90, binDuration: 30))
        for s in stride(from: 0, to: 200, by: 7) { state.add(interval(TimeInterval(s), TimeInterval(s + 7), 0.4)) }
        state.add(interval(0, 1, -1))
        state.entries[0].savedID = UUID()
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(RAVEWorkoutSessionState.self, from: data)
        #expect(decoded == state)
        #expect(decoded.syncIdentifier == state.syncIdentifier)
        #expect(decoded.configuration.binDuration == 30)
        #expect(decoded.refusedCount == 1)
    }

    @Test func decodesTheStoredFieldNames() throws {
        // The persisted shape is a stored format; this pins its field names.
        let json = """
        {"version":1,"id":"6F1C1D52-6C8B-4C7E-9C1B-0C1B8C7E9C1B","start":0,
         "configuration":{"activityTypeRawValue":76,"minimumDuration":120,"minimumKilocalories":1,
           "binDuration":60,"mergeGap":10,"flushInterval":300,"maximumKilocaloriesPerMinute":30},
         "entries":[{"interval":{"start":0,"end":60,"kilocalories":4.5},
                     "savedID":"0B7E3F2A-1D4C-4E8B-9A6F-2C3D4E5F6A7B"}],
         "open":{"start":60,"end":90,"kilocalories":2},
         "lastEnd":90,"refusedCount":0,"trimmedCount":0}
        """
        let state = try JSONDecoder().decode(RAVEWorkoutSessionState.self, from: Data(json.utf8))
        #expect(state.entries.count == 1)
        #expect(state.totalKilocalories == 6.5)
        #expect(state.hasSavedSamples)
        #expect(state.configuration == .default)
    }
}
