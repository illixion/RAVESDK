import CoreGraphics
import Foundation
import ImageIO
import Metal
import Testing
import UniformTypeIdentifiers
@testable import RAVEMedia
@testable import RAVEMediaCore
import VergenceApple
import VergenceCore

/// Quantitative comparison harness for AI 3D photo depth on visionOS:
/// compares the pre-refactor stereo warp (`RAVEStereoPhotoView` / `StillStereoRenderer`)
/// against the portal-based depth-plate renderer (`RAVEPlateGenerator` / `RAVEPlatePhotoView`).
@Suite("AI 3D Photo Depth Harness")
struct AI3DPhotoDepthHarnessTests {
    /// Synthetic scene: 256×144 image with a near red square (depth = 1.0)
    /// over a far blue background (depth = 0.0), plus a mid-depth green band (depth = 0.5).
    static func syntheticScene(width w: Int = 256, height h: Int = 144) throws -> (image: CGImage, depth: StillDepthMap) {
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        var depth = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let near = (96..<160).contains(x) && (40..<104).contains(y)
                let mid = !near && (40..<216).contains(x) && (20..<124).contains(y)
                rgba[i * 4] = near ? 255 : 0
                rgba[i * 4 + 1] = mid ? 255 : 0
                rgba[i * 4 + 2] = (!near && !mid) ? 255 : 0
                rgba[i * 4 + 3] = 255
                depth[i] = near ? 1.0 : (mid ? 0.5 : 0.0)
            }
        }
        let provider = try #require(CGDataProvider(data: Data(rgba) as CFData))
        let image = try #require(CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        return (image, StillDepthMap(width: w, height: h, normalizedValues: depth))
    }

    @Test func portalPlateNegativeDepthMatchesStereoPhotoView() async throws {
        let (image, depth) = try Self.syntheticScene()
        // Typical visionOS photo window: 1280×720 pt (~0.941 m × 0.529 m at 1360 pt/m).
        let ptPerMeter: Double = 1360.0
        let windowWpt: Double = 1280.0
        let widthMeters = windowWpt / ptPerMeter
        let viewingDistance: Double = 2.0
        let ipd: Double = 0.064

        // 1) Pre-refactor RAVEStereoPhotoView (StillStereoRenderer):
        let strength = Pseudo3DSettings.default.depthStrength / max(widthMeters, 1.0)
        let stereoDisparityMeters = 2.0 * strength * widthMeters
        let stereoPerceivedDepthBehindMeters = viewingDistance * stereoDisparityMeters / (ipd - stereoDisparityMeters)

        // 2) Portal-based RAVEPlatePhotoView (matching `RAVEPlatePhotoView.visionOSDepthSpan`):
        let output = try await RAVEPlateGenerator.generate(image: image, depth: depth, forceClassical: true)
        let depthSpan: Float = 0.2
        let nearInset: Double = 0.002
        let clampedWidth = min(max(widthMeters, 0.2), 1.0)
        let targetDisparity = 2.0 * Pseudo3DSettings.default.depthStrength * clampedWidth
        let spanMeters = viewingDistance * targetDisparity / max(ipd - targetDisparity, 0.01)
        let scaleZ = spanMeters / Double(depthSpan)
        let rootPosZ = -spanMeters / 2.0 - nearInset

        var overallMinZ = Double.infinity
        var overallMaxZ = -Double.infinity
        for plate in output.plates.plates {
            for i in 0..<(output.plates.width * output.plates.height) where plate.rgba[i * 4 + 3] > 127 {
                let localZ = (Double(plate.depth[i]) - 0.5) * Double(depthSpan)
                let sceneZ = localZ * scaleZ + rootPosZ
                overallMinZ = min(overallMinZ, sceneZ)
                overallMaxZ = max(overallMaxZ, sceneZ)
            }
        }
        let plateTotalSpanMeters = overallMaxZ - overallMinZ
        let plateDisparityMeters = ipd * plateTotalSpanMeters / (viewingDistance + plateTotalSpanMeters)

        // Nearest content sits just behind the portal plane (never protruding forward over ornaments).
        #expect(overallMaxZ < 0)
        #expect(overallMaxZ > -0.01)
        // Far content recesses deeply behind the window glass, matching RAVEStereoPhotoView (~61.5 cm).
        #expect(overallMinZ < -0.50)
        #expect(abs(plateTotalSpanMeters - stereoPerceivedDepthBehindMeters) < 0.02)
        #expect(abs(plateDisparityMeters - stereoDisparityMeters) < 0.0005)
    }

    /// Multi-angle visual & quantitative inspection harness on real photos.
    /// Run with: `PLATE_INSPECT_DIR=/path/to/photos swift test --filter inspectPhotosMultiAngle`
    @Test func inspectPhotosMultiAngle() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PLATE_INSPECT_DIR"], !dir.isEmpty else { return }
        let outDir = ProcessInfo.processInfo.environment["PLATE_INSPECT_OUT"] ?? (dir + "/out")
        let fm = FileManager.default
        try fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let role: DepthModelRole = CoreMLDepthProvider.hasAvailableModel(role: .preprocess) ? .preprocess : .realtime
        let provider = try #require(CoreMLDepthProvider(device: device, role: role))

        let useLama = ProcessInfo.processInfo.environment["PLATE_INSPECT_LAMA"] == "1"
        if useLama && !RAVEInpaintModel.isInstalled {
            try await RAVEInpaintModel.install()
        }

        let files = try fm.contentsOfDirectory(atPath: dir)
            .filter { $0.hasSuffix(".jpg") || $0.hasSuffix(".jpeg") || $0.hasSuffix(".png") }
            .sorted()
        for file in files {
            let path = (dir as NSString).appendingPathComponent(file)
            let name = (file as NSString).deletingPathExtension
            guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(src, 0, nil),
                  let depth = provider.stillDepth(for: image, preservePrecision: true) else {
                print("INSPECT[\(name)]: failed to load or estimate depth")
                continue
            }
            var settings = RAVEPlateGenerator.Settings()
            settings.outputLongSide = 1024
            if useLama { settings.compute = .gpu }
            let output = try await RAVEPlateGenerator.generate(image: image, depth: depth, settings: settings, forceClassical: !useLama)
            let set = output.plates

            // Save depth map visualization
            Self.saveGrayPNG(depth.values, width: depth.width, height: depth.height,
                             to: (outDir as NSString).appendingPathComponent("\(name)_depth.png"))
            // Save individual plates contact sheet
            Self.savePlatesContactSheet(set, to: (outDir as NSString).appendingPathComponent("\(name)_plates.png"))
            // Render multi-angle 3D portal views (-18, -9, 0, +9, +18 deg yaw)
            Self.saveMultiAngleRender(set, anglesDeg: [-18, -9, 0, 9, 18],
                                      to: (outDir as NSString).appendingPathComponent("\(name)_angles.png"))

            // Quantitative metrics
            let metrics = Self.measureArtifacts(set: set, depth: depth)
            print("INSPECT[\(name)] compute=\(output.compute.rawValue) ms=\(Int(output.seconds * 1000)) plates=\(set.plates.count) size=\(set.width)x\(set.height) smoothSeams=\(metrics.smoothSeamPixels) tinyIslands=\(metrics.tinyIslands) totalFilled=\(metrics.totalFilled)")
        }
    }

    private struct ArtifactMetrics {
        let smoothSeamPixels: Int
        let tinyIslands: Int
        let totalFilled: Int
    }

    private static func measureArtifacts(set: DepthPlateSet, depth: StillDepthMap) -> ArtifactMetrics {
        let w = set.width, h = set.height, n = w * h
        let z = RAVEPlateGenerator.depthField(depth, width: w, height: h)
        var smoothSeams = 0
        var tinyIslands = 0
        let tinyThreshold = max(16, Int(Double(n) * 0.0025))
        var totalFilled = 0
        for (k, plate) in set.plates.enumerated() {
            totalFilled += plate.filledPixels
            guard k > 0 else { continue }
            var mask = [UInt8](repeating: 0, count: n)
            for i in 0..<n where plate.rgba[i * 4 + 3] >= 128 { mask[i] = 1 }
            // Count boundary pixels that lie on a smooth continuous depth surface (|grad z| < 0.025)
            for y in 1..<(h - 1) {
                for x in 1..<(w - 1) {
                    let i = y * w + x
                    guard mask[i] == 1 else { continue }
                    let isEdge = mask[i - 1] == 0 || mask[i + 1] == 0 || mask[i - w] == 0 || mask[i + w] == 0
                    if isEdge {
                        let gx = abs(z[i + 1] - z[i - 1]) * 0.5
                        let gy = abs(z[i + w] - z[i - w]) * 0.5
                        let grad = max(gx, gy)
                        if grad < 0.025 { smoothSeams += 1 }
                    }
                }
            }
            // Count disconnected tiny islands via BFS
            var visited = [Bool](repeating: false, count: n)
            var queue: [Int] = []
            for start in 0..<n where mask[start] == 1 && !visited[start] {
                visited[start] = true
                queue.removeAll(keepingCapacity: true)
                queue.append(start)
                var head = 0
                while head < queue.count {
                    let cur = queue[head]; head += 1
                    let cx = cur % w, cy = cur / w
                    if cx > 0 && mask[cur - 1] == 1 && !visited[cur - 1] { visited[cur - 1] = true; queue.append(cur - 1) }
                    if cx + 1 < w && mask[cur + 1] == 1 && !visited[cur + 1] { visited[cur + 1] = true; queue.append(cur + 1) }
                    if cy > 0 && mask[cur - w] == 1 && !visited[cur - w] { visited[cur - w] = true; queue.append(cur - w) }
                    if cy + 1 < h && mask[cur + w] == 1 && !visited[cur + w] { visited[cur + w] = true; queue.append(cur + w) }
                }
                if queue.count < tinyThreshold { tinyIslands += 1 }
            }
        }
        return ArtifactMetrics(smoothSeamPixels: smoothSeams, tinyIslands: tinyIslands, totalFilled: totalFilled)
    }

    private static func saveGrayPNG(_ gray: [UInt8], width w: Int, height h: Int, to path: String) {
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) {
            rgba[i * 4] = gray[i]; rgba[i * 4 + 1] = gray[i]; rgba[i * 4 + 2] = gray[i]
        }
        saveRGBAPNG(rgba, width: w, height: h, to: path)
    }

    private static func savePlatesContactSheet(_ set: DepthPlateSet, to path: String) {
        let cols = set.plates.count
        let tw = 320
        let th = max(1, Int((Double(tw) * Double(set.height) / Double(set.width)).rounded()))
        let outW = tw * cols
        var out = [UInt8](repeating: 255, count: outW * th * 4)
        for (k, plate) in set.plates.enumerated() {
            for y in 0..<th {
                let sy = min(y * set.height / th, set.height - 1)
                for x in 0..<tw {
                    let sx = min(x * set.width / tw, set.width - 1)
                    let si = (sy * set.width + sx) * 4
                    let di = (y * outW + k * tw + x) * 4
                    let a = Float(plate.rgba[si + 3]) / 255.0
                    let checker: Float = (((x / 8) + (y / 8)) % 2 == 0) ? 200 : 140
                    // plate.rgba is premultiplied
                    for c in 0..<3 {
                        let v = Float(plate.rgba[si + c]) + checker * (1 - a)
                        out[di + c] = UInt8(min(max(v + 0.5, 0), 255))
                    }
                    out[di + 3] = 255
                }
            }
        }
        saveRGBAPNG(out, width: outW, height: th, to: path)
    }

    /// Software z-buffered perspective renderer of the exact 3D portal plate meshes from multiple yaw angles.
    private static func saveMultiAngleRender(_ set: DepthPlateSet, anglesDeg: [Float], to path: String) {
        let vw = 480
        let vh = max(1, Int((Double(vw) * Double(set.height) / Double(set.width)).rounded()))
        let outW = vw * anglesDeg.count
        var out = [UInt8](repeating: 255, count: outW * vh * 4)

        let aspect = Float(set.width) / Float(set.height)
        let widthMeters: Float = 0.94
        let heightMeters: Float = widthMeters / aspect
        let depthSpan: Float = 0.2
        let nearInset: Float = 0.002
        let nominalDist: Float = 1.15
        let clampedWidth = min(max(widthMeters, 0.2), 1.0)
        let targetDisparity = Float(2.0 * Pseudo3DSettings.default.depthStrength) * clampedWidth
        let spanMeters = 2.0 * targetDisparity / max(0.064 - targetDisparity, 0.01)
        let zScale = spanMeters / depthSpan
        let rootPosZ = -spanMeters / 2 - nearInset
        let camDist: Float = 1.5

        let gridCols = min(set.width, 180)
        let gridRows = max(2, min(set.height, Int(Float(gridCols) * Float(set.height) / Float(set.width))))

        for (ai, deg) in anglesDeg.enumerated() {
            let rad = deg * .pi / 180
            let camX = sin(rad) * camDist
            let camZ = cos(rad) * camDist
            var fb = [UInt8](repeating: 20, count: vw * vh * 4)
            for i in 0..<(vw * vh) { fb[i * 4 + 3] = 255 }
            var zbuf = [Float](repeating: -Float.infinity, count: vw * vh)

            // Off-axis portal projection: every ray from (camX, 0, camZ) through portal plane z=0
            // maps portal rect [-widthMeters/2, +widthMeters/2] x [-heightMeters/2, +heightMeters/2] to [0, vw] x [0, vh].
            func project(_ p: SIMD3<Float>) -> (x: Float, y: Float, z: Float)? {
                let dz = camZ - p.z
                guard dz > 0.05 else { return nil }
                let t = camZ / dz
                let px = camX + (p.x - camX) * t
                let py = p.y * t
                let sx = (px / widthMeters + 0.5) * Float(vw)
                let sy = (0.5 - py / heightMeters) * Float(vh)
                return (sx, sy, p.z)
            }

            for (plateIndex, plate) in set.plates.enumerated() {
                let pad = (plateIndex == 0) ? 1 : 0
                let cols = gridCols + 2 * pad
                let rows = gridRows + 2 * pad
                let skirtOverscan: Float = 0.35
                var verts = [SIMD3<Float>](repeating: .zero, count: cols * rows)
                var uvs = [SIMD2<Float>](repeating: .zero, count: cols * rows)
                for j in 0..<rows {
                    let ij = j - pad
                    let vClamped = Float(min(max(ij, 0), gridRows - 1)) / Float(gridRows - 1)
                    let vPos: Float = ij < 0 ? -skirtOverscan : (ij >= gridRows ? 1 + skirtOverscan : vClamped)
                    let y = min(Int(vClamped * Float(set.height - 1) + 0.5), set.height - 1)
                    for i in 0..<cols {
                        let ii = i - pad
                        let uClamped = Float(min(max(ii, 0), gridCols - 1)) / Float(gridCols - 1)
                        let uPos: Float = ii < 0 ? -skirtOverscan : (ii >= gridCols ? 1 + skirtOverscan : uClamped)
                        let x = min(Int(uClamped * Float(set.width - 1) + 0.5), set.width - 1)
                        let localZ = (plate.depth[y * set.width + x] - 0.5) * depthSpan * 1.0
                        let worldZ = localZ * zScale + rootPosZ
                        let pScale = (nominalDist - worldZ) / nominalDist
                        let wx = (uPos - 0.5) * widthMeters * pScale
                        let wy = (0.5 - vPos) * heightMeters * pScale
                        verts[j * cols + i] = SIMD3(wx, wy, worldZ)
                        uvs[j * cols + i] = SIMD2(uClamped, vClamped)
                    }
                }
                let pw = set.width, ph = set.height
                plate.rgba.withUnsafeBufferPointer { tex in
                    func rasterTri(_ i0: Int, _ i1: Int, _ i2: Int) {
                        guard let p0 = project(verts[i0]), let p1 = project(verts[i1]), let p2 = project(verts[i2]) else { return }
                        let minX = max(0, Int(floor(min(p0.x, min(p1.x, p2.x)))))
                        let maxX = min(vw - 1, Int(ceil(max(p0.x, max(p1.x, p2.x)))))
                        let minY = max(0, Int(floor(min(p0.y, min(p1.y, p2.y)))))
                        let maxY = min(vh - 1, Int(ceil(max(p0.y, max(p1.y, p2.y)))))
                        guard minX <= maxX, minY <= maxY else { return }
                        let area = (p1.x - p0.x) * (p2.y - p0.y) - (p2.x - p0.x) * (p1.y - p0.y)
                        guard abs(area) > 1e-6 else { return }
                        let invArea = 1 / area
                        let uv0 = uvs[i0], uv1 = uvs[i1], uv2 = uvs[i2]
                        for py in minY...maxY {
                            let fy = Float(py) + 0.5
                            for px in minX...maxX {
                                let fx = Float(px) + 0.5
                                let w0 = ((p1.x - fx) * (p2.y - fy) - (p2.x - fx) * (p1.y - fy)) * invArea
                                let w1 = ((p2.x - fx) * (p0.y - fy) - (p0.x - fx) * (p2.y - fy)) * invArea
                                let w2 = 1 - w0 - w1
                                guard w0 >= -1e-4, w1 >= -1e-4, w2 >= -1e-4 else { continue }
                                let z = w0 * p0.z + w1 * p1.z + w2 * p2.z
                                let idx = py * vw + px
                                guard z > zbuf[idx] else { continue }
                                let u = min(max(w0 * uv0.x + w1 * uv1.x + w2 * uv2.x, 0), 1)
                                let v = min(max(w0 * uv0.y + w1 * uv1.y + w2 * uv2.y, 0), 1)
                                let tx = u * Float(pw - 1), ty = v * Float(ph - 1)
                                let x0 = Int(tx), x1 = min(x0 + 1, pw - 1), fx0 = tx - Float(x0)
                                let y0 = Int(ty), y1 = min(y0 + 1, ph - 1), fy0 = ty - Float(y0)
                                let t00 = (y0 * pw + x0) * 4, t10 = (y0 * pw + x1) * 4
                                let t01 = (y1 * pw + x0) * 4, t11 = (y1 * pw + x1) * 4
                                let b00 = (1 - fx0) * (1 - fy0), b10 = fx0 * (1 - fy0)
                                let b01 = (1 - fx0) * fy0, b11 = fx0 * fy0
                                let a = (Float(tex[t00 + 3]) * b00 + Float(tex[t10 + 3]) * b10 + Float(tex[t01 + 3]) * b01 + Float(tex[t11 + 3]) * b11) / 255
                                guard a >= 0.5 else { continue }
                                zbuf[idx] = z
                                let invA = 1 / max(a, 1e-4)
                                for c in 0..<3 {
                                    let val = (Float(tex[t00 + c]) * b00 + Float(tex[t10 + c]) * b10 + Float(tex[t01 + c]) * b01 + Float(tex[t11 + c]) * b11) * invA
                                    fb[idx * 4 + c] = UInt8(min(max(val + 0.5, 0), 255))
                                }
                            }
                        }
                    }
                    for j in 0..<(rows - 1) {
                        for i in 0..<(cols - 1) {
                            let a = j * cols + i, b = a + 1, c = a + cols, d = c + 1
                            rasterTri(a, c, b)
                            rasterTri(b, c, d)
                        }
                    }
                }
            }
            for y in 0..<vh {
                for x in 0..<vw {
                    let si = (y * vw + x) * 4
                    let di = (y * outW + ai * vw + x) * 4
                    out[di] = fb[si]; out[di + 1] = fb[si + 1]; out[di + 2] = fb[si + 2]; out[di + 3] = 255
                }
            }
        }
        saveRGBAPNG(out, width: outW, height: vh, to: path)
    }

    private static func saveRGBAPNG(_ rgba: [UInt8], width w: Int, height h: Int, to path: String) {
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(dst, cg, nil)
        CGImageDestinationFinalize(dst)
    }
}
