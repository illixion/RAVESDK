#if os(visionOS)
import RealityKit
import simd
import SwiftUI
import VergenceCore

/// AI 3D for a still as 3D Gaussians (VergenceCore's `GaussianSplatScene`, made from the picture by
/// SHARP on a Compute Assist host): every Gaussian drawn as a soft quad (its two largest axes,
/// opacity falling off as the Gaussian does) in one mesh, far to near, so blending in index order is
/// right from the front and close to it from the side. Head tracking gives the parallax: the quads
/// are real geometry behind the window glass, inside a portal world (as `RAVEPlatePhotoView`), so the
/// window's ~10 cm back clip never cuts them.
///
/// Depth: the scene's inverse depth between its near and far percentiles is mapped onto
/// `depthScale` x the plates' depth span behind the glass (nearest content on the glass), with
/// every point moved along its ray from a nominal eye in front of the window, so the picture seen
/// from there is exactly the photo.
@available(visionOS 2.0, *)
public struct RAVESplatPhotoView: View {
    let scene: GaussianSplatScene
    let contentID: AnyHashable
    let cornerRadius: CGFloat
    let depthScale: Float
    let budget: Int
    let onReady: () -> Void

    @Environment(\.physicalMetrics) private var metrics
    @State private var rig = RAVESplatRig()

    public init(scene: GaussianSplatScene, contentID: AnyHashable, cornerRadius: CGFloat = 0, depthScale: Float = 1.5,
                budget: Int = 150_000, onReady: @escaping () -> Void = {}) {
        self.budget = budget
        self.scene = scene
        self.contentID = contentID
        self.cornerRadius = cornerRadius
        self.depthScale = depthScale
        self.onReady = onReady
    }

    /// Compiles and caches the splat ShaderGraphMaterial ahead of first use so opening the first
    /// AI 3D photo does not stall or flash while the USDA shader compiles.
    @MainActor
    public static func prewarm() {
        Task { _ = try? await RAVESplatMaterial.make() }
    }

    public var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            RealityView { content in
                rig.portalWorld.components.set(WorldComponent())
                if rig.splats.parent !== rig.portalWorld { rig.portalWorld.addChild(rig.splats) }
                rig.portalPlane.components.set(PortalComponent(target: rig.portalWorld))
                rig.portalPlane.isEnabled = rig.isReadyFor(contentID)
                content.add(rig.portalWorld)
                content.add(rig.portalPlane)
            } update: { _ in
                let width = Float(metrics.convert(size.width, to: .meters))
                let height = Float(metrics.convert(size.height, to: .meters))
                guard width > 0.001, height > 0.001 else { return }
                let corner = min(max(Float(metrics.convert(cornerRadius, to: .meters)), 0), min(width, height) * 0.5)
                rig.layout(width: width, height: height, corner: corner, depthScale: depthScale)
            }
            .frame(depth: 0, alignment: .front)
            .task(id: TaskKey(content: contentID, budget: budget)) {
                await rig.build(scene, contentID: contentID, budget: budget, onReady: onReady)
            }
        }
        .allowsHitTesting(false)
    }
}

private struct TaskKey: Hashable {
    let content: AnyHashable
    let budget: Int
}

@available(visionOS 2.0, *)
@MainActor @Observable
final class RAVESplatRig {
    @ObservationIgnored let portalWorld = Entity()
    @ObservationIgnored let portalPlane = ModelEntity()
    @ObservationIgnored let splats = ModelEntity()
    @ObservationIgnored private var scene: GaussianSplatScene?
    @ObservationIgnored private var mesh: LowLevelMesh?
    @ObservationIgnored private var planeKey = SIMD3<Int>(-1, -1, -1)
    @ObservationIgnored private var layoutKey = SIMD3<Int>(-1, -1, -1)
    @ObservationIgnored private var size = SIMD3<Float>(0, 0, 0)
    @ObservationIgnored private var readyContentID: AnyHashable?
    @ObservationIgnored private var hasWrittenMesh = false
    @ObservationIgnored private var pendingContentID: AnyHashable?
    @ObservationIgnored private var pendingOnReady: (() -> Void)?
    private(set) var built = 0

