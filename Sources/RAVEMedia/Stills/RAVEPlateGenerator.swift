/*
 RAVEMedia - Plate Generator

 A picture and its depth map into depth plates (RAVEMediaCore's
 `DepthPlateBuilder`): the picture is drawn at a working size, the depth map
 resampled and softened to it, and the made-up pixels filled by whichever
 filler the compute policy picks. The working size keeps the made-up pixels
 inside a few 512 px windows (the learned fill's cost is the window count).
 */

import CoreGraphics
import DebugLog
import Foundation
import RAVEMediaCore
import VergenceApple

public enum RAVEPlateGenerator {
    public struct Settings: Sendable {
        /// Long side of the working picture.
        public var workingLongSide = 1024
        /// Depth span as a share of the picture's height (how far the nearest content stands out).
        public var depthSpan: Float = 0.2
        /// Largest viewing angle the fill has to cover, in degrees.
        public var maxAngle: Float = 25
        /// Most learned-fill windows to spend; above it the working size shrinks.
        public var maxWindows = 4
        /// Overrides the compute policy (tests and debugging).
        public var compute: RAVEInpaintModel.Compute?
        public init() {}
    }

    public struct Output: Sendable {
        public let plates: DepthPlateSet
        public let compute: RAVEInpaintModel.Compute
        public let seconds: Double
        /// Working-size picture aspect (width / height).
        public var aspect: Float { Float(plates.width) / Float(plates.height) }
    }

    @MainActor
    public static func generate(image: CGImage, depth: StillDepthMap, settings: Settings = Settings(), forceClassical: Bool = false) async throws -> Output {
        let compute = forceClassical ? RAVEInpaintModel.Compute.classical : (settings.compute ?? RAVEInpaintModel.chooseCompute())
        // Off the caller's actor: this is seconds of arithmetic.
        return try await Task.detached(priority: .userInitiated) {
            try await run(image: image, depth: depth, settings: settings, compute: compute)
        }.value
    }

    private static func run(image: CGImage, depth: StillDepthMap, settings: Settings, compute: RAVEInpaintModel.Compute) async throws -> Output {
        let start = Date()
        var longSide = settings.workingLongSide
        while true {
            let (rgba, w, h) = try resample(image, longSide: longSide)
            var z = depthField(depth, width: w, height: h)
            soften(&z, width: w, height: h)
            var options = DepthPlateBuilder.Options()
            options.rimWidth = max(8, max(w, h) / 96)
            options.reach = settings.depthSpan * sin(settings.maxAngle * .pi / 180) * Float(h)
            if compute != .classical, longSide > 640 {
                let plan = DepthPlateBuilder.plan(depth: PlateDepth(width: w, height: h, values: z), options: options)
                let windows = plan.fill.map { PlateCropPlanner.windows(fill: $0, width: w, height: h).count }.reduce(0, +)
                if windows > settings.maxWindows { longSide = Int(Float(longSide) * 0.8); continue }
            }
            let field = PlateDepth(width: w, height: h, values: z)
            let filler: PlateFiller = compute == .classical ? PushPullFiller() : CoreMLInpaintFiller(compute: compute)
            do {
                let set = try await DepthPlateBuilder.build(rgba: rgba, depth: field, options: options, filler: filler)
                let seconds = Date().timeIntervalSince(start)
                RAVEMediaLog.stills.info("Plates \(w, privacy: .public)x\(h, privacy: .public) with \(compute.rawValue, privacy: .public) fill in \(Int(seconds * 1000), privacy: .public) ms")
                return Output(plates: set, compute: compute, seconds: seconds)
            } catch {
                RAVEMediaLog.stills.warning("Learned fill failed, using the classical one: \(String(describing: error), privacy: .public)")
                let set = try await DepthPlateBuilder.build(rgba: rgba, depth: field, options: options)
                return Output(plates: set, compute: .classical, seconds: Date().timeIntervalSince(start))
            }
        }
    }

    static func resample(_ image: CGImage, longSide: Int) throws -> ([UInt8], Int, Int) {
        let scale = Double(longSide) / Double(max(image.width, image.height))
        let w = max(Int((Double(image.width) * min(scale, 1)).rounded()), 8)
        let h = max(Int((Double(image.height) * min(scale, 1)).rounded()), 8)
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ok = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { throw CocoaError(.fileReadUnknown) }
        return (data, w, h)
    }

    static func depthField(_ map: StillDepthMap, width w: Int, height h: Int) -> [Float] {
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let fy = Float(y) / Float(max(h - 1, 1)) * Float(map.height - 1)
            let y0 = Int(fy), y1 = min(y0 + 1, map.height - 1), ty = fy - Float(y0)
            for x in 0..<w {
                let fx = Float(x) / Float(max(w - 1, 1)) * Float(map.width - 1)
                let x0 = Int(fx), x1 = min(x0 + 1, map.width - 1), tx = fx - Float(x0)
                func at(_ x: Int, _ y: Int) -> Float { map.preciseValues?[y * map.width + x] ?? Float(map.values[y * map.width + x]) / 255 }
                out[y * w + x] = (at(x0, y0) * (1 - tx) + at(x1, y0) * tx) * (1 - ty) + (at(x0, y1) * (1 - tx) + at(x1, y1) * tx) * ty
            }
        }
        return out
    }

    /// One 3×3 binomial pass, enough to take the staircase out of a hard step.
    static func soften(_ z: inout [Float], width w: Int, height h: Int) {
        var out = z
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let i = y * w + x
                out[i] = (4 * z[i] + 2 * (z[i - 1] + z[i + 1] + z[i - w] + z[i + w]) + z[i - w - 1] + z[i - w + 1] + z[i + w - 1] + z[i + w + 1]) / 16
            }
        }
        z = out
    }
}
