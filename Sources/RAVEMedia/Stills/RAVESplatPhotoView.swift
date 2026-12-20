#if os(visionOS)
import CoreGraphics
import RealityKit
import simd
import SwiftUI
import VergenceApple
import VergenceCore

/// How `RAVESplatPhotoView` combines the full-resolution source photo with SHARP's 3D Gaussians.
public enum RAVESplatPresentationMode: Int, Hashable, Sendable {
    /// Opaque full-resolution photo mesh driven by an external depth map (DAv2 / DepthPro2) aligned
    /// to SHARP's metric depth, with SHARP's 3D Gaussians filling disocclusions behind it. Falls
    /// back to `.hybridSharpDepth` when no external depth map is provided.
    case hybridDepthMap = 0
    /// Opaque full-resolution photo mesh driven by SHARP's own front depth grid, with SHARP's 3D
    /// Gaussians filling disocclusions behind it.
    case hybridSharpDepth = 1
    /// Optimized SHARP 3D Gaussians only (no front photo mesh).
    case splatsOnly = 2
}

/// AI 3D for a still as 3D Gaussians (VergenceCore's `GaussianSplatScene`, made from the picture by
/// SHARP on a Compute Assist host), optionally layered behind an opaque full-resolution depth-displaced
/// photo mesh so visible surfaces retain native photo sharpness (and HDR headroom) while SHARP's
/// Gaussians fill disocclusions cleanly in 3D when the wearer moves their head.
///
/// Head tracking gives the parallax: both meshes sit as real geometry behind the window glass inside
/// a portal world (as `RAVEPlatePhotoView`), so the window's ~10 cm back clip never cuts them.
@available(visionOS 2.0, *)
public struct RAVESplatPhotoView: View {
    let scene: GaussianSplatScene
    let contentID: AnyHashable
    let frontImage: CGImage?
    let frontHeadroom: Float
    let frontDepth: StillDepthMap?
    let mode: RAVESplatPresentationMode
    let cornerRadius: CGFloat
    let depthScale: Float
    let budget: Int
    let onReady: () -> Void

    @Environment(\.physicalMetrics) private var metrics
    @State private var rig = RAVESplatRig()

    public init(
        scene: GaussianSplatScene,
        contentID: AnyHashable,
        frontImage: CGImage? = nil,
        frontHeadroom: Float = 1,
        frontDepth: StillDepthMap? = nil,
        mode: RAVESplatPresentationMode = .hybridDepthMap,
        cornerRadius: CGFloat = 0,
        depthScale: Float = 1.5,
        budget: Int = 220_000,
        onReady: @escaping () -> Void = {}
    ) {
        self.scene = scene
        self.contentID = contentID
        self.frontImage = frontImage
        self.frontHeadroom = frontHeadroom
        self.frontDepth = frontDepth
        self.mode = mode
        self.cornerRadius = cornerRadius
        self.depthScale = depthScale
        self.budget = budget
        self.onReady = onReady
    }

    /// Compiles and caches the splat and front-photo ShaderGraphMaterials ahead of first use so
    /// opening the first AI 3D photo does not stall or flash while the USDA shaders compile.
    @MainActor
    public static func prewarm() {
        Task {
            _ = try? await RAVESplatMaterial.make(readsDepth: true)
            _ = try? await RAVESplatMaterial.make(readsDepth: false)
            _ = try? await RAVESplatPhotoMaterial.template()
        }
    }

    public var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let taskKey = TaskKey(
                content: contentID,
                budget: budget,
                mode: mode,
                hasFrontImage: frontImage != nil,
                frontDepthID: frontDepth?.id
            )
            RealityView { content in
                rig.portalWorld.components.set(WorldComponent())
                if rig.photoEntity.parent !== rig.portalWorld { rig.portalWorld.addChild(rig.photoEntity) }
                if rig.splats.parent !== rig.portalWorld { rig.portalWorld.addChild(rig.splats) }
                rig.portalPlane.components.set(PortalComponent(target: rig.portalWorld))
                rig.portalPlane.isEnabled = rig.isReadyFor(taskKey)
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
            .task(id: taskKey) {
                await rig.build(
                    scene,
                    frontImage: frontImage,
                    frontHeadroom: frontHeadroom,
                    frontDepth: frontDepth,
                    mode: mode,
                    key: taskKey,
                    budget: budget,
                    onReady: onReady
                )
            }
        }
        .allowsHitTesting(false)
    }
}