    /// Maximum quad half-extent in standard deviations (per-splat sigma shrinks for lower alpha).
    static let maxSigmas: Float = 2.0
    /// The plates' nominal eye distance, so both AI 3D views agree.
    static let eyeDistance: Float = RAVEPlatePhotoView.portalPerspectiveDistance
    static let nearInset: Float = RAVEPlatePhotoView.portalNearInset
    /// Compact vertex layout: Float3 position (12 B) + 3 × Float16x2 UVs (12 B) = 24 B/vertex.
    static let stride = 24
    /// sRGB byte to linear light: an unlit colour is linear, and the display encodes it again.
    static let linear: [Float] = (0..<256).map { v in
        let c = Float(v) / 255
        return c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4)
    }

    func isReadyFor(_ contentID: AnyHashable) -> Bool {
        readyContentID == contentID && hasWrittenMesh && splats.model != nil
    }

    func build(_ source: GaussianSplatScene, contentID: AnyHashable, budget: Int, onReady: @escaping () -> Void) async {
        // Keep the portal hidden while rebuilding so an empty portal world or uncompiled material
        // never flashes black tiles over the 2D photo.
        portalPlane.isEnabled = false
        readyContentID = nil
        hasWrittenMesh = false
        pendingContentID = contentID
        pendingOnReady = nil

        // Run scale-invariant + smooth-region Gaussian merging off the main actor when budget > 0.
        // budget == 0 keeps the raw unoptimized scene for A/B testing.
        let scene: GaussianSplatScene
        if budget > 0 {
            scene = await Task.detached(priority: .userInitiated) {
                source.optimized(targetBudget: budget)
            }.value
        } else {
            scene = source
        }
        guard !Task.isCancelled else { return }

        self.scene = scene
        let count = scene.splats.count
        guard count > 0 else { return }

        var descriptor = LowLevelMesh.Descriptor()
        descriptor.vertexAttributes = [
            .init(semantic: .position, format: .float3, offset: 0),
            .init(semantic: .uv0, format: .half2, offset: 12),
            .init(semantic: .uv1, format: .half2, offset: 16),
            .init(semantic: .uv2, format: .half2, offset: 20),
        ]
        descriptor.vertexLayouts = [.init(bufferIndex: 0, bufferStride: Self.stride)]
        descriptor.vertexCapacity = count * 4
        descriptor.indexCapacity = count * 6
        descriptor.indexType = .uint32
        guard let mesh = try? LowLevelMesh(descriptor: descriptor) else { return }
        mesh.withUnsafeMutableIndices { raw in
            let indices = raw.bindMemory(to: UInt32.self)
            for i in 0..<count {
                let v = UInt32(i * 4), o = i * 6
                indices[o] = v; indices[o + 1] = v + 1; indices[o + 2] = v + 2
                indices[o + 3] = v + 2; indices[o + 4] = v + 1; indices[o + 5] = v + 3
            }
        }
        self.mesh = mesh
        layoutKey = SIMD3(-1, -1, -1)
        if size.x > 0 {
            write(width: size.x, height: size.y, depthScale: size.z)
        }
        guard let resource = try? await MeshResource(from: mesh),
              let material = try? await RAVESplatMaterial.make(),
              !Task.isCancelled else { return }
        splats.model = ModelComponent(mesh: resource, materials: [material])
        built += 1

        if hasWrittenMesh, portalPlane.model != nil {
            finishPresentation(contentID: contentID, onReady: onReady)
        } else {
            // layout() has not run with non-zero bounds yet; let it enable the portal once vertices are written.
            pendingOnReady = onReady
        }
    }

    private func finishPresentation(contentID: AnyHashable, onReady: @escaping () -> Void) {
        readyContentID = contentID
        portalPlane.isEnabled = true
        // Let the render server present at least one frame of the populated portal before the
        // host view fades out the 2D photo underneath.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(40))
            guard let self, self.readyContentID == contentID else { return }
            onReady()
        }
    }

    func layout(width: Float, height: Float, corner: Float, depthScale: Float) {
        let key = SIMD3(Int((width * 10_000).rounded()), Int((height * 10_000).rounded()), Int((corner * 10_000).rounded()))
        if key != planeKey {
            planeKey = key
            portalPlane.model = ModelComponent(mesh: .generatePlane(width: width, height: height, cornerRadius: corner),
                                               materials: [PortalMaterial()])
        }
        size = SIMD3(width, height, depthScale)
        let sizeKey = SIMD3(key.x, key.y, Int((depthScale * 1000).rounded()))
        if sizeKey != layoutKey, mesh != nil {
            write(width: width, height: height, depthScale: depthScale)
        }
        if let onReady = pendingOnReady, let contentID = pendingContentID, hasWrittenMesh, splats.model != nil {
            pendingOnReady = nil
            finishPresentation(contentID: contentID, onReady: onReady)
        }
    }

    /// Places every quad for a window `width` x `height` metres.
    private func write(width: Float, height: Float, depthScale: Float) {
        guard let scene, let mesh else { return }
        layoutKey = SIMD3(Int((width * 10_000).rounded()), Int((height * 10_000).rounded()), Int((depthScale * 1000).rounded()))
        let D = Self.eyeDistance
        let relief = RAVEPlatePhotoView.visionOSDepthSpan(widthMeters: width) * depthScale
        let cx = (width / 2) / (max(scene.slopeX, 1e-4) * D)
        let cy = (height / 2) / (max(scene.slopeY, 1e-4) * D)
        let invNear = 1 / max(scene.nearDepth, 1e-3)
        let invFar = 1 / max(scene.farDepth, scene.nearDepth * 1.01)
        let span = max(invNear - invFar, 1e-6)
        let maxK = Self.maxSigmas
        let inset = Self.nearInset
        var maxReach: Float = 0
        mesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
            guard let base = raw.baseAddress else { return }
            scene.splats.withUnsafeBufferPointer { splats in
                for i in 0..<splats.count {
                    let s = splats[i]
                    let c = s.center
                    let z = max(c.z, 1e-3)
                    // How far behind the glass, from inverse depth (clamped a little past the percentiles).
                    let tRaw = (invNear - 1 / z) / span
                    let t = min(max(tRaw, -0.1), 1.2)
                    let d = max(t, 0) * relief
                    let dPrime: Float = (tRaw > -0.1 && tRaw < 1.2) ? relief / (z * z * span) : 0
                    let L = D + d
                    let sx = c.x / z, sy = c.y / z
                    let center = SIMD3<Float>(cx * sx * L, -cy * sy * L, -d - inset)
                    // The map's Jacobian, so each quad keeps its shape where it lands.
                    let dLz = dPrime / z - L / (z * z)
                    func map(_ a: SIMD3<Float>) -> SIMD3<Float> {
                        SIMD3(cx * (L / z * a.x + c.x * dLz * a.z),
                              -cy * (L / z * a.y + c.y * dLz * a.z),
                              -dPrime * a.z)
                    }
                    let alpha = Float(s.rgba.w) / 255
                    // Shrink the quad extent for lower-opacity splats so invisible tails cost no fill.
                    let k = min(maxK, sqrt(max(0.5, 2.0 * log(max(alpha, 0.03) / 0.03))))
                    let A = map(s.axisA) * k, B = map(s.axisB) * k
                    let hr = Float16(Self.linear[Int(s.rgba.x)])
                    let hg = Float16(Self.linear[Int(s.rgba.y)])
                    let hb = Float16(Self.linear[Int(s.rgba.z)])
                    let ha = Float16(alpha)
                    let hk = Float16(k)
                    let hnk = Float16(-k)
                    var byteOff = i * 4 * Self.stride
                    for (su, sv, hu, hv) in [(Float(-1), Float(-1), hnk, hnk),
                                             (1, -1, hk, hnk),
                                             (-1, 1, hnk, hk),
                                             (1, 1, hk, hk)] {
                        let p = center + A * su + B * sv
                        base.storeBytes(of: p.x, toByteOffset: byteOff, as: Float.self)
                        base.storeBytes(of: p.y, toByteOffset: byteOff + 4, as: Float.self)
                        base.storeBytes(of: p.z, toByteOffset: byteOff + 8, as: Float.self)
                        base.storeBytes(of: hu, toByteOffset: byteOff + 12, as: Float16.self)
                        base.storeBytes(of: hv, toByteOffset: byteOff + 14, as: Float16.self)
                        base.storeBytes(of: hr, toByteOffset: byteOff + 16, as: Float16.self)
                        base.storeBytes(of: hg, toByteOffset: byteOff + 18, as: Float16.self)
                        base.storeBytes(of: hb, toByteOffset: byteOff + 20, as: Float16.self)
                        base.storeBytes(of: ha, toByteOffset: byteOff + 22, as: Float16.self)
                        byteOff += Self.stride
                    }
                    maxReach = max(maxReach, abs(center.x), abs(center.y))
                }
            }
        }
        let half = max(maxReach, width, height) + 0.1
        mesh.parts.replaceAll([LowLevelMesh.Part(indexCount: scene.splats.count * 6, topology: .triangle,
                                                 bounds: BoundingBox(min: SIMD3(-half, -half, -relief - 0.5),
                                                                     max: SIMD3(half, half, 0.1)))])
        hasWrittenMesh = true
    }
}

