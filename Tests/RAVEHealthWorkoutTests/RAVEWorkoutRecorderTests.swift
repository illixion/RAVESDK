import Foundation
import Testing
@testable import RAVEHealthWorkout

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

/// Health as a dictionary: samples by id, workouts by sync identifier.
final class FakeHealth: RAVEWorkoutBackend, @unchecked Sendable {
    private let lock = NSLock()
    var access: RAVEWorkoutWriteAccess = .authorized
    var available = true
    var failFinish = false
    private(set) var samples: [UUID: RAVEEnergyInterval] = [:]
    private(set) var workouts: [String: (id: UUID, samples: [UUID], end: Date, metadata: RAVEWorkoutMetadata)] = [:]
    private(set) var buildersMade = 0
    private(set) var discards = 0

    var isAvailable: Bool { available }
    func writeAccess() -> RAVEWorkoutWriteAccess { access }

    func makeBuilder(configuration: RAVEWorkoutConfiguration) -> any RAVEWorkoutBuilding {
        lock.withLock { buildersMade += 1 }
        return FakeBuilder(health: self)
    }

    func workoutID(syncIdentifier: String) async -> UUID? { lock.withLock { workouts[syncIdentifier]?.id } }

    func deleteSamples(_ ids: [UUID]) async throws {
        lock.withLock { for id in ids { samples[id] = nil } }
    }

    func store(_ intervals: [RAVEEnergyInterval]) -> [UUID] {
        lock.withLock {
            intervals.map { interval in
                let id = UUID()
                samples[id] = interval
                return id
            }
        }
    }

    func has(_ ids: [UUID]) -> Int { lock.withLock { ids.filter { samples[$0] != nil }.count } }

    func save(_ sync: String, samples ids: [UUID], end: Date, metadata: RAVEWorkoutMetadata) throws -> UUID {
        try lock.withLock {
            if failFinish { throw CocoaError(.fileWriteUnknown) }
            let id = UUID()
            workouts[sync] = (id, ids, end, metadata)
            return id
        }
    }

    func noteDiscard() { lock.withLock { discards += 1 } }

    var totalStored: Double { lock.withLock { samples.values.reduce(0) { $0 + $1.kilocalories } } }
}

final class FakeBuilder: RAVEWorkoutBuilding, @unchecked Sendable {
    let health: FakeHealth
    private let lock = NSLock()
    private var begun = false
    private var ids: [UUID] = []

    init(health: FakeHealth) { self.health = health }

    func begin(at start: Date) async throws { lock.withLock { begun = true } }

    func add(_ intervals: [RAVEEnergyInterval]) async throws -> [UUID] {
        precondition(lock.withLock { begun })
        let new = health.store(intervals)
        lock.withLock { ids += new }
        return new
    }

    func reattach(_ ids: [UUID]) async throws -> Int {
        let found = health.has(ids)
        lock.withLock { self.ids += ids }
        return found
    }

    func finish(at end: Date, metadata: RAVEWorkoutMetadata, syncIdentifier: String) async throws -> UUID? {
        try health.save(syncIdentifier, samples: lock.withLock { ids }, end: end, metadata: metadata)
    }

    func discard() { health.noteDiscard() }
}

/// Collects what `onStateChange` reported.
final class StateSink: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [RAVEWorkoutSessionState?] = []
    func record(_ state: RAVEWorkoutSessionState?) { lock.withLock { states.append(state) } }
    var last: RAVEWorkoutSessionState?? { lock.withLock { states.last } }
}

@Suite struct RAVEWorkoutRecorderTests {
    let health = FakeHealth()
    let sink = StateSink()

    func recorder(_ config: RAVEWorkoutConfiguration = .default) -> RAVEWorkoutRecorder {
        let sink = sink
        return RAVEWorkoutRecorder(backend: health, configuration: config, onStateChange: { sink.record($0) })
    }

    /// One interval a second at `rate` kcal/min for `seconds`.
    func play(_ recorder: RAVEWorkoutRecorder, from: Int = 0, seconds: Int, rate: Double = 6) async {
        for s in from..<(from + seconds) {
            await recorder.addEnergy(start: at(TimeInterval(s)), end: at(TimeInterval(s + 1)), kilocalories: rate / 60)
        }
    }

    @Test func savesAWorkoutWithItsEnergy() async throws {
        let recorder = recorder(.init(flushInterval: 0))
        #expect(await recorder.start(at: t0))
        #expect(await !recorder.start(at: t0))
        await play(recorder, seconds: 300)
        #expect(health.samples.isEmpty)   // flushInterval 0: nothing until finish
        let result = await recorder.finish(at: at(300), metadata: .init(brandName: "Beat Saber", appName: "Longwave"))
        let id = try #require(result.workoutID)
        #expect(health.samples.count == 5)
        #expect(abs(health.totalStored - 30) < 1e-6)
        let saved = try #require(health.workouts.values.first)
        #expect(saved.id == id)
        #expect(saved.end == at(300))
        #expect(saved.samples.count == 5)
        #expect(saved.metadata.brandName == "Beat Saber")
        #expect(await !recorder.isRecording)
        #expect(sink.last == .some(nil))
    }