fileprivate struct TaskKey: Hashable {
    let content: AnyHashable
    let budget: Int
    let mode: RAVESplatPresentationMode
    let hasFrontImage: Bool
    let frontDepthID: UUID?
}

/// CPU-prepared data for a hybrid or splats-only build (computed off the main actor).
private struct PreparedSplatPayload: Sendable {
    let splatScene: GaussianSplatScene
    let frontDepthGrid: [Float]?
    let frontGridW: Int
    let frontGridH: Int
    let frontIndices: [UInt32]
    let isHybrid: Bool
}

@available(visionOS 2.0, *)
@MainActor @Observable
final class RAVESplatRig {
    @ObservationIgnored let portalWorld = Entity()
    @ObservationIgnored let portalPlane = ModelEntity()
    @ObservationIgnored let photoEntity = ModelEntity()
    @ObservationIgnored let splats = ModelEntity()
    @ObservationIgnored private var payload: PreparedSplatPayload?
    @ObservationIgnored private var photoMesh: LowLevelMesh?
    @ObservationIgnored private var splatMesh: LowLevelMesh?
    @ObservationIgnored private var planeKey = SIMD3<Int>(-1, -1, -1)
    @ObservationIgnored private var layoutKey = SIMD3<Int>(-1, -1, -1)
    @ObservationIgnored private var size = SIMD3<Float>(0, 0, 0)
    @ObservationIgnored private var readyKey: TaskKey?
    @ObservationIgnored private var hasWrittenMesh = false
    @ObservationIgnored private var pendingKey: TaskKey?
    @ObservationIgnored private var pendingOnReady: (() -> Void)?
    private(set) var built = 0