/// Unlit and blended: linear colour from uv1 (R, G) and uv2 (B, A), the same on all four vertices of a
/// quad, opacity A * exp(-|uv0|^2 / 2) with uv0 in standard deviations. (Colour packed into one
/// float2 as R*256+G came out as noise in the shader, which holed solid areas, 2026-12-20.)
@available(visionOS 2.0, *)
@MainActor
enum RAVESplatMaterial {
    private static var loaded: ShaderGraphMaterial?

    static func make() async throws -> ShaderGraphMaterial {
        if let loaded { return loaded }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("RAVESplat", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Splat.usda")
        try usda.write(to: url, atomically: true, encoding: .utf8)
        var material = try await ShaderGraphMaterial(named: "/Root/Splat", from: url)
        material.faceCulling = .none
        // Drawn far to near by index, so blending is right without depth. With depth written, a nearer
        // quad's depth hid the splats drawn after it that belonged in front of it: solid areas came out
        // with holes showing the layer behind (Mac render of the same mesh and material, 2026-12-20).
        material.writesDepth = false
        material.readsDepth = false
        loaded = material
        return material
    }

    private static func node(_ name: String, _ id: String, _ body: String) -> String {
        """
                def Shader "\(name)"
                {
                    uniform token info:id = "\(id)"
        \(body)
                }

        """
    }

    private static let p = "/Root/Splat/"
    private static let usda: String = {
        var nodes = ""
        nodes += node("Surface", "ND_realitykit_unlit_surfaceshader", """
                    bool inputs:applyPostProcessToneMap = false
                    color3f inputs:color.connect = <\(p)Colour.outputs:out>
                    float inputs:opacity.connect = <\(p)Opacity.outputs:out>
                    token outputs:out
        """)
        nodes += node("Gauss", "ND_texcoord_vector2", """
                    int inputs:index = 0
                    float2 outputs:out
        """)
        for (name, index) in [("RG", 1), ("BA", 2)] {
            nodes += node(name, "ND_texcoord_vector2", """
                    int inputs:index = \(index)
                    float2 outputs:out
            """)
        }
        nodes += node("R2", "ND_dotproduct_vector2", """
                    float2 inputs:in1.connect = <\(p)Gauss.outputs:out>
                    float2 inputs:in2.connect = <\(p)Gauss.outputs:out>
                    float outputs:out
        """)
        nodes += node("Half", "ND_multiply_float", """
                    float inputs:in1.connect = <\(p)R2.outputs:out>
                    float inputs:in2 = -0.5
                    float outputs:out
        """)
        nodes += node("Falloff", "ND_exp_float", """
                    float inputs:in.connect = <\(p)Half.outputs:out>
                    float outputs:out
        """)
        for name in ["RG", "BA"] {
            nodes += node("Split\(name)", "ND_separate2_vector2", """
                    float2 inputs:in.connect = <\(p)\(name).outputs:out>
                    float outputs:outx
                    float outputs:outy
            """)
        }
        nodes += node("Colour", "ND_combine3_color3", """
                    float inputs:in1.connect = <\(p)SplitRG.outputs:outx>
                    float inputs:in2.connect = <\(p)SplitRG.outputs:outy>
                    float inputs:in3.connect = <\(p)SplitBA.outputs:outx>
                    color3f outputs:out
        """)
        nodes += node("Opacity", "ND_multiply_float", """
                    float inputs:in1.connect = <\(p)SplitBA.outputs:outy>
                    float inputs:in2.connect = <\(p)Falloff.outputs:out>
                    float outputs:out
        """)
        return """
        #usda 1.0
        (
            defaultPrim = "Root"
            metersPerUnit = 1
            upAxis = "Y"
        )

        def Xform "Root"
        {
            def Material "Splat"
            {
                prepend token outputs:mtlx:surface.connect = <\(p)Surface.outputs:out>
                token outputs:realitykit:vertex

        \(nodes)    }
        }
        """
    }()
}
#endif
