/*
 RAVEMedia - Plate Photo View

 AI 3D for a still as depth plates (RAVEMediaCore's `DepthPlateSet`): one
 alpha-cut, depth-displaced surface per plate, each carrying its own filled-in
 background, so moving the viewpoint shows what was behind a near outline
 instead of stretching the picture across it.

 - iPhone and iPad: a virtual camera in a RealityView, moved by `viewOffset`
   (RAVETiltParallax, or by hand). The picture fills the view at zero offset.
 - visionOS: the plates are real geometry in the window, so the system's head
   tracking gives the parallax with no driver; `viewOffset` is ignored.

 Plates are cut with `opacityThreshold`, never blended: stacked blended plates
 would need sorting, and a cutout needs none.
 */

#if os(iOS) || os(visionOS)
import CoreGraphics
import DebugLog
import RAVEMediaCore
import RealityKit
import SwiftUI
import VergenceCore

@available(iOS 18.0, visionOS 2.0, *)
public struct RAVEPlatePhotoView: View {
    let plates: DepthPlateSet
    let contentID: AnyHashable
    /// Depth span as a share of the picture height (match `RAVEPlateGenerator.Settings.depthSpan`).
    var depthSpan: Float
    /// Camera offset, −1…1; the camera sweeps up to `maxAngle` either way.
    var viewOffset: SIMD2<Double>
    var maxAngle: Float
    var cornerRadius: CGFloat
    var onReady: () -> Void

    @State private var root = Entity()
    @State private var rig = PlateRig()
    @State private var builtFor: AnyHashable?
    #if os(visionOS)
    @State private var portalWorld = Entity()
    @State private var portalPlane = ModelEntity()
    #endif

    public init(
        plates: DepthPlateSet, contentID: AnyHashable, depthSpan: Float = 0.2,
        viewOffset: SIMD2<Double> = .zero, maxAngle: Float = 25, cornerRadius: CGFloat = 0,
        onReady: @escaping () -> Void = {}
    ) {
        self.plates = plates
        self.contentID = contentID
        self.depthSpan = depthSpan
        self.viewOffset = viewOffset
        self.maxAngle = maxAngle
        self.cornerRadius = cornerRadius
        self.onReady = onReady
    }

    static let cameraDistance: Float = 2
    /// The virtual camera's distance on iPhone and iPad; none on visionOS.
    static var viewDistance: Float {
        #if os(iOS)
        cameraDistance
        #else
        0
        #endif
    }

    #if os(visionOS)
    @Environment(\.physicalMetrics) private var metrics

    /// Deepest the nearest content stands out of the window, in points (zero: the portal plane sits
    /// on the window surface and all plates recess behind it inside the portal world).
    public nonisolated static let maxSpan: CGFloat = 64
    public nonisolated static let inputTargetZ: CGFloat = 4
    /// Small inset behind the portal plane so the nearest plate never z-fights with `z = 0`.
    public nonisolated static let portalNearInset: Float = 0.002
    /// Nominal viewing distance (meters) used to expand recessed plates so they fill the portal
    /// frame without perspective shrinkage or black borders even at close viewing distances or
    /// off-axis head angles.
    public nonisolated static let portalPerspectiveDistance: Float = 1.15

    /// Physical negative depth behind the window glass (meters), matched to `RAVEStereoPhotoView`'s
    /// uncrossed stereo disparity (`Pseudo3DSettings.default.depthStrength` at 2 m viewing distance,
    /// 64 mm IPD). A 2D visionOS window hard-clips normal RealityKit geometry at ~−10 cm, so plates
    /// render inside a `PortalComponent` world where full negative depth is never clipped.
    public nonisolated static func visionOSDepthSpan(widthMeters: Float) -> Float {
        let clampedWidth = min(max(widthMeters, 0.2), 1.0)
        let targetDisparity = Float(2.0 * Pseudo3DSettings.default.depthStrength) * clampedWidth
        let nominalDistance: Float = 2.0
        let ipd: Float = 0.064
        return nominalDistance * targetDisparity / max(ipd - targetDisparity, 0.01)
    }

