/*
 RAVEMedia - Tilt Parallax

 The viewer's sideways and vertical offset from how a handheld device is tilted,
 for the plates view on iPhone and iPad (nothing in the SDK read the motion
 sensors before). Gravity as the fused device-motion filter reports it, taken
 relative to a slowly following rest pose (so holding the phone at any angle is
 "centred" after a few seconds), eased with tanh so it never runs past ±1.

 `manualOffset` overrides the sensor: the simulator has none, and a debug
 endpoint or a drag can set the offset by hand.
 */

#if os(iOS)
import CoreMotion
import Observation
import SwiftUI

@MainActor
@Observable
public final class RAVETiltParallax {
    /// −1…1 each way; +x = the viewer's eye moves right.
    public private(set) var offset = SIMD2<Double>(0, 0)
    /// When set, replaces the sensor.
    public var manualOffset: SIMD2<Double>? { didSet { if let m = manualOffset { offset = m } } }
    /// Tilt, in degrees from the rest pose, that reaches the full offset.
    public var reachDegrees = 12.0
    /// Seconds the rest pose takes to follow a held tilt.
    public var settleSeconds = 4.0
    public var invertX = false
    public var invertY = false

    @ObservationIgnored private let motion = CMMotionManager()
    @ObservationIgnored private var rest: SIMD2<Double>?
    @ObservationIgnored private var lastTime: TimeInterval = 0

    public init() {}

    public var isAvailable: Bool { motion.isDeviceMotionAvailable }

    public func start() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        rest = nil
        motion.deviceMotionUpdateInterval = 1.0 / 60
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self, let data else { return }
            self.update(gravity: SIMD2(data.gravity.x, data.gravity.y), time: data.timestamp)
        }
    }

    public func stop() {
        motion.stopDeviceMotionUpdates()
        rest = nil
        if manualOffset == nil { offset = .zero }
    }

    func update(gravity g: SIMD2<Double>, time: TimeInterval) {
        guard manualOffset == nil else { return }
        let dt = lastTime == 0 ? 0 : min(time - lastTime, 0.2)
        lastTime = time
        let r = rest ?? g
        // Follow the held pose slowly; the part not yet followed is the tilt.
        let follow = 1 - exp(-dt / settleSeconds)
        rest = r + (g - r) * follow
        let reach = sin(reachDegrees * .pi / 180)
        let d = (g - (rest ?? g)) / reach
        offset = SIMD2(tanh(d.x) * (invertX ? -1 : 1), tanh(d.y) * (invertY ? -1 : 1))
    }
}
#endif
