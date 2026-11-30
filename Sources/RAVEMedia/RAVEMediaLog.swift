/*
 RAVEMedia - logging.

 The depth pipeline now lives in Vergence, which logs through its own
 `VergenceLog` (os.Logger when nothing else is attached). `routeVergenceLogs()`
 attaches `DebugLogger` (the DebugLog facility) instead, so Vergence's lines reach
 every sink on its hub: the unified log, and in an app that links DebugTrace the
 in-app console and debug traces like everything else. Each message arrives as
 segments with their privacy and is rebuilt as a `DebugLogMessage`, never as
 finished text, so the hub applies its privacy rules value by value.

 **The subsystem stays `Bundle.main.bundleIdentifier`**, so these lines sort
 with the host app's in Console.app and in traces.
 */

import DebugLog
import Foundation
import os
import VergenceApple

public enum RAVEMediaLog {
    private static let subsystem = VergenceLog.subsystem

    // Vergence emits from real-time queues with a small stack. Keep both log
    // formatting and per-event work submission off that stack. In particular,
    // DispatchQueue.async itself exhausted the stereo-pump stack in a field
    // crash, so the producer only appends to this preallocated bounded ring and
    // signals a source that was set up before playback.
    private static let routingQueue = DispatchQueue(label: "com.rave.media-log-routing")
    private static let routingThreadKey = "RAVEMediaLog.isRoutingVergenceEvent"

    private final class RoutedEventQueue: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [VergenceLogEvent?]
        private var readIndex = 0
        private var writeIndex = 0
        private var count = 0

        init(capacity: Int) {
            storage = Array(repeating: nil, count: capacity)
        }

        func enqueue(_ event: VergenceLogEvent) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard count < storage.count else { return false }
            storage[writeIndex] = event
            writeIndex = (writeIndex + 1) % storage.count
            count += 1
            return true
        }

        func dequeue() -> VergenceLogEvent? {
            lock.lock()
            defer { lock.unlock() }
            guard count > 0 else { return nil }
            let event = storage[readIndex]
            storage[readIndex] = nil
            readIndex = (readIndex + 1) % storage.count
            count -= 1
            return event
        }
    }

    /// The live player: engage decisions, playback fit.
    public static let pipeline = DebugLogger(subsystem: subsystem, category: "Pseudo3D")

    /// Depth for still pictures: the shared estimator's model loads, releases
    /// and timings.
    public static let stills = DebugLogger(subsystem: subsystem, category: "StillDepth")
    /// VR video and photos on the sphere (`RAVEVRSphere`).
    public static let vr = DebugLogger(subsystem: subsystem, category: "VR")
    /// HDR frame conversion and presentation.
    public static let hdr = DebugLogger(subsystem: subsystem, category: "HDR")

    /// Which spatial-audio experience each player gets, and what said so.
    public static let spatialAudio = DebugLogger(subsystem: subsystem, category: "SpatialAudio")
    /// The audio equalizer: taps, and the stream path (`EQStreamPlayback`).
    public static let audioEQ = DebugLogger(subsystem: subsystem, category: "AudioEQ")

    /// Per-stage intervals for the fake-3D pipeline (inference, stabilize, warp,
    /// transfer) — view in Instruments' os_signpost track to see where a pump
    /// tick or a depth-conversion frame spends its time.
    public static var signposter: OSSignposter { VergenceLog.signposter }

    /// Sends Vergence's log lines through DebugLog. Idempotent; the stereo
    /// engine calls it, and hosts that convert without playing call it at launch.
    public static func routeVergenceLogs() {
        _ = routing
    }

    private static let routing: Void = {
        let loggers = [
            VergenceLog.cache.category: DebugLogger(subsystem: subsystem, category: VergenceLog.cache.category),
            VergenceLog.pipeline.category: pipeline,
        ]
        let events = RoutedEventQueue(capacity: 64)
        let wakeSource = DispatchSource.makeUserDataAddSource(queue: routingQueue)
        wakeSource.setEventHandler {
            let threadDictionary = Thread.current.threadDictionary
            guard threadDictionary[routingThreadKey] == nil else { return }
            threadDictionary[routingThreadKey] = true
            defer { threadDictionary.removeObject(forKey: routingThreadKey) }

            while let event = events.dequeue() {
                let logger = loggers[event.category] ?? DebugLogger(subsystem: subsystem, category: event.category)
                let message = debugMessage(event.message)
                switch event.level {
                case .debug: logger.debug(message)
                case .info: logger.info(message)
                case .notice: logger.notice(message)
                case .error: logger.error(message)
                case .fault: logger.fault(message)
                }
            }
        }
        wakeSource.resume()

        VergenceLog.sink = { event in
            // If DebugLogger feeds back into VergenceLog on the routing queue,
            // drop the nested event instead of recursing.
            guard Thread.current.threadDictionary[routingThreadKey] == nil else { return }
            guard events.enqueue(event) else { return }
            wakeSource.add(data: 1)
        }
    }()

    /// The same message as a `DebugLogMessage`, value by value with its privacy.
    static func debugMessage(_ message: VergenceLogMessage) -> DebugLogMessage {
        var out: DebugLogMessage = ""
        for segment in message.segments {
            switch segment {
            case .text(let text):
                out = "\(out)\(text, privacy: .public)"
            case .value(let value, let privacy):
                let mask: DebugLogPrivacy.Mask = privacy.mask == .hash ? .hash : .none
                switch privacy.level {
                case .public: out = "\(out)\(value, privacy: .public)"
                case .sensitive: out = "\(out)\(value, privacy: .sensitive(mask: mask))"
                case .private, .auto: out = "\(out)\(value, privacy: .private(mask: mask))"
                }
            }
        }
        return out
    }
}
