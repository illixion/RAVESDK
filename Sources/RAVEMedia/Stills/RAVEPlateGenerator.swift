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
        /// Long side of the working picture used for plate planning and background fill.
        public var workingLongSide = 1024
        /// Long side of the final plate textures. Seen pixels are composited from the source image
        /// at this resolution while hidden/filled regions are upsampled from `workingLongSide`.
        #if os(visionOS)
        public var outputLongSide = 2048
        #else
        public var outputLongSide = 1600
        #endif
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
            refineDepth(&z, rgba: rgba, width: w, height: h)
            var options = DepthPlateBuilder.Options()
            let scale = max(Float(max(w, h)) / 1024.0, 0.35)
            options.cliffRadius = max(2, Int((3.0 * scale).rounded()))
            options.edgeGrow = max(2, Int((4.0 * scale).rounded()))
            options.edgeMargin = max(2, Int((5.0 * scale).rounded()))
            options.reach = max(settings.depthSpan * sin(settings.maxAngle * .pi / 180) * Float(h), Float(h) * 0.13)
            let field = PlateDepth(width: w, height: h, values: z)
            let plan = DepthPlateBuilder.plan(depth: field, options: options)
            if compute != .classical, longSide > 640 {
                let windows = plan.fill.map { PlateCropPlanner.windows(fill: $0, width: w, height: h).count }.reduce(0, +)
                if windows > settings.maxWindows { longSide = Int(Float(longSide) * 0.8); continue }
            }
            let filler: PlateFiller = compute == .classical ? PushPullFiller() : CoreMLInpaintFiller(compute: compute)
            var usedCompute = compute
            let workingSet: DepthPlateSet
            do {
                workingSet = try await DepthPlateBuilder.build(rgba: rgba, depth: field, options: options, filler: filler)
            } catch {
                RAVEMediaLog.stills.warning("Learned fill failed, using the classical one: \(String(describing: error), privacy: .public)")
                usedCompute = .classical
                workingSet = try await DepthPlateBuilder.build(rgba: rgba, depth: field, options: options)
            }
            let finalSet = try compositeAndBleed(workingSet, plan: plan, source: image, outputLongSide: settings.outputLongSide)
            let seconds = Date().timeIntervalSince(start)
            RAVEMediaLog.stills.info("Plates \(w, privacy: .public)x\(h, privacy: .public) -> \(finalSet.width, privacy: .public)x\(finalSet.height, privacy: .public) with \(usedCompute.rawValue, privacy: .public) fill in \(Int(seconds * 1000), privacy: .public) ms")
            return Output(plates: finalSet, compute: usedCompute, seconds: seconds)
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

    /// Separable colour-guided joint bilateral filter: smooths monocular depth noise on continuous
    /// surfaces while snapping depth transitions cleanly onto the picture's RGB edges.
    static func refineDepth(_ z: inout [Float], rgba: [UInt8], width w: Int, height h: Int) {
        let radius = 4
        let inv2SigmaSpace2: Float = 1.0 / (2.0 * 2.2 * 2.2)
        let inv2SigmaColor2: Float = 1.0 / (2.0 * 0.085 * 0.085)
        var spatial = [Float](repeating: 0, count: radius * 2 + 1)
        for d in -radius...radius {
            spatial[d + radius] = exp(-Float(d * d) * inv2SigmaSpace2)
        }
        var tmp = z
        for _ in 0..<2 {
            // Horizontal pass
            for y in 0..<h {
                let row = y * w
                for x in 0..<w {
                    let ci = row + x
                    let c4 = ci * 4
                    let r0 = Float(rgba[c4]) / 255
                    let g0 = Float(rgba[c4 + 1]) / 255
                    let b0 = Float(rgba[c4 + 2]) / 255
                    var sum: Float = 0, wsum: Float = 0
                    let x0 = max(0, x - radius), x1 = min(w - 1, x + radius)
                    for xx in x0...x1 {
                        let ni = row + xx
                        let n4 = ni * 4
                        let dr = Float(rgba[n4]) / 255 - r0
                        let dg = Float(rgba[n4 + 1]) / 255 - g0
                        let db = Float(rgba[n4 + 2]) / 255 - b0
                        let cDist2 = dr * dr + dg * dg + db * db
                        let wt = spatial[xx - x + radius] * exp(-cDist2 * inv2SigmaColor2)
                        sum += z[ni] * wt
                        wsum += wt
                    }
                    tmp[ci] = wsum > 0 ? sum / wsum : z[ci]
                }
            }
            // Vertical pass
            for y in 0..<h {
                let y0 = max(0, y - radius), y1 = min(h - 1, y + radius)
                for x in 0..<w {
                    let ci = y * w + x
                    let c4 = ci * 4
                    let r0 = Float(rgba[c4]) / 255
                    let g0 = Float(rgba[c4 + 1]) / 255
                    let b0 = Float(rgba[c4 + 2]) / 255
                    var sum: Float = 0, wsum: Float = 0
                    for yy in y0...y1 {
                        let ni = yy * w + x
                        let n4 = ni * 4
                        let dr = Float(rgba[n4]) / 255 - r0
                        let dg = Float(rgba[n4 + 1]) / 255 - g0
                        let db = Float(rgba[n4 + 2]) / 255 - b0
                        let cDist2 = dr * dr + dg * dg + db * db
                        let wt = spatial[yy - y + radius] * exp(-cDist2 * inv2SigmaColor2)
                        sum += tmp[ni] * wt
                        wsum += wt
                    }
                    z[ci] = wsum > 0 ? sum / wsum : tmp[ci]
                }
            }
        }
    }

    /// Composites crisp full-resolution source pixels onto each plate's seen region (keeping the
    /// working-size inpainted fill for hidden regions) and bleeds foreground RGB outward into
    /// transparent border texels so bilinear alpha-cutout filtering never produces dark outlines.
    private static func compositeAndBleed(
        _ set: DepthPlateSet, plan: DepthPlateBuilder.Plan, source: CGImage, outputLongSide: Int
    ) throws -> DepthPlateSet {
        let sw = set.width, sh = set.height
        let targetSide = min(max(source.width, source.height), outputLongSide)
        if targetSide <= max(sw, sh) {
            var plates = set.plates
            for k in plates.indices {
                premultiplyAlpha(&plates[k].rgba)
            }
            return DepthPlateSet(width: sw, height: sh, plates: plates)
        }
        let (hiRGBA, ow, oh) = try resample(source, longSide: targetSide)
        let scaleX = Float(sw - 1) / Float(max(ow - 1, 1))
        let scaleY = Float(sh - 1) / Float(max(oh - 1, 1))
        var outPlates: [DepthPlate] = []
        outPlates.reserveCapacity(set.plates.count)
        for (k, plate) in set.plates.enumerated() {
            let fillMask = plan.fill[k]
            var outRGBA = [UInt8](repeating: 0, count: ow * oh * 4)
            var outDepth = [Float](repeating: 0, count: ow * oh)
            plate.rgba.withUnsafeBufferPointer { srcRGBA in
                plate.depth.withUnsafeBufferPointer { srcDepth in
                    hiRGBA.withUnsafeBufferPointer { hi in
                        fillMask.withUnsafeBufferPointer { fm in
                            for oy in 0..<oh {
                                let fy = Float(oy) * scaleY
                                let y0 = Int(fy), y1 = min(y0 + 1, sh - 1), ty = fy - Float(y0)
                                let wy = min(Int(fy + 0.5), sh - 1)
                                for ox in 0..<ow {
                                    let fx = Float(ox) * scaleX
                                    let x0 = Int(fx), x1 = min(x0 + 1, sw - 1), tx = fx - Float(x0)
                                    let wx = min(Int(fx + 0.5), sw - 1)
                                    let i00 = y0 * sw + x0, i10 = y0 * sw + x1
                                    let i01 = y1 * sw + x0, i11 = y1 * sw + x1
                                    let w00 = (1 - tx) * (1 - ty), w10 = tx * (1 - ty)
                                    let w01 = (1 - tx) * ty, w11 = tx * ty
                                    let oi = oy * ow + ox
                                    let oi4 = oi * 4
                                    outDepth[oi] = srcDepth[i00] * w00 + srcDepth[i10] * w10 + srcDepth[i01] * w01 + srcDepth[i11] * w11
                                    let a = Float(srcRGBA[i00 * 4 + 3]) * w00 + Float(srcRGBA[i10 * 4 + 3]) * w10
                                          + Float(srcRGBA[i01 * 4 + 3]) * w01 + Float(srcRGBA[i11 * 4 + 3]) * w11
                                    outRGBA[oi4 + 3] = UInt8(min(max(a + 0.5, 0), 255))
                                    if fm[wy * sw + wx] == 1 {
                                        for c in 0..<3 {
                                            let v = Float(srcRGBA[i00 * 4 + c]) * w00 + Float(srcRGBA[i10 * 4 + c]) * w10
                                                  + Float(srcRGBA[i01 * 4 + c]) * w01 + Float(srcRGBA[i11 * 4 + c]) * w11
                                            outRGBA[oi4 + c] = UInt8(min(max(v + 0.5, 0), 255))
                                        }
                                    } else {
                                        outRGBA[oi4] = hi[oi4]
                                        outRGBA[oi4 + 1] = hi[oi4 + 1]
                                        outRGBA[oi4 + 2] = hi[oi4 + 2]
                                    }
                                }
                            }
                        }
                    }
                }
            }
            premultiplyAlpha(&outRGBA)
            outPlates.append(DepthPlate(
                lower: plate.lower, upper: plate.upper,
                rgba: outRGBA, depth: outDepth, filledPixels: plate.filledPixels
            ))
        }
        return DepthPlateSet(width: ow, height: oh, plates: outPlates)
    }

    /// Premultiplies RGB by alpha (`RGB * A / 255`) so `CGImageAlphaInfo.premultipliedLast`
    /// textures interpolate cleanly across `opacityThreshold = 0.5` without dark or bright halos:
    /// `(t * RGB) / t == RGB` for every filtered edge texel.
    private static func premultiplyAlpha(_ rgba: inout [UInt8]) {
        var i = 0
        while i < rgba.count {
            let a = Int(rgba[i + 3])
            if a == 0 {
                rgba[i] = 0; rgba[i + 1] = 0; rgba[i + 2] = 0
            } else if a < 255 {
                rgba[i] = UInt8((Int(rgba[i]) * a + 127) / 255)
                rgba[i + 1] = UInt8((Int(rgba[i + 1]) * a + 127) / 255)
                rgba[i + 2] = UInt8((Int(rgba[i + 2]) * a + 127) / 255)
            }
            i += 4
        }
    }
}