    public var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            RealityView { content in
                portalWorld.components.set(WorldComponent())
                if root.parent !== portalWorld {
                    portalWorld.addChild(root)
                }
                portalPlane.components.set(PortalComponent(target: portalWorld))
                portalPlane.isEnabled = (builtFor == contentID)
                content.add(portalWorld)
                content.add(portalPlane)
            } update: { _ in
                let widthMeters = Float(metrics.convert(size.width, to: .meters))
                let heightMeters = Float(metrics.convert(size.height, to: .meters))
                guard widthMeters > 0.001, heightMeters > 0.001 else { return }
                let cornerMeters = min(
                    max(Float(metrics.convert(cornerRadius, to: .meters)), 0),
                    min(widthMeters, heightMeters) * 0.5
                )
                let meshKey = SIMD3<Int>(
                    Int((widthMeters * 10_000).rounded()),
                    Int((heightMeters * 10_000).rounded()),
                    Int((cornerMeters * 10_000).rounded())
                )
                if meshKey != rig.lastPortalMeshKey {
                    rig.lastPortalMeshKey = meshKey
                    let planeMesh = MeshResource.generatePlane(
                        width: widthMeters, height: heightMeters, cornerRadius: cornerMeters
                    )
                    portalPlane.model = ModelComponent(mesh: planeMesh, materials: [PortalMaterial()])
                }
                let spanMeters = Self.visionOSDepthSpan(widthMeters: widthMeters)
                rig.portalSpanMeters = spanMeters
                root.scale = SIMD3(heightMeters, heightMeters, spanMeters / depthSpan)
                // Nearest content sits `portalNearInset` behind the portal plane; far content recesses
                // `spanMeters` behind it inside the portal world (zero back-clipping, zero ornament overlap).
                root.position.z = -spanMeters / 2 - Self.portalNearInset
                rig.applyPortalPerspective(
                    spanMeters: spanMeters, depthSpan: depthSpan,
                    nearInset: Self.portalNearInset, nominalDistance: Self.portalPerspectiveDistance
                )
                portalPlane.isEnabled = (builtFor == contentID)
            }
            .frame(depth: 0, alignment: .front)
            .task(id: contentID) { await build() }
        }
        .allowsHitTesting(false)
    }
    #else
    public var body: some View {
        RealityView { content in
            #if os(iOS)
            content.camera = .virtual
            #endif
            content.add(root)
        } update: { content in
            #if os(iOS)
            fixCamera(in: content)
            rig.apply(offset: viewOffset, reach: Float(tan(maxAngle * .pi / 180)) * Self.cameraDistance, distance: Self.cameraDistance)
            #endif
        }
        .task(id: contentID) { await build() }
    }
    #endif

    // MARK: Build

    @MainActor
    private func build() async {
        guard builtFor != contentID else { return }
        let aspect = Float(plates.width) / Float(plates.height)
        var builtModels: [ModelEntity] = []
        var builtRigPlates: [PlateRig.Built] = []
        for (index, plate) in plates.plates.enumerated() {
            guard !Task.isCancelled else { return }
            guard let texture = Self.texture(plate: plate, width: plates.width, height: plates.height),
                  let resource = try? await TextureResource(image: texture, options: .init(semantic: .color, mipmapsMode: .allocateAndGenerateAll)),
                  let built = try? PlateRig.makePlate(plate: plate, width: plates.width, height: plates.height,
                                                      widthMeters: aspect, heightMeters: 1, span: depthSpan,
                                                      borderSkirt: true),
                  let mesh = try? await MeshResource(from: built.mesh)
            else { continue }
            var material = UnlitMaterial(applyPostProcessToneMap: false)
            material.color = .init(tint: .white, texture: RAVEDepthMeshTexture.clamped(resource))
            // Alpha-tested, not blended: blended surfaces don't write depth and would draw in entity order.
            material.blending = .opaque
            material.opacityThreshold = 0.5
            material.faceCulling = .none
            let model = ModelEntity(mesh: mesh, materials: [material])
            model.name = "plate\(index)"
            builtModels.append(model)
            builtRigPlates.append(built)
        }
        guard !Task.isCancelled else { return }
        root.children.removeAll()
        rig.plates = builtRigPlates
        for model in builtModels { root.addChild(model) }
        #if os(visionOS)
        rig.applyPortalPerspective(
            spanMeters: rig.portalSpanMeters, depthSpan: depthSpan,
            nearInset: Self.portalNearInset, nominalDistance: Self.portalPerspectiveDistance,
            force: true
        )
        builtFor = contentID
        portalPlane.isEnabled = true
        Self.lastBuiltRoot = root
        #else
        rig.apply(offset: .zero, reach: 0, distance: Self.viewDistance, force: true)
        builtFor = contentID
        #endif
        onReady()
    }

    #if os(visionOS)
    @MainActor private static weak var lastBuiltRoot: Entity?
    @MainActor public static func diagnosticState() -> [String] {
        guard let root = lastBuiltRoot else { return ["no root"] }
        var out = ["root pos=\(root.position) scale=\(root.scale) children=\(root.children.count)"]
        for child in root.children {
            let b = child.visualBounds(relativeTo: nil)
            out.append("  \(child.name): pos=\(child.position) scale=\(child.scale) boundsMin=\(b.min) boundsMax=\(b.max)")
        }
        return out
    }
    #endif

    /// Premultiplied-alpha RGBA of the plate as an image. `RAVEPlateGenerator` premultiplies RGB by
    /// alpha (`RGB * A / 255`) so RealityKit's `UnlitMaterial` shader un-premultiplies `(t * RGB) / t`
    /// back to exact `RGB` along the `opacityThreshold = 0.5` cutout edge with zero dark or bright halo.
    static func texture(plate: DepthPlate, width: Int, height: Int) -> CGImage? {
        let data = Data(plate.rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    #if os(iOS)
    /// A frontal camera that never moves: the viewpoint is the rig's shear (off-axis, like a window).
    private func fixCamera(in content: RealityViewCameraContent) {
        guard !content.entities.contains(where: { $0.name == "plateCamera" }) else { return }
        let camera = PerspectiveCamera()
        camera.name = "plateCamera"
        // A little tighter than the picture: the shear moves the edges, and what lies past them is not there.
        camera.camera.fieldOfViewInDegrees = Float(2 * atan(0.5 * 0.93 / Double(Self.cameraDistance)) * 180 / .pi)
        camera.position = SIMD3(0, 0, Self.cameraDistance)
        content.add(camera)
    }
    #endif
}

/// The plates' vertices, rewritten when the viewpoint moves: a vertex at depth z is scaled about the view
/// axis and sheared by `-c·z/D` for an eye `c` off to the side, which is what a window shows (the zero
/// plane stays put, nearer things travel with the eye's opposite).
@available(iOS 18.0, visionOS 2.0, *)
@MainActor
final class PlateRig {
    struct Built {
        let mesh: LowLevelMesh
        let base: [SIMD3<Float>]
    }
    var plates: [Built] = []
    private var last = SIMD2<Double>(.nan, .nan)
    var portalSpanMeters: Float = 0.5
    var lastPortalMeshKey: SIMD3<Int> = .zero

    static func makePlate(
        plate: DepthPlate, width: Int, height: Int, widthMeters: Float, heightMeters: Float, span: Float,
        borderSkirt: Bool = false
    ) throws -> Built {
        let innerCols = min(width, 256)
        let innerRows = max(2, min(height, Int(Float(innerCols) * Float(height) / Float(width))))
        let pad = borderSkirt ? 1 : 0
        let cols = innerCols + 2 * pad
        let rows = innerRows + 2 * pad
        let skirtOverscan: Float = 0.35
        var base: [SIMD3<Float>] = [], uvs: [SIMD2<Float>] = []
        base.reserveCapacity(cols * rows)
        uvs.reserveCapacity(cols * rows)
        for j in 0..<rows {
            let ij = j - pad
            let vClamped = Float(min(max(ij, 0), innerRows - 1)) / Float(innerRows - 1)
            let vPos: Float = ij < 0 ? -skirtOverscan : (ij >= innerRows ? 1 + skirtOverscan : vClamped)
            let y = min(Int(vClamped * Float(height - 1) + 0.5), height - 1)
            for i in 0..<cols {
                let ii = i - pad
                let uClamped = Float(min(max(ii, 0), innerCols - 1)) / Float(innerCols - 1)
                let uPos: Float = ii < 0 ? -skirtOverscan : (ii >= innerCols ? 1 + skirtOverscan : uClamped)
                let x = min(Int(uClamped * Float(width - 1) + 0.5), width - 1)
                let z = (plate.depth[y * width + x] - 0.5) * span * heightMeters
                base.append(SIMD3((uPos - 0.5) * widthMeters, (0.5 - vPos) * heightMeters, z))
                uvs.append(SIMD2(uClamped, 1 - vClamped))
            }
        }
        var indices: [UInt32] = []
        for j in 0..<(rows - 1) {
            for i in 0..<(cols - 1) {
                let a = UInt32(j * cols + i), b = a + 1, c = a + UInt32(cols), d = c + 1
                indices += [a, c, b, b, c, d]
            }
        }
        var descriptor = LowLevelMesh.Descriptor()
        descriptor.vertexAttributes = [
            .init(semantic: .position, format: .float3, offset: 0),
            .init(semantic: .uv0, format: .float2, offset: 12),
        ]
        descriptor.vertexLayouts = [.init(bufferIndex: 0, bufferStride: 20)]
        descriptor.indexType = .uint32
        descriptor.vertexCapacity = base.count
        descriptor.indexCapacity = indices.count
        let mesh = try LowLevelMesh(descriptor: descriptor)
        mesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
            let vertices = raw.bindMemory(to: Float.self)
            for (i, p) in base.enumerated() {
                vertices[i * 5] = p.x; vertices[i * 5 + 1] = p.y; vertices[i * 5 + 2] = p.z
                vertices[i * 5 + 3] = uvs[i].x; vertices[i * 5 + 4] = uvs[i].y
            }
        }
        mesh.withUnsafeMutableIndices { raw in
            let out = raw.bindMemory(to: UInt32.self)
            for (i, index) in indices.enumerated() { out[i] = index }
        }
        let half = max(widthMeters, heightMeters) * 2
        mesh.parts.replaceAll([LowLevelMesh.Part(
            indexCount: indices.count, topology: .triangle,
            bounds: BoundingBox(min: SIMD3(-half, -half, -half), max: SIMD3(half, half, half)))])
        return Built(mesh: mesh, base: base)
    }

    private var lastPortalSpan: Float = .nan

    /// Expands recessed portal vertices outward in X/Y by `(D + |z_world|) / D` so plates deep
    /// behind the window glass fill the portal frame 1:1 from the viewer's perspective without
    /// shrinking or showing black borders.
    func applyPortalPerspective(
        spanMeters: Float, depthSpan: Float, nearInset: Float, nominalDistance: Float, force: Bool = false
    ) {
        guard force || abs(spanMeters - lastPortalSpan) > 1e-4 else { return }
        lastPortalSpan = spanMeters
        let zScale = spanMeters / max(depthSpan, 1e-5)
        let rootPosZ = -spanMeters / 2 - nearInset
        for plate in plates {
            plate.mesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
                let vertices = raw.bindMemory(to: Float.self)
                for (i, p) in plate.base.enumerated() {
                    let worldZ = p.z * zScale + rootPosZ
                    let pScale = (nominalDistance - worldZ) / nominalDistance
                    vertices[i * 5] = p.x * pScale
                    vertices[i * 5 + 1] = p.y * pScale
                }
            }
        }
    }

    /// `offset` is −1…1 each way; `reach` the eye's sideways travel at 1, in the picture's units.
    func apply(offset: SIMD2<Double>, reach: Float, distance: Float, force: Bool = false) {
        guard force || offset != last else { return }
        last = offset
        let c = SIMD2<Float>(Float(offset.x), Float(offset.y)) * reach
        for plate in plates {
            plate.mesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
                let vertices = raw.bindMemory(to: Float.self)
                for (i, p) in plate.base.enumerated() {
                    // No camera of ours (visionOS: the head is the camera): the plate stays as built.
                    let scale = distance > 0 ? (distance - p.z) / distance : 1
                    let shear = distance > 0 ? p.z / distance : 0
                    vertices[i * 5] = p.x * scale - c.x * shear
                    vertices[i * 5 + 1] = p.y * scale - c.y * shear
                }
            }
        }
    }
}

@available(iOS 18.0, visionOS 2.0, *)
enum RAVEDepthMeshTexture {
    @MainActor
    static func clamped(_ resource: TextureResource) -> MaterialParameters.Texture {
        let descriptor = MTLSamplerDescriptor()
        descriptor.sAddressMode = .clampToEdge
        descriptor.tAddressMode = .clampToEdge
        descriptor.minFilter = .linear
        descriptor.magFilter = .linear
        descriptor.mipFilter = .linear
        return MaterialParameters.Texture(resource, sampler: .init(descriptor))
    }
}
#endif
