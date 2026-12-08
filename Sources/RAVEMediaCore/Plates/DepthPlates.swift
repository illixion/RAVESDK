/*
 RAVEMediaCore - Depth Plates

 A still and its depth map split into layers ("plates") that a renderer draws
 as separate depth-displaced surfaces, so a viewer who moves sees what is behind
 an outline instead of the picture stretched across it.

 Plate k holds the pixels from threshold k up to threshold k+1. Where a nearer
 plate covers it, the plate carries filled-in colour and depth for as far as a
 viewer can look past the covering outline (`reach`), taken from far-side pixels
 only. The fill is a plug-in (`PlateFiller`): the classical push-pull here is
 the fallback that needs no model, a learned inpainter replaces it.

 Foundation only; builds and tests on Linux.
 */

import Foundation

/// A depth map as floats, 0 far … 1 near, row-major from the top.
public struct PlateDepth: Sendable {
    public let width: Int
    public let height: Int
    public var values: [Float]
    public init(width: Int, height: Int, values: [Float]) {
        precondition(values.count == width * height)
        self.width = width
        self.height = height
        self.values = values
    }
}

/// What a filler is asked: paint `fill` pixels of `rgb` (RGBA8, row-major) using
/// only `source` pixels, and give a depth for them. Everything else is read-only.
public struct PlateFillRequest: Sendable {
    public let width: Int
    public let height: Int
    /// RGBA8; alpha is 255 everywhere on input.
    public var rgba: [UInt8]
    public var depth: [Float]
    /// 1 where the pixel is trustworthy far-side content.
    public let source: [UInt8]
    /// 1 where colour and depth are to be made up.
    public let fill: [UInt8]
}

public protocol PlateFiller: Sendable {
    /// Returns the request with `fill` pixels painted.
    func fill(_ request: PlateFillRequest) async throws -> PlateFillRequest
}

public struct DepthPlate: Sendable {
    /// Lower depth bound of the pixels this plate owns.
    public let lower: Float
    /// Upper bound; the plate's surface never rises above it.
    public let upper: Float
    /// RGBA8, row-major; alpha 255 where the plate draws, 0 elsewhere.
    public var rgba: [UInt8]
    /// The plate's own surface, in 0…1 (near = 1), clamped to `upper`.
    public var depth: [Float]
    /// How many pixels were made up rather than seen.
    public let filledPixels: Int
    public init(lower: Float, upper: Float, rgba: [UInt8], depth: [Float], filledPixels: Int) {
        self.lower = lower; self.upper = upper; self.rgba = rgba; self.depth = depth; self.filledPixels = filledPixels
    }
}

public struct DepthPlateSet: Sendable {
    public let width: Int
    public let height: Int
    /// Back to front.
    public var plates: [DepthPlate]
    public init(width: Int, height: Int, plates: [DepthPlate]) {
        self.width = width; self.height = height; self.plates = plates
    }
}

public enum DepthPlateBuilder {
    public struct Options: Sendable {
        /// Depth values separating the plates, ascending.
        public var thresholds: [Float] = [0.35, 0.5, 0.65, 0.8]
        /// How far, in pixels, a viewer can look past a covering outline: the
        /// widest strip any plate has to be filled. `(span of the surface in
        /// pixels) × sin(maximum angle)`.
        public var reach: Float = 40
        /// Pixels next to a covering plate that count as its soft edge, not as
        /// trustworthy far-side colour.
        public var edgeMargin = 2
        /// How far below its upper bound a made-up pixel's surface sits (0…1 depth), so the covering plate wins
        /// the depth test cleanly instead of fighting it where the two are nearly level.
        public var hiddenGap: Float = 0.08
        /// Pixels an intermediate plate may be at its narrowest before it counts as a rim: the soft ramp
        /// between a near and a far surface falls through every plate's depth band, and each band's slice of
        /// it would otherwise ride off on its own as a ghost outline when the viewpoint moves. Rim pixels
        /// join the next nearer plate. 0 keeps every sliver.
        public var rimWidth = 2
        public init() {}
    }

