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

@available(iOS 18.0, visionOS 2.0, *)
public struct RAVEPlatePhotoView: View {
    let plates: DepthPlateSet
    let contentID: AnyHashable
    /// Depth span as a share of the picture height (match `RAVEPlateGenerator.Settings.depthSpan`).
    var depthSpan: Float
    /// Camera offset, −1…1; the camera sweeps up to `maxAngle` either way.
    var viewOffset: SIMD2<Double>
    var maxAngle: Float
    var onReady: () -> Void

    @State private var root = Entity()
    @State private var rig = PlateRig()
    @State private var builtFor: AnyHashable?

    public init(
        plates: DepthPlateSet, contentID: AnyHashable, depthSpan: Float = 0.2,
        viewOffset: SIMD2<Double> = .zero, maxAngle: Float = 25, onReady: @escaping () -> Void = {}
    ) {
        self.plates = plates
        self.contentID = contentID
        self.depthSpan = depthSpan
        self.viewOffset = viewOffset
        self.maxAngle = maxAngle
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

    /// Deepest the nearest content stands out of the window, in points (zero here:
    /// far content is recessed behind the window plane).
    public nonisolated static let maxSpan: CGFloat = 64
    public nonisolated static let inputTargetZ: CGFloat = 4

    public var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            RealityView { content in
                content.add(root)
            } update: { _ in
                // The plates are built one unit high and `depthSpan` deep; fit the window, and give the
                // relief the same share of the short side the mesh view uses (8%, 24...64 pt).
                let height = Float(metrics.convert(size.height, to: .meters))
                let spanPoints = min(max(min(size.width, size.height) * 0.08, 24), Self.maxSpan)
                let spanMeters = Float(metrics.convert(spanPoints, to: .meters))
                root.scale = SIMD3(height, height, spanMeters / depthSpan)
                // Nearest content on the window's plane (1 pt behind), far content recessed behind it
                // so the plates never protrude forward over the ornaments.
                root.position.z = -spanMeters / 2 - Float(metrics.convert(1, to: .meters))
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
        root.children.removeAll()
        rig.plates.removeAll()
        let aspect = Float(plates.width) / Float(plates.height)
        for (index, plate) in plates.plates.enumerated() {
            guard let texture = Self.texture(plate: plate, width: plates.width, height: plates.height),
                  let resource = try? await TextureResource(image: texture, options: .init(semantic: .color, mipmapsMode: .allocateAndGenerateAll)),
                  let built = try? PlateRig.makePlate(plate: plate, width: plates.width, height: plates.height,
                                                      widthMeters: aspect, heightMeters: 1, span: depthSpan),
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
            root.addChild(model)
            rig.plates.append(built)
        }
        rig.apply(offset: .zero, reach: 0, distance: Self.viewDistance, force: true)
        builtFor = contentID
        onReady()
    }

    /// Straight-alpha RGBA of the plate as an image.
    static func texture(plate: DepthPlate, width: Int, height: Int) -> CGImage? {
        let data = Data(plate.rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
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

    static func makePlate(plate: DepthPlate, width: Int, height: Int, widthMeters: Float, heightMeters: Float, span: Float) throws -> Built {
        let cols = min(width, 220), rows = max(2, min(height, Int(Float(cols) * Float(height) / Float(width))))
        var base: [SIMD3<Float>] = [], uvs: [SIMD2<Float>] = []
        for j in 0..<rows {
            let v = Float(j) / Float(rows - 1)
            let y = min(Int(v * Float(height - 1) + 0.5), height - 1)
            for i in 0..<cols {
                let u = Float(i) / Float(cols - 1)
                let x = min(Int(u * Float(width - 1) + 0.5), width - 1)
                let z = (plate.depth[y * width + x] - 0.5) * span * heightMeters
                base.append(SIMD3((u - 0.5) * widthMeters, (0.5 - v) * heightMeters, z))
                uvs.append(SIMD2(u, 1 - v))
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
        let half = max(widthMeters, heightMeters)
        mesh.parts.replaceAll([LowLevelMesh.Part(
            indexCount: indices.count, topology: .triangle,
            bounds: BoundingBox(min: SIMD3(-half, -half, -half), max: SIMD3(half, half, half)))])
        return Built(mesh: mesh, base: base)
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