    /// Maximum quad half-extent in standard deviations (per-splat sigma shrinks for lower alpha).
    static let maxSigmas: Float = 2.0
    /// The plates' nominal eye distance, so both AI 3D views agree.
    static let eyeDistance: Float = RAVEPlatePhotoView.portalPerspectiveDistance
    static let nearInset: Float = RAVEPlatePhotoView.portalNearInset
    /// Small offset behind the opaque photo mesh in hybrid mode so splats never z-fight with it.
    static let hybridSplatZBias: Float = 0.0025
    /// Compact splat vertex layout: Float3 position (12 B) + 3 × Float16x2 UVs (12 B) = 24 B/vertex.
    static let splatStride = 24
    /// Photo mesh vertex layout: Float3 position (12 B) + Float2 uv0 (8 B) = 20 B/vertex.
    static let photoStride = 20
    /// Relative depth ratio across a photo-mesh quad above which triangles are omitted to avoid stretching.
    nonisolated static let discontinuityCutRatio: Float = 1.045
    /// sRGB byte to linear light: an unlit colour is linear, and the display encodes it again.
    static let linear: [Float] = (0..<256).map { v in
        let c = Float(v) / 255
        return c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4)
    }

    fileprivate func isReadyFor(_ key: TaskKey) -> Bool {
        readyKey == key && hasWrittenMesh && (splats.model != nil || photoEntity.model != nil)
    }

    private nonisolated static func prepare(
        source: GaussianSplatScene,
        frontDepth: StillDepthMap?,
        mode: RAVESplatPresentationMode,
        hasFrontImage: Bool,
        budget: Int
    ) -> PreparedSplatPayload {
        let useHybrid = hasFrontImage && mode != .splatsOnly
        guard useHybrid else {
            let opt = budget > 0 ? source.optimized(targetBudget: budget) : source
            return PreparedSplatPayload(
                splatScene: opt, frontDepthGrid: nil, frontGridW: 0, frontGridH: 0,
                frontIndices: [], isHybrid: false
            )
        }

        let aspect = Float(max(source.sourceWidth, 1)) / Float(max(source.sourceHeight, 1))
        let gridW = 384
        let gridH = max(96, Int((Float(gridW) / max(aspect, 0.2)).rounded()))

        let depthGrid: [Float]
        if mode == .hybridDepthMap, let frontDepth {
            let norm = frontDepth.preciseValues ?? frontDepth.values.map { Float($0) / 255 }
            depthGrid = source.alignNormalizedInverseDepth(
                norm, sourceWidth: frontDepth.width, sourceHeight: frontDepth.height,
                gridWidth: gridW, gridHeight: gridH
            )
        } else {
            depthGrid = source.frontDepthGrid(width: gridW, height: gridH)
        }

        // Build opaque front-photo indices, omitting quads that cross a depth discontinuity.
        var cutCell = [Bool](repeating: false, count: gridW * gridH)
        var indices = [UInt32]()
        indices.reserveCapacity((gridW - 1) * (gridH - 1) * 6)
        let cutRatio = Self.discontinuityCutRatio

        for gy in 0..<(gridH - 1) {
            for gx in 0..<(gridW - 1) {
                let i00 = gy * gridW + gx
                let i10 = i00 + 1
                let i01 = i00 + gridW
                let i11 = i01 + 1
                let z00 = depthGrid[i00], z10 = depthGrid[i10], z01 = depthGrid[i01], z11 = depthGrid[i11]
                let zMin = min(min(z00, z10), min(z01, z11))
                let zMax = max(max(z00, z10), max(z01, z11))
                if zMax / max(zMin, 1e-4) > cutRatio {
                    cutCell[i00] = true; cutCell[i10] = true; cutCell[i01] = true; cutCell[i11] = true
                    continue
                }
                indices.append(UInt32(i00)); indices.append(UInt32(i01)); indices.append(UInt32(i10))
                indices.append(UInt32(i10)); indices.append(UInt32(i01)); indices.append(UInt32(i11))
            }
        }

        // Dilate cut cells to mark disocclusion zones where SHARP splats fill uncovered regions.
        var disocc = cutCell
        let dilateR = max(6, gridW / 32)
        for y in 0..<gridH {
            for x in 0..<gridW where cutCell[y * gridW + x] {
                let y0 = max(0, y - dilateR), y1 = min(gridH - 1, y + dilateR)
                let x0 = max(0, x - dilateR), x1 = min(gridW - 1, x + dilateR)
                for ny in y0...y1 {
                    let row = ny * gridW
                    for nx in x0...x1 { disocc[row + nx] = true }
                }
            }
        }

        // Keep only disocclusion-zone and behind-front splats, with gentler optimization so
        // revealed background stays crisp (hardware Early-Z culls occluded fragments for free).
        let filtered = source.disocclusionSplats(
            depthGrid: depthGrid, disocclusionMask: disocc, gridWidth: gridW, gridHeight: gridH
        )
        let opt = budget > 0
            ? filtered.optimized(targetBudget: budget, spacingFactor: 1.15, smoothPasses: 2, colorTolerance: 10.0)
            : filtered

        return PreparedSplatPayload(
            splatScene: opt, frontDepthGrid: depthGrid, frontGridW: gridW, frontGridH: gridH,
            frontIndices: indices, isHybrid: true
        )
    }

    fileprivate func build(
        _ source: GaussianSplatScene,
        frontImage: CGImage?,
        frontHeadroom: Float,
        frontDepth: StillDepthMap?,
        mode: RAVESplatPresentationMode,
        key: TaskKey,
        budget: Int,
        onReady: @escaping () -> Void
    ) async {
        // Keep the portal hidden while rebuilding so an empty portal world or uncompiled material
        // never flashes black tiles over the 2D photo.
        portalPlane.isEnabled = false
        readyKey = nil
        hasWrittenMesh = false
        pendingKey = key
        pendingOnReady = nil

        let hasFrontImage = frontImage != nil
        let prepared = await Task.detached(priority: .userInitiated) {
            Self.prepare(source: source, frontDepth: frontDepth, mode: mode, hasFrontImage: hasFrontImage, budget: budget)
        }.value
        guard !Task.isCancelled else { return }

        self.payload = prepared
        self.photoMesh = nil
        self.splatMesh = nil
        self.photoEntity.model = nil
        self.splats.model = nil

        // Build photo LowLevelMesh if hybrid mode is active.
        if prepared.isHybrid, !prepared.frontIndices.isEmpty {
            var pDesc = LowLevelMesh.Descriptor()
            pDesc.vertexAttributes = [
                .init(semantic: .position, format: .float3, offset: 0),
                .init(semantic: .uv0, format: .float2, offset: 12),
            ]
            pDesc.vertexLayouts = [.init(bufferIndex: 0, bufferStride: Self.photoStride)]
            pDesc.vertexCapacity = prepared.frontGridW * prepared.frontGridH
            pDesc.indexCapacity = prepared.frontIndices.count
            pDesc.indexType = .uint32
            if let pMesh = try? LowLevelMesh(descriptor: pDesc) {
                pMesh.withUnsafeMutableIndices { raw in
                    let dst = raw.bindMemory(to: UInt32.self)
                    prepared.frontIndices.withUnsafeBufferPointer { src in
                        guard let base = src.baseAddress, let out = dst.baseAddress else { return }
                        out.update(from: base, count: src.count)
                    }
                }
                self.photoMesh = pMesh
            }
        }

        // Build splat LowLevelMesh.
        let count = prepared.splatScene.splats.count
        if count > 0 {
            var sDesc = LowLevelMesh.Descriptor()
            sDesc.vertexAttributes = [
                .init(semantic: .position, format: .float3, offset: 0),
                .init(semantic: .uv0, format: .half2, offset: 12),
                .init(semantic: .uv1, format: .half2, offset: 16),
                .init(semantic: .uv2, format: .half2, offset: 20),
            ]
            sDesc.vertexLayouts = [.init(bufferIndex: 0, bufferStride: Self.splatStride)]
            sDesc.vertexCapacity = count * 4
            sDesc.indexCapacity = count * 6
            sDesc.indexType = .uint32
            if let sMesh = try? LowLevelMesh(descriptor: sDesc) {
                sMesh.withUnsafeMutableIndices { raw in
                    let indices = raw.bindMemory(to: UInt32.self)
                    for i in 0..<count {
                        let v = UInt32(i * 4), o = i * 6
                        indices[o] = v; indices[o + 1] = v + 1; indices[o + 2] = v + 2
                        indices[o + 3] = v + 2; indices[o + 4] = v + 1; indices[o + 5] = v + 3
                    }
                }
                self.splatMesh = sMesh
            }
        }

        layoutKey = SIMD3(-1, -1, -1)
        if size.x > 0 {
            write(width: size.x, height: size.y, depthScale: size.z)
        }

        // Attach photo entity (hybrid mode).
        if prepared.isHybrid, let pMesh = self.photoMesh, let frontImage {
            let options = TextureResource.CreateOptions(semantic: frontHeadroom > 1 ? .hdrColor : .color)
            guard let pResource = try? await MeshResource(from: pMesh),
                  let tex = try? await TextureResource(image: frontImage, options: options),
                  let pMaterial = try? await RAVESplatPhotoMaterial.make(texture: tex),
                  !Task.isCancelled else { return }
            photoEntity.model = ModelComponent(mesh: pResource, materials: [pMaterial])
        }

        // Attach splat entity (readsDepth = true in hybrid mode so hardware Early-Z culls occluded splats).
        if let sMesh = self.splatMesh {
            guard let sResource = try? await MeshResource(from: sMesh),
                  let sMaterial = try? await RAVESplatMaterial.make(readsDepth: prepared.isHybrid),
                  !Task.isCancelled else { return }
            splats.model = ModelComponent(mesh: sResource, materials: [sMaterial])
        }
        built += 1

        if hasWrittenMesh, portalPlane.model != nil {
            finishPresentation(key: key, onReady: onReady)
        } else {
            pendingOnReady = onReady
        }
    }

    private func finishPresentation(key: TaskKey, onReady: @escaping () -> Void) {
        readyKey = key
        portalPlane.isEnabled = true
        // Let the render server present at least one frame of the populated portal before the
        // host view fades out the 2D photo underneath.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(40))
            guard let self, self.readyKey == key else { return }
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
        if sizeKey != layoutKey, payload != nil {
            write(width: width, height: height, depthScale: depthScale)
        }
        if let onReady = pendingOnReady, let taskKey = pendingKey, hasWrittenMesh,
           (splats.model != nil || photoEntity.model != nil) {
            pendingOnReady = nil
            finishPresentation(key: taskKey, onReady: onReady)
        }
    }

    /// Places the front photo mesh (if hybrid) and every splat quad for a window `width` × `height` metres.
    private func write(width: Float, height: Float, depthScale: Float) {
        guard let payload else { return }
        layoutKey = SIMD3(Int((width * 10_000).rounded()), Int((height * 10_000).rounded()), Int((depthScale * 1000).rounded()))
        let scene = payload.splatScene
        let D = Self.eyeDistance
        let relief = RAVEPlatePhotoView.visionOSDepthSpan(widthMeters: width) * depthScale
        let invNear = 1 / max(scene.nearDepth, 1e-3)
        let invFar = 1 / max(scene.farDepth, scene.nearDepth * 1.01)
        let span = max(invNear - invFar, 1e-6)
        let inset = Self.nearInset

        // 1. Write opaque front photo mesh vertices (hybrid mode).
        if let pMesh = self.photoMesh, let depthGrid = payload.frontDepthGrid {
            let gridW = payload.frontGridW
            let gridH = payload.frontGridH
            var maxReach: Float = 0
            pMesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
                let out = raw.bindMemory(to: Float.self)
                depthGrid.withUnsafeBufferPointer { depths in
                    for gy in 0..<gridH {
                        let fy = Float(gy) / Float(gridH - 1)
                        let syNorm = fy * 2 - 1
                        let uvY = 1.0 - fy
                        let row = gy * gridW
                        for gx in 0..<gridW {
                            let fx = Float(gx) / Float(gridW - 1)
                            let sxNorm = fx * 2 - 1
                            let i = row + gx
                            let z = max(depths[i], 1e-3)
                            let tRaw = (invNear - 1 / z) / span
                            let t = min(max(tRaw, -0.1), 1.2)
                            let d = max(t, 0) * relief
                            let L = D + d
                            let px = (width * 0.5) * sxNorm * (L / D)
                            let py = -(height * 0.5) * syNorm * (L / D)
                            let pz = -d - inset
                            let o = i * 5
                            out[o] = px; out[o + 1] = py; out[o + 2] = pz
                            out[o + 3] = fx; out[o + 4] = uvY
                            maxReach = max(maxReach, abs(px), abs(py))
                        }
                    }
                }
            }
            let half = max(maxReach, width, height) + 0.1
            pMesh.parts.replaceAll([LowLevelMesh.Part(indexCount: payload.frontIndices.count, topology: .triangle,
                                                      bounds: BoundingBox(min: SIMD3(-half, -half, -relief - 0.5),
                                                                          max: SIMD3(half, half, 0.1)))])
        }

        // 2. Write splat quad vertices (slightly behind the photo mesh in hybrid mode).
        if let sMesh = self.splatMesh {
            let cx = (width / 2) / (max(scene.slopeX, 1e-4) * D)
            let cy = (height / 2) / (max(scene.slopeY, 1e-4) * D)
            let maxK = Self.maxSigmas
            let splatInset = inset + (payload.isHybrid ? Self.hybridSplatZBias : 0)
            var maxReach: Float = 0
            sMesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
                guard let base = raw.baseAddress else { return }
                scene.splats.withUnsafeBufferPointer { splats in
                    for i in 0..<splats.count {
                        let s = splats[i]
                        let c = s.center
                        let z = max(c.z, 1e-3)
                        let tRaw = (invNear - 1 / z) / span
                        let t = min(max(tRaw, -0.1), 1.2)
                        let d = max(t, 0) * relief
                        let dPrime: Float = (tRaw > -0.1 && tRaw < 1.2) ? relief / (z * z * span) : 0
                        let L = D + d
                        let sx = c.x / z, sy = c.y / z
                        let center = SIMD3<Float>(cx * sx * L, -cy * sy * L, -d - splatInset)
                        let dLz = dPrime / z - L / (z * z)
                        func map(_ a: SIMD3<Float>) -> SIMD3<Float> {
                            SIMD3(cx * (L / z * a.x + c.x * dLz * a.z),
                                  -cy * (L / z * a.y + c.y * dLz * a.z),
                                  -dPrime * a.z)
                        }
                        let alpha = Float(s.rgba.w) / 255
                        let k = min(maxK, sqrt(max(0.5, 2.0 * log(max(alpha, 0.03) / 0.03))))
                        let A = map(s.axisA) * k, B = map(s.axisB) * k
                        let hr = Float16(Self.linear[Int(s.rgba.x)])
                        let hg = Float16(Self.linear[Int(s.rgba.y)])
                        let hb = Float16(Self.linear[Int(s.rgba.z)])
                        let ha = Float16(alpha)
                        let hk = Float16(k)
                        let hnk = Float16(-k)
                        var byteOff = i * 4 * Self.splatStride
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
                            byteOff += Self.splatStride
                        }
                        maxReach = max(maxReach, abs(center.x), abs(center.y))
                    }
                }
            }
            let half = max(maxReach, width, height) + 0.1
            sMesh.parts.replaceAll([LowLevelMesh.Part(indexCount: scene.splats.count * 6, topology: .triangle,
                                                      bounds: BoundingBox(min: SIMD3(-half, -half, -relief - 0.5),
                                                                          max: SIMD3(half, half, 0.1)))])
        }
        hasWrittenMesh = true
    }
}