    /// The masks a filler needs and the crop windows a windowed model has to run,
    /// separated from the filling so a caller can plan before it loads anything.
    public struct Plan: Sendable {
        public let width: Int
        public let height: Int
        public let options: Options
        /// Per plate k (0 … thresholds.count): 1 where plate k draws.
        public let drawn: [[UInt8]]
        /// Per plate: 1 where it is made up (under a nearer plate, within reach).
        public let fill: [[UInt8]]
        /// Per plate: 1 where its colour is seen content.
        public let source: [[UInt8]]
    }

    public static func plan(depth: PlateDepth, options: Options = Options()) -> Plan {
        let w = depth.width, h = depth.height, n = w * h
        let t = options.thresholds
        var drawn: [[UInt8]] = [], fill: [[UInt8]] = [], source: [[UInt8]] = []
        // Which plate each pixel belongs to by depth, then the thin slivers of the middle plates moved up.
        var bands: [[UInt8]] = (0...t.count).map { k in
            let lower = k == 0 ? -Float.infinity : t[k - 1]
            let upper = k == t.count ? Float.infinity : t[k]
            var band = [UInt8](repeating: 0, count: n)
            for i in 0..<n where depth.values[i] >= lower && depth.values[i] < upper { band[i] = 1 }
            return band
        }
        var rim = [UInt8](repeating: 0, count: n)
        if options.rimWidth > 0, t.count >= 2 {
            let r = Float(options.rimWidth)
            for k in 1..<t.count {
                // Opening: what survives erosion by r and regrowth by r is the plate's body.
                let eroded = distanceToZero(of: bands[k], width: w, height: h, cap: r + 1)
                var core = [UInt8](repeating: 0, count: n)
                for i in 0..<n where bands[k][i] == 1 && eroded[i] > r { core[i] = 1 }
                let grown = distanceToOne(of: core, width: w, height: h, cap: r + 1)
                for i in 0..<n where bands[k][i] == 1 && grown[i] > r {
                    bands[k][i] = 0
                    bands[k + 1][i] = 1
                    rim[i] = 1
                }
            }
        }
        for k in 0...t.count {
            let upper = k == t.count ? Float.infinity : t[k]
            // Pixels nearer than this plate's upper bound cover it.
            var covering = [UInt8](repeating: 0, count: n)
            var any = false
            if k < t.count {
                for i in 0..<n where depth.values[i] >= upper { covering[i] = 1; any = true }
            }
            var seen = bands[k]
            var made = [UInt8](repeating: 0, count: n)
            if any {
                // Distance from each covering pixel to the nearest uncovered one.
                let d = distanceToZero(of: covering, width: w, height: h, cap: options.reach + Float(options.edgeMargin) + 1)
                for i in 0..<n where covering[i] == 1 && d[i] <= options.reach { made[i] = 1 }
                // The soft edge of the cover is not far-side colour either.
                if options.edgeMargin > 0 {
                    let near = distanceToOne(of: covering, width: w, height: h, cap: Float(options.edgeMargin) + 1)
                    for i in 0..<n where seen[i] == 1 && near[i] <= Float(options.edgeMargin) {
                        seen[i] = 0; made[i] = 1
                    }
                }
            }
            // Colour for made-up pixels comes from everything farther than this plate that is
            // not under (or at the soft edge of) the cover: far-side content only.
            var src = [UInt8](repeating: 0, count: n)
            for i in 0..<n where depth.values[i] < upper && made[i] == 0 && rim[i] == 0 {
                src[i] = 1
            }
            var draw = [UInt8](repeating: 0, count: n)
            for i in 0..<n where seen[i] == 1 || made[i] == 1 { draw[i] = 1 }
            if k == 0 { for i in 0..<n where depth.values[i] < upper && rim[i] == 0 { draw[i] = 1 } }
            drawn.append(draw); fill.append(made); source.append(src)
        }
        return Plan(width: w, height: h, options: options, drawn: drawn, fill: fill, source: source)
    }

