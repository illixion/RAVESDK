import DebugLog
import Foundation
#if canImport(WatchConnectivity)
import WatchConnectivity
#endif

/// Shared WatchConnectivity session wrapper for iOS and watchOS apps.
///
/// Handles activation, application-context merging (for configuration and
/// Now Playing snapshots), reachability tracking, and live command messaging
/// between a paired iPhone and Apple Watch. On platforms without
/// `WatchConnectivity` (visionOS, tvOS, macOS), it compiles as a no-op stub so
/// multiplatform apps can import `RAVEWatch` without `#if os(iOS)` guards.
public final class RAVEWatchSession: NSObject, @unchecked Sendable {
    public static let shared = RAVEWatchSession()

    private static let logger = DebugLogger(subsystem: "com.illixion.ravesdk", category: "RAVEWatch")

    /// Called on the main actor whenever a new application context arrives
    /// (and once with the cached context on `start()` and activation).
    public var onContextReceived: (@MainActor @Sendable ([String: Any]) -> Void)?

    /// Called on the main actor when reachability changes.
    public var onReachabilityChanged: (@MainActor @Sendable (Bool) -> Void)?

    /// Called on the main actor when the counterpart sends a live message.
    /// Return a reply dictionary (e.g. `["ok": true]`).
    public var onMessage: (@MainActor @Sendable ([String: Any]) async -> [String: Any])?

    private var hasStarted = false

    public override init() {
        super.init()
    }

    public var isSupported: Bool {
        #if canImport(WatchConnectivity)
        WCSession.isSupported()
        #else
        false
        #endif
    }

    public var isReachable: Bool {
        #if canImport(WatchConnectivity)
        WCSession.isSupported() && WCSession.default.isReachable
        #else
        false
        #endif
    }

    public func start() {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return }
        if !hasStarted {
            hasStarted = true
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
        deliverContext(WCSession.default.receivedApplicationContext)
        #endif
    }

    /// Reads the current outgoing `applicationContext`, applies `mutate`, and
    /// pushes the merged dictionary to the counterpart.
    public func updateContext(_ mutate: (inout [String: Any]) -> Void) {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return }
        var context = WCSession.default.applicationContext
        mutate(&context)
        do {
            try WCSession.default.updateApplicationContext(context)
        } catch {
            Self.logger.error("updateApplicationContext failed: \(error.localizedDescription)")
        }
        #endif
    }

    /// Sends a best-effort live command (`["cmd": cmd]` merged with `extra`).
    /// Silently drops if the counterpart is not reachable.
    public func sendCommand(_ cmd: String, _ extra: [String: Any] = [:]) {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported(),
              WCSession.default.activationState == .activated,
              WCSession.default.isReachable else { return }
        var message = extra
        message["cmd"] = cmd
        WCSession.default.sendMessage(message, replyHandler: nil) { error in
            Self.logger.error("sendCommand '\(cmd, privacy: .public)' failed: \(error.localizedDescription)")
        }
        #endif
    }

    private struct SendableBox<T>: @unchecked Sendable {
        let value: T
    }

    /// Sends a live command and awaits the counterpart's reply dictionary.
    public func sendCommandAwaitingReply(_ cmd: String, _ extra: [String: Any] = [:]) async -> [String: Any]? {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported(),
              WCSession.default.activationState == .activated,
              WCSession.default.isReachable else { return nil }
        var message = extra
        message["cmd"] = cmd
        let boxed: SendableBox<[String: Any]?> = await withCheckedContinuation { continuation in
            WCSession.default.sendMessage(message) { reply in
                continuation.resume(returning: SendableBox(value: reply))
            } errorHandler: { error in
                Self.logger.error("sendCommandAwaitingReply '\(cmd, privacy: .public)' failed: \(error.localizedDescription)")
                continuation.resume(returning: SendableBox(value: nil))
            }
        }
        return boxed.value
        #else
        return nil
        #endif
    }

    /// Convenience wrapper that checks `reply["ok"] as? Bool == true`.
    public func sendCommandAwaitingOK(_ cmd: String, _ extra: [String: Any] = [:]) async -> Bool {
        let reply = await sendCommandAwaitingReply(cmd, extra)
        return reply?["ok"] as? Bool == true
    }

    private func deliverContext(_ context: [String: Any]) {
        guard let onContextReceived else { return }
        // Copy to a Sendable box via property-list roundtrip isn't needed for
        // WCSession's property-list dictionaries, which are immutable snapshots.
        nonisolated(unsafe) let snapshot = context
        Task { @MainActor in
            onContextReceived(snapshot)
        }
    }
}

#if canImport(WatchConnectivity)
extension RAVEWatchSession: WCSessionDelegate {
    public func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        if let error {
            Self.logger.error("WCSession activation error: \(error.localizedDescription)")
            return
        }
        guard activationState == .activated else { return }
        deliverContext(session.receivedApplicationContext)
        let reachable = session.isReachable
        Task { @MainActor [weak self] in
            self?.onReachabilityChanged?(reachable)
        }
    }

    #if !os(watchOS)
    public func sessionDidBecomeInactive(_ session: WCSession) {}

    public func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }
    #endif

    public func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        deliverContext(applicationContext)
    }

    public func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor [weak self] in
            self?.onReachabilityChanged?(reachable)
        }
    }

    public func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let onMessage else { return }
        nonisolated(unsafe) let payload = message
        Task { @MainActor in
            _ = await onMessage(payload)
        }
    }

    public func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        guard let onMessage else {
            replyHandler(["ok": false])
            return
        }
        nonisolated(unsafe) let payload = message
        nonisolated(unsafe) let respond = replyHandler
        Task { @MainActor in
            let reply = await onMessage(payload)
            respond(reply)
        }
    }
}
#endif
