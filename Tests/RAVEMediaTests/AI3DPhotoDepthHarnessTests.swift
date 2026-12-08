import CoreGraphics
import Foundation
import Metal
import Testing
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
}
