/*
 RAVEMedia - warm speech separators, shared by every Stable Audio path.

 Loading the DeepFilterNet3 model and running its first prediction (when the
 Neural Engine compiles it) takes from a fraction of a second to half a
 minute: the first Stable segment after an install took 28.6 s on a Vision
 Pro (2026-12-16), while the next ones took ~0.1 s each. Each remux segment
 and each EQ stream after a seek used to make its own separator, so every
 video, every seek and every retried request paid that again, six at once
 when AVPlayer re-asked for a slow segment.

 `checkOut` hands out an idle separator, or makes one: one at a time, so
 the second caller waits for the first load and then gets a warm one rather
 than compiling the model alongside it. `prewarm` does that ahead of need,
 on a background queue. `isLoading` says when a load is under way, for a
 "loading the speech model" badge.
 */

import Foundation
import os

public nonisolated final class SpeechSeparatorPool: @unchecked Sendable {
    public static let shared = SpeechSeparatorPool()

    init() {}

    /// Idle separators kept per model; more are made while they're all out.
    private static let keep = 4

    private struct State {
        var idle: [URL: [SpeechSeparator]] = [:]
        /// Checked out and not yet back.
        var out: [URL: Int] = [:]
        var loads = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Held while a model loads, so loads don't run side by side.
    private let loading = NSLock()
    private let observers = OSAllocatedUnfairLock(initialState: [UUID: @Sendable (Bool) -> Void]())

    /// A model is loading (and compiling for the Neural Engine) right now.
    public var isLoading: Bool { state.withLock { $0.loads > 0 } }

    /// Calls `handler` (on any thread) whenever `isLoading` changes; keep the token to stop.
    public func observeLoading(_ handler: @escaping @Sendable (Bool) -> Void) -> UUID {
        let id = UUID()
        observers.withLock { $0[id] = handler }
        return id
    }

    public func stopObserving(_ id: UUID) {
        observers.withLock { $0[id] = nil }
    }

    /// An idle separator for `modelURL`, or a new one (blocks while a model loads).
    /// Give it back with `checkIn` when done.
    public func checkOut(_ modelURL: URL) throws -> SpeechSeparator {
        if let idle = takeIdle(modelURL) { return idle }
        loading.lock()
        defer { loading.unlock() }
        // Someone else's load (a prewarm) may have just put one back.
        if let idle = takeIdle(modelURL) { return idle }
        setLoads(+1)
        defer { setLoads(-1) }
        let separator = try SpeechSeparator(compiledModelURL: modelURL)
        try separator.warmUp()
        state.withLock { $0.out[modelURL, default: 0] += 1 }
        return separator
    }

    public func checkIn(_ separator: SpeechSeparator, modelURL: URL) {
        state.withLock { state in
            state.out[modelURL] = max(0, (state.out[modelURL] ?? 0) - 1)
            var list = state.idle[modelURL] ?? []
            guard list.count < Self.keep else { return }
            list.append(separator)
            state.idle[modelURL] = list
        }
    }

    /// Loads one separator in the background if there is none for `modelURL` yet (idle or in
    /// use), so the first `checkOut` is quick. Cheap to call often.
    public func prewarm(_ modelURL: URL) {
        guard !hasAny(modelURL) else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            guard !hasAny(modelURL), let separator = try? checkOut(modelURL) else { return }
            checkIn(separator, modelURL: modelURL)
        }
    }

    /// Lets go of every idle separator (memory pressure, or the model was removed).
    public func drain() {
        state.withLock { $0.idle.removeAll() }
    }

    private func takeIdle(_ modelURL: URL) -> SpeechSeparator? {
        state.withLock { state in
            guard let separator = state.idle[modelURL]?.popLast() else { return nil }
            state.out[modelURL, default: 0] += 1
            return separator
        }
    }

    private func hasAny(_ modelURL: URL) -> Bool {
        state.withLock { !($0.idle[modelURL] ?? []).isEmpty || ($0.out[modelURL] ?? 0) > 0 || $0.loads > 0 }
    }

    private func setLoads(_ delta: Int) {
        let (was, now) = state.withLock { state -> (Bool, Bool) in
            let was = state.loads > 0
            state.loads += delta
            return (was, state.loads > 0)
        }
        guard was != now else { return }
        for handler in observers.withLock({ Array($0.values) }) { handler(now) }
    }
}

extension SpeechSeparator {
    /// One second of silence through the model, so its first real prediction isn't the one
    /// that compiles it for the Neural Engine.
    func warmUp() throws {
        var silence = [[Float]](repeating: [Float](repeating: 0, count: Int(Self.sampleRate)), count: 1)
        try processPlanar(&silence)
    }
}
