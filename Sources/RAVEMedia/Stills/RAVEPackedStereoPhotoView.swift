/*
 RAVEMedia - a frame-packed stereo photo, shown in stereo

 A side-by-side or over-under photo already holds both eyes: each is cut
 out of the frame (`PackedStereoLayout.eyeRegion`) and shown through the
 same per-eye material as AI 3D (`StereoStillMaterial`), on a plane the
 shape of one eye, so a half-resolution eye is stretched back out by the
 plane rather than resampled. No depth model, no warp.
 */

#if os(visionOS)
import CoreGraphics
import Observation
import RealityKit
import SwiftUI
import VergenceCore

public struct RAVEPackedStereoPhotoView: View {
    let image: CGImage
    let layout: PackedStereoLayout
    var cornerRadius: CGFloat
    var isFlipped: Bool
    var onReady: (Bool) -> Void
    @State private var presentation = Presentation()

    public init(image: CGImage, layout: PackedStereoLayout, cornerRadius: CGFloat = 0, isFlipped: Bool = false,
                onReady: @escaping (Bool) -> Void = { _ in }) {
        self.image = image
        self.layout = layout
        self.cornerRadius = cornerRadius
        self.isFlipped = isFlipped
        self.onReady = onReady
    }

    /// The shape one eye is shown at.
    public static func eyeAspect(of image: CGImage, layout: PackedStereoLayout) -> CGFloat {
        let packed = CGSize(width: image.width, height: image.height)
        let eye = layout.correctingResolution(forPacked: packed).eyeSize(packed: packed)
        return eye.width / max(eye.height, 1)
    }

    public var body: some View {
        GeometryReader { geometry in
            let aspect = Float(Self.eyeAspect(of: image, layout: layout))
            let corner = geometry.size.height > 1 ? Float(cornerRadius / geometry.size.height) : 0
            RAVEVideoPlaneView(entity: presentation.entity, aspect: aspect, squareCorners: false,
                               opacity: presentation.ready ? 1 : 0, takesInput: false, placement: .windowSurface)
                .task(id: Key(image: ObjectIdentifier(image), layout: layout, mirror: isFlipped)) {
                    let ready = await presentation.load(image: image, layout: layout, mirror: isFlipped,
                                                        aspect: aspect, corner: corner)
                    onReady(ready)
                }
        }
    }

    private struct Key: Hashable {
        let image: ObjectIdentifier
        let layout: PackedStereoLayout
        let mirror: Bool
    }

    @MainActor @Observable final class Presentation {
        let entity = Entity()
        @ObservationIgnored private let plane = ModelEntity()
        var ready = false

        init() { entity.addChild(plane) }

        func load(image: CGImage, layout: PackedStereoLayout, mirror: Bool, aspect: Float, corner: Float) async -> Bool {
            let packed = CGSize(width: image.width, height: image.height)
            let corrected = layout.correctingResolution(forPacked: packed)
            func crop(_ eye: PackedStereoLayout.Eye) -> CGImage? {
                let region = corrected.eyeRegion(eye, mirrored: mirror)
                let rect = CGRect(x: CGFloat(region.offset.x) * packed.width, y: CGFloat(region.offset.y) * packed.height,
                                  width: CGFloat(region.scale.x) * packed.width, height: CGFloat(region.scale.y) * packed.height)
                return image.cropping(to: rect.integral)
            }
            do {
                guard let leftImage = crop(.left), let rightImage = crop(.right) else { throw CocoaError(.featureUnsupported) }
                let left = try await TextureResource(image: leftImage, options: .init(semantic: .color))
                let right = try await TextureResource(image: rightImage, options: .init(semantic: .color))
                var material = try await StereoStillMaterial.template()
                try material.setParameter(name: StereoStillMaterial.leftParameter, value: .textureResource(left))
                try material.setParameter(name: StereoStillMaterial.rightParameter, value: .textureResource(right))
                // A mirrored pair is flipped by the mesh (the eyes were exchanged
                // above); flipped, its front faces away, so nothing is culled.
                plane.scale = SIMD3(mirror ? -1 : 1, 1, 1)
                material.faceCulling = mirror ? .none : .back
                plane.model = ModelComponent(
                    mesh: .generatePlane(width: aspect, height: 1, cornerRadius: max(0, min(corner, 0.5))),
                    materials: [material])
                ready = true
                return true
            } catch {
                ready = false
                plane.model = nil
                RAVEMediaLog.stills.error("Packed stereo photo failed: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }
    }
}
#endif