    @Test func flushesOnlyOnceCommitted() async throws {
        let recorder = recorder(.init(minimumDuration: 120, flushInterval: 120))
        await recorder.start(at: t0)
        await play(recorder, seconds: 100)
        await recorder.settle()
        #expect(health.samples.isEmpty)
        await play(recorder, from: 100, seconds: 200)
        await recorder.settle()
        // Committed past 120 s; four closed minutes are in Health by now.
        #expect(health.samples.count >= 2)
        let state = try #require(await recorder.state)
        #expect(state.hasSavedSamples)
        let result = await recorder.finish(at: at(300))
        #expect(result.workoutID != nil)
        #expect(abs(health.totalStored - 30) < 1e-6)
        #expect(health.workouts.values.first?.samples.count == 5)
    }

    @Test func discardsAShortSessionAndWritesNothing() async {
        let recorder = recorder()
        await recorder.start(at: t0)
        await play(recorder, seconds: 90)
        #expect(await recorder.finish(at: at(90)) == .discarded(.tooShort))
        #expect(health.samples.isEmpty)
        #expect(health.workouts.isEmpty)
        #expect(await recorder.finish(at: at(90)) == .notSaved(.notRecording))
    }

    @Test func discardsANearlyEmptySession() async {
        let recorder = recorder()
        await recorder.start(at: t0)
        await play(recorder, seconds: 600, rate: 0.05)
        #expect(await recorder.finish(at: at(600)) == .discarded(.tooLittleEnergy))
        #expect(health.workouts.isEmpty)
    }

    @Test func discardDeletesFlushedSamples() async throws {
        let recorder = recorder(.init(flushInterval: 60))
        await recorder.start(at: t0)
        await play(recorder, seconds: 400)
        await recorder.settle()
        #expect(!health.samples.isEmpty)
        await recorder.discard()
        #expect(health.samples.isEmpty)
        #expect(health.workouts.isEmpty)
        #expect(await !recorder.isRecording)
    }

    @Test func deniedWriteIsANoOp() async {
        health.access = .denied
        let recorder = recorder(.init(flushInterval: 60))
        await recorder.start(at: t0)
        await play(recorder, seconds: 400)
        #expect(await recorder.finish(at: at(400)) == .notSaved(.denied))
        #expect(health.samples.isEmpty)
        #expect(await !recorder.isRecording)
    }

    @Test func undeterminedAccessKeepsTheSessionForARetry() async {
        health.access = .notDetermined
        let recorder = recorder()
        await recorder.start(at: t0)
        await play(recorder, seconds: 200)
        #expect(await recorder.finish(at: at(200)) == .notSaved(.notDetermined))
        #expect(await recorder.isRecording)
        health.access = .authorized
        #expect(await recorder.finish(at: at(200)).workoutID != nil)
    }

    @Test func unavailableHealthIsANoOp() async {
        health.available = false
        let recorder = recorder()
        await recorder.start(at: t0)
        await play(recorder, seconds: 200)
        #expect(await recorder.finish(at: at(200)) == .notSaved(.unavailable))
        #expect(await !recorder.isRecording)
    }

    @Test func aFailedSaveKeepsTheSession() async {
        health.failFinish = true
        let recorder = recorder()
        await recorder.start(at: t0)
        await play(recorder, seconds: 200)
        guard case .failed = await recorder.finish(at: at(200)) else {
            Issue.record("expected a failure")
            return
        }
        #expect(await recorder.isRecording)
        health.failFinish = false
        #expect(await recorder.finish(at: at(200)).workoutID != nil)
        // The retry attached the samples the first attempt saved, without saving them twice.
        #expect(abs(health.totalStored - 20) < 1e-6)
        #expect(health.workouts.values.first?.samples.count == 4)
    }

    @Test func resumesAfterARelaunch() async throws {
        let first = recorder(.init(flushInterval: 60))
        await first.start(at: t0)
        await play(first, seconds: 400)
        await first.settle()
        let persisted = try JSONEncoder().encode(try #require(sink.last ?? nil))
        let flushed = health.samples.count
        #expect(flushed > 0)

        // A new process: the old recorder and its builder are gone.
        let state = try JSONDecoder().decode(RAVEWorkoutSessionState.self, from: persisted)
        let second = recorder()
        #expect(await second.resume(from: state))
        await play(second, from: 400, seconds: 200)
        let result = await second.finish(at: at(600), metadata: .init(brandName: "Half-Life: Alyx"))
        #expect(result.workoutID != nil)
        #expect(abs(health.totalStored - 60) < 1e-6)
        #expect(health.workouts.values.first?.samples.count == 10)
        #expect(health.workouts.count == 1)
    }

    @Test func aRepeatedFinishFindsTheSavedWorkout() async throws {
        let recorder = recorder()
        await recorder.start(at: t0)
        await play(recorder, seconds: 200)
        let state = try #require(await recorder.state)
        let first = await recorder.finish(at: at(200))
        // The app crashed before it cleared its persisted copy, and resumes it.
        let again = self.recorder()
        await again.resume(from: state)
        let second = await again.finish(at: at(200))
        #expect(first.workoutID != nil)
        #expect(second.workoutID == first.workoutID)
        #expect(health.workouts.count == 1)
    }

    @Test func refusesEnergyWithoutASession() async {
        let recorder = recorder()
        #expect(await recorder.addEnergy(start: t0, end: at(1), kilocalories: 0.1) == .notRecording)
    }
}