    /// Builds every plate. `rgba` is the picture at the depth map's size.
    public static func build(
        rgba: [UInt8], depth: PlateDepth, options: Options = Options(), filler: PlateFiller = PushPullFiller()
    ) async throws -> DepthPlateSet {
        precondition(rgba.count == depth.width * depth.height * 4)
        let plan = plan(depth: depth, options: options)
        let t = options.thresholds
        var plates: [DepthPlate] = []
        for k in 0...t.count {
            let upper = k == t.count ? Float.infinity : t[k]
            let lower = k == 0 ? -Float.infinity : t[k - 1]
            var request = PlateFillRequest(
                width: depth.width, height: depth.height, rgba: rgba, depth: depth.values,
                source: plan.source[k], fill: plan.fill[k])
            let filledCount = plan.fill[k].reduce(0) { $0 + Int($1) }
            if filledCount > 0 { request = try await filler.fill(request) }
            var out = request.rgba
            var z = request.depth
            for i in 0..<(depth.width * depth.height) {
                out[i * 4 + 3] = plan.drawn[k][i] == 1 ? 255 : 0
                if z[i] > upper { z[i] = upper }
                if plan.fill[k][i] == 1, upper.isFinite, z[i] > upper - options.hiddenGap { z[i] = upper - options.hiddenGap }
                // Outside the drawn area too: a grid cell straddling the plate's edge would otherwise slope
                // down into the far depth and sink the plate's own edge pixels behind what lies under it.
                if z[i] < lower, k > 0 { z[i] = lower }
            }
            plates.append(DepthPlate(
                lower: lower.isFinite ? lower : 0, upper: upper.isFinite ? upper : 1,
                rgba: out, depth: z, filledPixels: filledCount))
        }
        return DepthPlateSet(width: depth.width, height: depth.height, plates: plates)
    }

    // MARK: Distances (exact, Felzenszwalb)

    /// For each pixel, its distance to the nearest pixel that is 0 in `mask`.
    static func distanceToZero(of mask: [UInt8], width w: Int, height h: Int, cap: Float) -> [Float] {
        edt(width: w, height: h, cap: cap) { mask[$0] == 0 }
    }

    /// For each pixel, its distance to the nearest pixel that is 1 in `mask`.
    static func distanceToOne(of mask: [UInt8], width w: Int, height h: Int, cap: Float) -> [Float] {
        edt(width: w, height: h, cap: cap) { mask[$0] == 1 }
    }

    private static func edt(width w: Int, height h: Int, cap: Float, isTarget: (Int) -> Bool) -> [Float] {
        let inf: Float = 1e12
        var g = [Float](repeating: inf, count: w * h)
        for i in 0..<(w * h) where isTarget(i) { g[i] = 0 }
        // Columns.
        var f = [Float](repeating: 0, count: max(w, h))
        var d = [Float](repeating: 0, count: max(w, h))
        var v = [Int](repeating: 0, count: max(w, h))
        var z = [Float](repeating: 0, count: max(w, h) + 1)
        func pass(_ n: Int) {
            var k = 0
            v[0] = 0; z[0] = -inf; z[1] = inf
            if n > 1 {
                for q in 1..<n {
                    var s: Float
                    repeat {
                        let p = v[k]
                        s = ((f[q] + Float(q * q)) - (f[p] + Float(p * p))) / Float(2 * q - 2 * p)
                        if s <= z[k] { k -= 1 } else { break }
                    } while k >= 0
                    if k < 0 { k = 0; v[0] = q; z[0] = -inf; z[1] = inf; continue }
                    k += 1; v[k] = q; z[k] = s; z[k + 1] = inf
                }
            }
            k = 0
            for q in 0..<n {
                while z[k + 1] < Float(q) { k += 1 }
                let p = v[k]
                d[q] = Float((q - p) * (q - p)) + f[p]
            }
        }
        for x in 0..<w {
            for y in 0..<h { f[y] = g[y * w + x] }
            pass(h)
            for y in 0..<h { g[y * w + x] = d[y] }
        }
        for y in 0..<h {
            for x in 0..<w { f[x] = g[y * w + x] }
            pass(w)
            for x in 0..<w { g[y * w + x] = d[x] }
        }
        return g.map { min($0.squareRoot(), cap + 1) }
    }
}

/// Fallback fill with no model: a pyramid ("push-pull") average of the source pixels
/// only, so a made-up pixel is the smooth continuation of the far-side colour around it.
/// It cannot invent texture or continue a shape; that is what a learned filler is for.
public struct PushPullFiller: PlateFiller {
    public init() {}

