#if os(visionOS)
import ARKit
import Combine
import QuartzCore
import RealityKit
import simd

/// A world-space copy of the head that eases toward the real one, for a HUD
/// that should not shake with every step. `AnchorEntity(.head)` locks rigidly;
/// this lags by at most what the picture leaves free of the view, scaled by
/// the HUD's `stabilization` (0 ... 1). Same smoothing as Hypnos's Cinema HUD
/// (`CinemaHUDFollow`, `HUDFraming.lagLimits`), whose numbers it shares.
@MainActor
final class RAVEViewerHUDFollow {
    /// The smoothed head; the HUD's parts hang from it while it has a pose.
    let head = Entity()
    private var session: ARKitSession?
    private var tracking: WorldTrackingProvider?
    private var subscription: (any Cancellable)?
    private weak var subscribedScene: RealityKit.Scene?
    private var position: SIMD3<Float>?
    private var rotation: simd_quatf?

    /// Time constants in seconds: horizontal stays tight so walking doesn't
    /// leave the picture behind, vertical and rotation take out the bob.
    static let rotationSeconds: Float = 0.15
    static let verticalSeconds: Float = 0.2
    static let horizontalSeconds: Float = 0.08

    var hasPose: Bool { position != nil }

    init() { head.name = "rave.hud.follow" }

    func start() {
        guard session == nil else { return }
        let session = ARKitSession()
        let tracking = WorldTrackingProvider()
        self.session = session
        self.tracking = tracking
        Task { try? await session.run([tracking]) }
    }

    func stop() {
        subscription?.cancel()
        subscription = nil
        subscribedScene = nil
        session?.stop()
        session = nil
        tracking = nil
        position = nil
        rotation = nil
    }

    /// Steps on every scene update. `limits` and `stabilization` are read each
    /// frame, so the slider and a resized picture take effect at once.
    func subscribe(to scene: RealityKit.Scene, limits: @escaping @MainActor () -> (rotation: Float, position: Float)) {
        guard scene !== subscribedScene else { return }
        subscribedScene = scene
        subscription?.cancel()
        subscription = scene.subscribe(to: SceneEvents.Update.self) { [weak self] event in
            MainActor.assumeIsolated { self?.step(dt: Float(event.deltaTime), limits: limits()) }
        }
    }

    private func step(dt: Float, limits: (rotation: Float, position: Float)) {
        guard let tracking, tracking.state == .running,
              let anchor = tracking.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()),
              anchor.isTracked else { return }
        let pose = anchor.originFromAnchorTransform
        let targetPosition = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
        let targetRotation = simd_quatf(pose)
        guard var smoothedPosition = position, var smoothedRotation = rotation else {
            position = targetPosition
            rotation = targetRotation
            head.transform = Transform(rotation: targetRotation, translation: targetPosition)
            return
        }
        func blend(_ seconds: Float) -> Float { seconds > 0 ? 1 - expf(-max(dt, 0) / seconds) : 1 }
        let horizontal = blend(Self.horizontalSeconds)
        smoothedPosition.x += (targetPosition.x - smoothedPosition.x) * horizontal
        smoothedPosition.z += (targetPosition.z - smoothedPosition.z) * horizontal
        smoothedPosition.y += (targetPosition.y - smoothedPosition.y) * blend(Self.verticalSeconds)
        smoothedRotation = simd_slerp(smoothedRotation, targetRotation, blend(Self.rotationSeconds))
        smoothedPosition = Self.limit(smoothedPosition, near: targetPosition, by: limits.position)
        smoothedRotation = Self.limit(smoothedRotation, toward: targetRotation, by: limits.rotation)
        position = smoothedPosition
        rotation = smoothedRotation
        head.transform = Transform(rotation: smoothedRotation, translation: smoothedPosition)
    }

    // MARK: Lag limits (the same maths as Hypnos's HUDFraming)

    private static let halfFieldOfView = SIMD2<Float>(50, 40) * (.pi / 180)
    private static let minimumSlack: Float = 2 * .pi / 180
    private static let rotationShare: Float = 0.6

    /// How far the smoothed head may be from the real one for a picture of
    /// `width` metres and `aspect` at `offset` from the head.
    static func lagLimits(offset: SIMD3<Float>, width: Float, aspect: Float,
                          stabilization: Float) -> (rotation: Float, position: Float) {
        let scale = stabilization.isFinite ? min(1, max(0, stabilization)) : 0
        let length = simd_length(offset)
        guard length.isFinite, length > 1e-4 else { return (minimumSlack * rotationShare * scale, 0) }
        let aspect = max(aspect, 0.1)
        let half = SIMD2(atan(width / 2 / length), atan(width / aspect / 2 / length))
        let direction = offset / length
        let azimuth = abs(atan2(direction.x, -direction.z))
        let elevation = abs(asin(min(1, max(-1, direction.y))))
        let slack = max(minimumSlack,
                        min(halfFieldOfView.x - half.x - azimuth, halfFieldOfView.y - half.y - elevation))
        return (slack * scale * rotationShare, slack * scale * (1 - rotationShare) * length)
    }

    static func limit(_ smoothed: simd_quatf, toward target: simd_quatf, by maxAngle: Float) -> simd_quatf {
        let relative = target.inverse * smoothed
        let angle = 2 * atan2(simd_length(relative.imag), abs(relative.real))
        guard angle.isFinite, angle > maxAngle, angle > 1e-6 else { return smoothed }
        return simd_slerp(target, smoothed, maxAngle / angle)
    }

    static func limit(_ smoothed: SIMD3<Float>, near target: SIMD3<Float>, by maxDistance: Float) -> SIMD3<Float> {
        let delta = smoothed - target
        let length = simd_length(delta)
        guard length.isFinite, length > maxDistance, length > 1e-6 else { return smoothed }
        return target + delta * (maxDistance / length)
    }
}
#endif