/// Unlit opaque photo material with `applyPostProcessToneMap = false` so SDR and HDR photos match
/// the flat 2D view and the SHARP splats behind them with zero tone-map seam.
@available(visionOS 2.0, *)
@MainActor
enum RAVESplatPhotoMaterial {
    private static var loaded: ShaderGraphMaterial?

    static func template() async throws -> ShaderGraphMaterial {
        if let loaded { return loaded }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("RAVESplat", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Photo.usda")
        try usda.write(to: url, atomically: true, encoding: .utf8)
        var material = try await ShaderGraphMaterial(named: "/Root/Photo", from: url)
        material.faceCulling = .none
        loaded = material
        return material
    }

    static func make(texture: TextureResource) async throws -> ShaderGraphMaterial {
        var material = try await template()
        try material.setParameter(name: "photo", value: .textureResource(texture))
        return material
    }

    private static let usda: String = """
    #usda 1.0
    (
        defaultPrim = "Root"
        metersPerUnit = 1
        upAxis = "Y"
    )

    def Xform "Root"
    {
        def Material "Photo"
        {
            asset inputs:photo
            prepend token outputs:mtlx:surface.connect = </Root/Photo/Surface.outputs:out>
            token outputs:realitykit:vertex

            def Shader "Surface"
            {
                uniform token info:id = "ND_realitykit_unlit_surfaceshader"
                bool inputs:applyPostProcessToneMap = false
                color3f inputs:color.connect = </Root/Photo/Sample.outputs:out>
                token outputs:out
            }

            def Shader "Sample"
            {
                uniform token info:id = "ND_image_color3"
                asset inputs:file.connect = </Root/Photo.inputs:photo>
                string inputs:uaddressmode = "clamp"
                string inputs:vaddressmode = "clamp"
                color3f outputs:out
            }
        }
    }
    """
}

/// Unlit and blended: linear colour from uv1 (R, G) and uv2 (B, A), the same on all four vertices of a
/// quad, opacity A * exp(-|uv0|^2 / 2) with uv0 in standard deviations. (Colour packed into one
/// float2 as R*256+G came out as noise in the shader, which holed solid areas, 2026-12-20.)
@available(visionOS 2.0, *)
@MainActor
enum RAVESplatMaterial {
    private static var loadedDepthRead: ShaderGraphMaterial?
    private static var loadedNoDepth: ShaderGraphMaterial?

    static func make(readsDepth: Bool = false) async throws -> ShaderGraphMaterial {
        if readsDepth, let loadedDepthRead { return loadedDepthRead }
        if !readsDepth, let loadedNoDepth { return loadedNoDepth }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("RAVESplat", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Splat.usda")
        try usda.write(to: url, atomically: true, encoding: .utf8)
        var material = try await ShaderGraphMaterial(named: "/Root/Splat", from: url)
        material.faceCulling = .none
        // Drawn far to near by index, so blending is right without writing depth. In hybrid mode,
        // readsDepth = true lets hardware Early-Z cull every splat pixel occluded by the opaque
        // front photo mesh.
        material.writesDepth = false
        material.readsDepth = readsDepth
        if readsDepth { loadedDepthRead = material } else { loadedNoDepth = material }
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