    public func fill(_ request: PlateFillRequest) async throws -> PlateFillRequest {
        var r = request
        let w = r.width, h = r.height
        // Channels: R, G, B, depth, each with weight = source.
        var level0 = [Float](repeating: 0, count: w * h * 5)
        for i in 0..<(w * h) where r.source[i] == 1 {
            level0[i * 5] = Float(r.rgba[i * 4]); level0[i * 5 + 1] = Float(r.rgba[i * 4 + 1])
            level0[i * 5 + 2] = Float(r.rgba[i * 4 + 2]); level0[i * 5 + 3] = r.depth[i]; level0[i * 5 + 4] = 1
        }
        var levels: [(w: Int, h: Int, data: [Float])] = [(w, h, level0)]
        // Push: halve, summing weighted values.
        while let last = levels.last, last.w > 1 || last.h > 1 {
            let nw = max(1, (last.w + 1) / 2), nh = max(1, (last.h + 1) / 2)
            var next = [Float](repeating: 0, count: nw * nh * 5)
            for y in 0..<last.h {
                for x in 0..<last.w {
                    let s = (y * last.w + x) * 5, d = ((y / 2) * nw + x / 2) * 5
                    for c in 0..<5 { next[d + c] += last.data[s + c] }
                }
            }
            levels.append((nw, nh, next))
            if levels.count > 14 { break }
        }
        // Pull: from the coarsest level down, a pixel with no weight takes its parent's mean.
        var parent: (w: Int, h: Int, mean: [Float], has: [Bool])? = nil
        for li in stride(from: levels.count - 1, through: 0, by: -1) {
            let lv = levels[li]
            var mean = [Float](repeating: 0, count: lv.w * lv.h * 4)
            var has = [Bool](repeating: false, count: lv.w * lv.h)
            for i in 0..<(lv.w * lv.h) {
                let wgt = lv.data[i * 5 + 4]
                if wgt > 0 {
                    for c in 0..<4 { mean[i * 4 + c] = lv.data[i * 5 + c] / wgt }
                    has[i] = true
                } else if let p = parent {
                    let x = i % lv.w, y = i / lv.w
                    let pi = min(y / 2, p.h - 1) * p.w + min(x / 2, p.w - 1)
                    if p.has[pi] {
                        for c in 0..<4 { mean[i * 4 + c] = p.mean[pi * 4 + c] }
                        has[i] = true
                    }
                }
            }
            parent = (lv.w, lv.h, mean, has)
        }
        guard let finest = parent else { return r }
        // A pyramid mean is blocky; smooth only the made-up pixels with a few box passes.
        var color = [Float](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h * 4) { color[i] = finest.mean[i] }
        let fillMask = r.fill
        for _ in 0..<3 { boxSmooth(&color, width: w, height: h, mask: fillMask, radius: 2) }
        for i in 0..<(w * h) where r.fill[i] == 1 && finest.has[i] {
            r.rgba[i * 4] = UInt8(max(0, min(255, color[i * 4] + 0.5)))
            r.rgba[i * 4 + 1] = UInt8(max(0, min(255, color[i * 4 + 1] + 0.5)))
            r.rgba[i * 4 + 2] = UInt8(max(0, min(255, color[i * 4 + 2] + 0.5)))
            r.depth[i] = color[i * 4 + 3]
        }
        return r
    }

    private func boxSmooth(_ a: inout [Float], width w: Int, height h: Int, mask: [UInt8], radius: Int) {
        var out = a
        for y in 0..<h {
            for x in 0..<w where mask[y * w + x] == 1 {
                var sum = [Float](repeating: 0, count: 4), count: Float = 0
                for yy in max(0, y - radius)...min(h - 1, y + radius) {
                    for xx in max(0, x - radius)...min(w - 1, x + radius) {
                        let j = yy * w + xx
                        for c in 0..<4 { sum[c] += a[j * 4 + c] }
                        count += 1
                    }
                }
                for c in 0..<4 { out[(y * w + x) * 4 + c] = sum[c] / count }
            }
        }
        a = out
    }
}
