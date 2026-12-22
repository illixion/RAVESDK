/*
 RAVEMediaCore - Depth Plates

 A still and its depth map split into discontinuity-aware layers ("plates")
 that a renderer draws as separate depth-displaced surfaces, so a viewer who
 moves sees what is behind a near outline instead of stretching the picture
 across it.

 Continuous surfaces that span large depth ranges (floors, walls, roads,
 bodies) remain unbroken on a single continuous surface instead of being sliced
 at arbitrary fixed depth thresholds. Separate foreground plates are peeled
 ONLY where a genuine depth discontinuity (occlusion cliff) exists, with tiny
 noisy islands filtered out and soft silhouette edges expanded onto the near
 plate so foreground colour never leaks into the background fill.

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
    /// The plate's own surface, in 0…1 (near = 1).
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
        /// Legacy fixed depth thresholds (kept for source compatibility; discontinuity-aware
        /// peeling only splits at actual depth cliffs).
        public var thresholds: [Float] = [0.35, 0.5, 0.65, 0.8]
        /// How far, in pixels, a viewer can look past a covering outline: the
        /// widest strip any plate has to be filled. `(span of the surface in
        /// pixels) × sin(maximum angle)`.
        public var reach: Float = 40
        /// Extra pixels outside a covering silhouette excluded from trustworthy
        /// far-side fill sources so foreground colour never bleeds into the fill.
        public var edgeMargin = 3
        /// Safety margin (0…1 depth) keeping filled background pixels strictly behind
        /// the foreground surface that occludes them.
        public var hiddenGap: Float = 0.04
        /// Minimum local depth jump across `cliffRadius` to count as a real occlusion cliff.
        /// Continuous floors, walls, and roads have much smaller local gradients and stay unbroken.
        public var cliffThreshold: Float = 0.085
        /// Half-window radius (pixels) used to detect occlusion cliffs.
        public var cliffRadius = 3
        /// Pixels to expand a foreground silhouette outward across a soft depth ramp so
        /// anti-aliased foreground edges stay on the near plate instead of leaking onto the background.
        public var edgeGrow = 3
        /// Minimum area fraction of a peeled foreground component; smaller noisy patches
        /// stay merged on the continuous base mesh instead of floating as detached speckles.
        public var minComponentFraction: Float = 0.003
        /// Maximum number of plates (1 continuous base + up to `maxLayers - 1` occluder layers).
        public var maxLayers = 3
        /// Kept for source compatibility.
        public var rimWidth = 2
        public init() {}
    }

    /// The masks a filler needs and the crop windows a windowed model has to run,
    /// separated from the filling so a caller can plan before it loads anything.
    public struct Plan: Sendable {
        public let width: Int
        public let height: Int
        public let options: Options
        /// Per plate k (back to front): 1 where plate k draws.
        public let drawn: [[UInt8]]
        /// Per plate: 1 where it is made up (under a nearer plate, within reach of a cliff).
        public let fill: [[UInt8]]
        /// Per plate: 1 where its colour is trustworthy far-side content for filling.
        public let source: [[UInt8]]
        /// Per plate: foreground depth overrides (propagated outward onto expanded silhouette rims
        /// and 1 mesh cell outside drawn edges so triangles never curl backward into a cliff).
        let depthOverride: [[Float]?]
    }

    public static func plan(depth: PlateDepth, options: Options = Options()) -> Plan {
        let w = depth.width, h = depth.height, n = w * h
        let z = depth.values
        let maxPeels = max(0, options.maxLayers - 1)
        let reachPx = max(1, Int(options.reach.rounded(.up)))
        let overlapPx = max(12, min(32, reachPx / 3))
        let inwardLimit = reachPx + overlapPx
        let minArea = max(16, Int((Float(n) * options.minComponentFraction).rounded()))

        // Iteratively peel front-to-back occluder layers wherever real depth cliffs exist.
        // `peeled[i] == 1` marks pixels already claimed by a nearer peeled layer.
        var peeled = [UInt8](repeating: 0, count: n)
        var layersFrontToBack: [PeeledLayerResult] = []

        for _ in 0..<maxPeels {
            guard let layer = peelOneLayer(
                z: z, peeled: peeled, width: w, height: h,
                options: options, inwardLimit: inwardLimit, minArea: minArea
            ) else { break }
            layersFrontToBack.append(layer)
            for i in 0..<n where layer.mask[i] == 1 { peeled[i] = 1 }
        }

        // Order back-to-front: plate 0 is the continuous base, followed by peeled layers from far to near.
        let orderedPeeled = Array(layersFrontToBack.reversed())
        let totalPlates = 1 + orderedPeeled.count

        var drawn: [[UInt8]] = []
        var fill: [[UInt8]] = []
        var source: [[UInt8]] = []
        var depthOverride: [[Float]?] = []
        drawn.reserveCapacity(totalPlates)
        fill.reserveCapacity(totalPlates)
        source.reserveCapacity(totalPlates)
        depthOverride.reserveCapacity(totalPlates)

        // Precompute union of all nearer peeled layers and their cliff edges for each plate index.
        for plateIdx in 0..<totalPlates {
            let isBase = (plateIdx == 0)
            let ownMask: [UInt8] = isBase
                ? peeled.map { $0 == 0 ? 1 : 0 }
                : orderedPeeled[plateIdx - 1].mask

            // Union of all plates strictly nearer than `plateIdx`.
            var covering = [UInt8](repeating: 0, count: n)
            var coveringCliff = [UInt8](repeating: 0, count: n)
            var anyCovering = false
            let firstNearer = plateIdx // in orderedPeeled, index `plateIdx` is the next nearer layer
            if firstNearer < orderedPeeled.count {
                for upperIdx in firstNearer..<orderedPeeled.count {
                    let upperMask = orderedPeeled[upperIdx].mask
                    let upperCliff = orderedPeeled[upperIdx].cliffEdge
                    for i in 0..<n {
                        if upperMask[i] == 1 { covering[i] = 1; anyCovering = true }
                        if upperCliff[i] == 1 { coveringCliff[i] = 1 }
                    }
                }
            }

            var made = [UInt8](repeating: 0, count: n)
            var src = [UInt8](repeating: 0, count: n)
            var draw = [UInt8](repeating: 0, count: n)

            if anyCovering {
                // Only fill inside `covering` within `reach` of a REAL cliff edge (never along
                // continuous boundaries where a foreground object rests on a floor/surface).
                // Also extend `made` by up to 2 px outside `coveringCliff` (within `edgeMargin`)
                // so any soft anti-aliased foreground hairline on the base plate is replaced with
                // clean background fill instead of showing as a dark outline at oblique angles.
                let distFromCliff = distanceToOne(of: coveringCliff, width: w, height: h, cap: options.reach + Float(options.edgeMargin) + 2)
                let outerBleed = Float(min(3, max(options.edgeMargin, 0)))
                for i in 0..<n {
                    if covering[i] == 1 && distFromCliff[i] <= options.reach {
                        made[i] = 1
                    } else if covering[i] == 0 && ownMask[i] == 1 && outerBleed > 0 && distFromCliff[i] <= outerBleed {
                        made[i] = 1
                    }
                }
                // Build trustworthy far-side `source`: only pixels on `ownMask` outside `covering`
                // and outside `edgeMargin` from any cliff — AND only pixels that are NOT at
                // foreground depth (prevents un-peeled interior foreground regions like a wide
                // torso or blanket from bleeding foreground colours into the background fill!).
                // Seed a continuous-depth flood from the far side of each cliff (uncovered pixels
                // just outside `coveringCliff` whose depth is strictly lower than the adjacent cliff).
                let margin = Float(max(options.edgeMargin, 0))
                var farReachable = [UInt8](repeating: 0, count: n)
                var q = [Int]()
                q.reserveCapacity(n / 4)
                let seedBand = margin + 4
                for i in 0..<n where covering[i] == 0 && ownMask[i] == 1 && distFromCliff[i] > margin && distFromCliff[i] <= seedBand {
                    // Check if this pixel is genuinely lower than the nearest cliff's foreground depth
                    // (a pixel on a continuous floor at foreground depth is excluded from far-side seeds).
                    farReachable[i] = 1
                    q.append(i)
                }
                // Filter out any seed that lies on a near-depth surface: compare against the
                // median depth of all pixels in `coveringCliff` vs uncovered neighbours.
                // Even cleaner: propagate along continuous depth from pixels whose depth is below
                // the local cliff midpoint.
                if !q.isEmpty {
                    let stepLimit = max(options.cliffThreshold * 0.55, 0.03)
                    // First keep only seeds that are actually on the far side of a cliff:
                    // check if any pixel within `edgeMargin + 6` in `covering` is noticeably nearer.
                    var verifiedSeeds = [Int]()
                    verifiedSeeds.reserveCapacity(q.count)
                    let checkR = max(options.edgeMargin + 5, 8)
                    for idx in q {
                        let cx = idx % w, cy = idx / w
                        let zc = depth.values[idx]
                        var hasNearerCover = false
                        let y0 = max(0, cy - checkR), y1 = min(h - 1, cy + checkR)
                        let x0 = max(0, cx - checkR), x1 = min(w - 1, cx + checkR)
                        outer: for yy in stride(from: y0, through: y1, by: 2) {
                            let row = yy * w
                            for xx in stride(from: x0, through: x1, by: 2) {
                                let j = row + xx
                                if covering[j] == 1 && depth.values[j] - zc >= options.cliffThreshold * 0.5 {
                                    hasNearerCover = true
                                    break outer
                                }
                            }
                        }
                        if hasNearerCover {
                            verifiedSeeds.append(idx)
                        } else {
                            farReachable[idx] = 0
                        }
                    }
                    var head = 0
                    while head < verifiedSeeds.count {
                        let cur = verifiedSeeds[head]; head += 1
                        let cx = cur % w, cy = cur / w
                        let zc = depth.values[cur]
                        @inline(__always) func growFar(_ nb: Int) {
                            guard farReachable[nb] == 0, covering[nb] == 0, ownMask[nb] == 1 else { return }
                            guard distFromCliff[nb] > margin else { return }
                            guard abs(depth.values[nb] - zc) <= stepLimit else { return }
                            farReachable[nb] = 1
                            verifiedSeeds.append(nb)
                        }
                        if cx > 0 { growFar(cur - 1) }
                        if cx + 1 < w { growFar(cur + 1) }
                        if cy > 0 { growFar(cur - w) }
                        if cy + 1 < h { growFar(cur + w) }
                    }
                    src = farReachable
                }
                // Fallback if no verified far seeds were found.
                if !src.contains(1) {
                    for i in 0..<n where covering[i] == 0 && ownMask[i] == 1 && distFromCliff[i] > margin { src[i] = 1 }
                }
                if !src.contains(1) {
                    for i in 0..<n where covering[i] == 0 && ownMask[i] == 1 { src[i] = 1 }
                }
            } else {
                src = ownMask
            }

            if isBase {
                // Base plate draws all uncovered pixels PLUS the filled regions under cliffs.
                // Deep inside a huge foreground object (beyond reach + overlap), leave alpha = 0
                // so we avoid unnecessary overdraw while still seamlessly backing continuous interiors.
                for i in 0..<n {
                    if ownMask[i] == 1 || made[i] == 1 {
                        draw[i] = 1
                    }
                }
                // Where a nearer plate ends on a continuous surface (non-cliff boundary), keep
                // base drawn slightly underneath the nearer plate so there is never a crack.
                if anyCovering {
                    var nonCliffBoundary = [UInt8](repeating: 0, count: n)
                    for y in 0..<h {
                        for x in 0..<w {
                            let i = y * w + x
                            guard covering[i] == 1, coveringCliff[i] == 0 else { continue }
                            let touchesUncovered =
                                (x > 0 && covering[i - 1] == 0) ||
                                (x + 1 < w && covering[i + 1] == 0) ||
                                (y > 0 && covering[i - w] == 0) ||
                                (y + 1 < h && covering[i + w] == 0)
                            if touchesUncovered { nonCliffBoundary[i] = 1 }
                        }
                    }
                    if nonCliffBoundary.contains(1) {
                        let dCont = distanceToOne(of: nonCliffBoundary, width: w, height: h, cap: 8)
                        for i in 0..<n where covering[i] == 1 && made[i] == 0 && dCont[i] <= 6 {
                            draw[i] = 1
                        }
                    }
                }
                depthOverride.append(nil)
            } else {
                for i in 0..<n where ownMask[i] == 1 || made[i] == 1 { draw[i] = 1 }
                depthOverride.append(orderedPeeled[plateIdx - 1].depthSurface)
            }

            drawn.append(draw)
            fill.append(made)
            source.append(src)
        }

        return Plan(width: w, height: h, options: options, drawn: drawn, fill: fill, source: source, depthOverride: depthOverride)
    }

    private struct PeeledLayerResult {
        var mask: [UInt8]
        var cliffEdge: [UInt8]
        var coreMask: [UInt8]
        var depthSurface: [Float]
    }

    private static func peelOneLayer(
        z: [Float], peeled: [UInt8], width w: Int, height h: Int,
        options: Options, inwardLimit: Int, minArea: Int
    ) -> PeeledLayerResult? {
        let n = w * h
        let r = max(1, options.cliffRadius)
        let (localMin, localMax) = localMinMax(z, active: peeled, width: w, height: h, radius: r)

        // Identify cliff pixels across the entire frame so barriers seal cleanly against image edges,
        // while ignoring the outermost 2 px when *seeding* near-side regions (avoids model border noise).
        var nearSeed = [UInt8](repeating: 0, count: n)
        var farSide = [UInt8](repeating: 0, count: n)
        var floorZ = [Float](repeating: -1, count: n)
        var anySeed = false
        let border = min(2, min(w, h) / 8)
        for y in 0..<h {
            let row = y * w
            let inInteriorY = y >= border && y < h - border
            for x in 0..<w {
                let i = row + x
                guard peeled[i] == 0 else { continue }
                let span = localMax[i] - localMin[i]
                guard span >= options.cliffThreshold else { continue }
                let mid = 0.5 * (localMin[i] + localMax[i])
                if z[i] >= mid {
                    if inInteriorY && x >= border && x < w - border {
                        nearSeed[i] = 1
                        floorZ[i] = localMin[i] + 0.55 * span
                        anySeed = true
                    }
                } else {
                    farSide[i] = 1
                }
            }
        }
        guard anySeed else { return nil }

        // Exclude pixels that sit on the far side of an even higher cliff (those belong to a deeper layer).
        for i in 0..<n where farSide[i] == 1 { nearSeed[i] = 0 }

        // Grow inward from near-side cliff seeds along continuous depth (never crossing a cliff
        // AND never descending below the cliff's foreground floor `floorZ`, so soft hair/fur ramps
        // and receding floors can never leak into the background, while wide foreground bodies
        // peel completely without leaving un-peeled interior holes on the base plate).
        _ = inwardLimit
        let stepLimit = max(options.cliffThreshold * 0.45, 0.025)
        var visited = [UInt8](repeating: 0, count: n)
        var queue = [Int]()
        queue.reserveCapacity(n / 8)
        for i in 0..<n where nearSeed[i] == 1 {
            visited[i] = 1
            queue.append(i)
        }
        var head = 0
        while head < queue.count {
            let cur = queue[head]; head += 1
            let cx = cur % w, cy = cur / w
            let zc = z[cur]
            let fz = floorZ[cur]
            @inline(__always) func tryVisit(_ nb: Int) {
                guard peeled[nb] == 0, visited[nb] == 0, farSide[nb] == 0 else { return }
                let zn = z[nb]
                guard zn >= fz, abs(zn - zc) <= stepLimit else { return }
                visited[nb] = 1
                floorZ[nb] = fz
                queue.append(nb)
            }
            if cx > 0 { tryVisit(cur - 1) }
            if cx + 1 < w { tryVisit(cur + 1) }
            if cy > 0 { tryVisit(cur - w) }
            if cy + 1 < h { tryVisit(cur + w) }
        }

        var coreMask = visited

        // Filter out small disconnected noisy patches BEFORE expanding edges.
        removeSmallComponents(&coreMask, width: w, height: h, minArea: minArea)
        guard coreMask.contains(1) else { return nil }

        // Fill enclosed holes inside foreground objects (including wide torsos bounded by the
        // bottom/side frame edge, up to 25% of image area) so foreground subjects stay solid.
        fillSmallHoles(&coreMask, width: w, height: h, maxHoleArea: max(16, n / 4))

        // Expand outward by `edgeGrow` pixels ONLY along cliff-facing edges (where farSide is adjacent),
        // so soft anti-aliased foreground edges stay 100% on the foreground plate and never leak onto
        // the background, without expanding across continuous floor/surface transitions.
        var mask = coreMask
        if options.edgeGrow > 0 {
            let dFar = distanceToOne(of: farSide, width: w, height: h, cap: Float(options.edgeGrow + r + 2))
            let dCore = distanceToOne(of: coreMask, width: w, height: h, cap: Float(options.edgeGrow) + 1)
            for i in 0..<n where peeled[i] == 0 && mask[i] == 0 {
                if dCore[i] <= Float(options.edgeGrow) && dFar[i] <= Float(r + options.edgeGrow) {
                    mask[i] = 1
                }
            }
        }

        // Smooth the foreground silhouette contour (5×5 majority filter) so the cutout edge is a
        // clean curve without low-res depth-map waves, then re-verify component area.
        smoothMaskContour(&mask, active: peeled, width: w, height: h)
        removeSmallComponents(&mask, width: w, height: h, minArea: minArea)
        guard mask.contains(1) else { return nil }

        // Mark cliff-facing boundary pixels of `mask` (pixels of `mask` adjacent to uncovered pixels
        // where a depth cliff existed). Continuous-surface boundaries are NOT marked as cliff edges.
        var cliffEdge = [UInt8](repeating: 0, count: n)
        let dFarCheck = distanceToOne(of: farSide, width: w, height: h, cap: Float(options.edgeGrow + r + 3))
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                guard mask[i] == 1 else { continue }
                let isBoundary =
                    (x > 0 && mask[i - 1] == 0 && peeled[i - 1] == 0) ||
                    (x + 1 < w && mask[i + 1] == 0 && peeled[i + 1] == 0) ||
                    (y > 0 && mask[i - w] == 0 && peeled[i - w] == 0) ||
                    (y + 1 < h && mask[i + w] == 0 && peeled[i + w] == 0)
                if isBoundary && dFarCheck[i] <= Float(options.edgeGrow + r + 2) {
                    cliffEdge[i] = 1
                }
            }
        }
        guard cliffEdge.contains(1) else { return nil }

        // CRITICAL: Seed foreground depth propagation ONLY from strictly-interior foreground pixels
        // (eroded inward past the soft cliff ramp), NOT from half-way cliff-ramp pixels! Otherwise
        // boundary vertices inherit mid-cliff depths and stretch into horizontal sawtooth spikes at
        // oblique viewing angles.
        let rampErode = Float(r + 2)
        let dToCliff = distanceToOne(of: cliffEdge, width: w, height: h, cap: rampErode + 2)
        var interiorSeed = [UInt8](repeating: 0, count: n)
        var anyInterior = false
        for i in 0..<n where coreMask[i] == 1 && dToCliff[i] > rampErode {
            interiorSeed[i] = 1
            anyInterior = true
        }
        var depthSurface = propagateDepthOutward(
            z: z, seedMask: anyInterior ? interiorSeed : coreMask,
            width: w, height: h, maxSteps: r + options.edgeGrow + 12
        )
        // Lightly smooth the propagated depth band outside `interiorSeed` so Manhattan BFS
        // boundaries never introduce subtle depth waves along curved silhouettes.
        smoothPropagatedDepth(&depthSurface, locked: interiorSeed, width: w, height: h)
        return PeeledLayerResult(mask: mask, cliffEdge: cliffEdge, coreMask: coreMask, depthSurface: depthSurface)
    }

    /// Builds every plate. `rgba` is the picture at the depth map's size.
    public static func build(
        rgba: [UInt8], depth: PlateDepth, options: Options = Options(), filler: PlateFiller = ExemplarInpaintFiller()
    ) async throws -> DepthPlateSet {
        precondition(rgba.count == depth.width * depth.height * 4)
        let plan = plan(depth: depth, options: options)
        let n = depth.width * depth.height
        var plates: [DepthPlate] = []
        plates.reserveCapacity(plan.drawn.count)

        for k in 0..<plan.drawn.count {
            let baseZ = plan.depthOverride[k] ?? depth.values
            var request = PlateFillRequest(
                width: depth.width, height: depth.height, rgba: rgba, depth: baseZ,
                source: plan.source[k], fill: plan.fill[k])
            let filledCount = plan.fill[k].reduce(0) { $0 + Int($1) }
            if filledCount > 0 { request = try await filler.fill(request) }
            var out = request.rgba
            var z = request.depth
            var minZ: Float = 1, maxZ: Float = 0
            // Slight front bias for peeled foreground layers so they cleanly win the depth test
            // where they overlap the continuous base on non-cliff interior transitions.
            let layerBias: Float = Float(k) * 0.001
            for i in 0..<n {
                let drawn = plan.drawn[k][i] == 1
                out[i * 4 + 3] = drawn ? 255 : 0
                if plan.fill[k][i] == 1 {
                    // Ensure filled background sits strictly behind the occluder above it.
                    let ceiling = max(0, depth.values[i] - options.hiddenGap)
                    if z[i] > ceiling { z[i] = ceiling }
                } else if drawn {
                    z[i] = min(1, z[i] + layerBias)
                }
                if drawn {
                    if z[i] < minZ { minZ = z[i] }
                    if z[i] > maxZ { maxZ = z[i] }
                }
            }
            if minZ > maxZ { minZ = 0; maxZ = 1 }
            plates.append(DepthPlate(
                lower: minZ, upper: maxZ,
                rgba: out, depth: z, filledPixels: filledCount))
        }
        return DepthPlateSet(width: depth.width, height: depth.height, plates: plates)
    }

    // MARK: Morphology & Connected Components

    /// Separable sliding-window min & max over active (`peeled == 0`) pixels.
    private static func localMinMax(
        _ z: [Float], active peeled: [UInt8], width w: Int, height h: Int, radius r: Int
    ) -> (min: [Float], max: [Float]) {
        let n = w * h
        var hMin = [Float](repeating: Float.infinity, count: n)
        var hMax = [Float](repeating: -Float.infinity, count: n)
        for y in 0..<h {
            let row = y * w
            for x in 0..<w {
                var lo = Float.infinity, hi = -Float.infinity
                let x0 = max(0, x - r), x1 = min(w - 1, x + r)
                for xx in x0...x1 where peeled[row + xx] == 0 {
                    let v = z[row + xx]
                    if v < lo { lo = v }
                    if v > hi { hi = v }
                }
                hMin[row + x] = lo
                hMax[row + x] = hi
            }
        }
        var outMin = [Float](repeating: 0, count: n)
        var outMax = [Float](repeating: 0, count: n)
        for y in 0..<h {
            let y0 = max(0, y - r), y1 = min(h - 1, y + r)
            for x in 0..<w {
                var lo = Float.infinity, hi = -Float.infinity
                for yy in y0...y1 {
                    let idx = yy * w + x
                    if hMin[idx] < lo { lo = hMin[idx] }
                    if hMax[idx] > hi { hi = hMax[idx] }
                }
                let i = y * w + x
                outMin[i] = lo.isFinite ? lo : z[i]
                outMax[i] = hi.isFinite ? hi : z[i]
            }
        }
        return (outMin, outMax)
    }

    /// 5×5 majority filter on a binary mask to iron out jagged low-res depth-map staircase edges.
    private static func smoothMaskContour(_ mask: inout [UInt8], active peeled: [UInt8], width w: Int, height h: Int) {
        guard w >= 5, h >= 5 else { return }
        var out = mask
        for y in 2..<(h - 2) {
            for x in 2..<(w - 2) {
                let i = y * w + x
                guard peeled[i] == 0 else { continue }
                var sum = 0
                for dy in -2...2 {
                    let row = (y + dy) * w
                    for dx in -2...2 {
                        sum += Int(mask[row + x + dx])
                    }
                }
                out[i] = sum >= 13 ? 1 : 0
            }
        }
        mask = out
    }

    /// Two 3×3 smoothing passes on propagated (non-locked) depth values so silhouettes have smooth depth.
    private static func smoothPropagatedDepth(_ z: inout [Float], locked: [UInt8], width w: Int, height h: Int) {
        guard w >= 3, h >= 3 else { return }
        var tmp = z
        for _ in 0..<2 {
            for y in 1..<(h - 1) {
                let row = y * w
                for x in 1..<(w - 1) {
                    let i = row + x
                    guard locked[i] == 0 else { continue }
                    tmp[i] = (4 * z[i] + 2 * (z[i - 1] + z[i + 1] + z[i - w] + z[i + w])
                              + z[i - w - 1] + z[i - w + 1] + z[i + w - 1] + z[i + w + 1]) / 16
                }
            }
            z = tmp
        }
    }

    private static func removeSmallComponents(_ mask: inout [UInt8], width w: Int, height h: Int, minArea: Int) {
        let n = w * h
        var visited = [Bool](repeating: false, count: n)
        var queue = [Int]()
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
            if queue.count < minArea {
                for idx in queue { mask[idx] = 0 }
            }
        }
    }

    private static func fillSmallHoles(_ mask: inout [UInt8], width w: Int, height h: Int, maxHoleArea: Int) {
        let n = w * h
        var visited = [Bool](repeating: false, count: n)
        var queue = [Int]()
        for start in 0..<n where mask[start] == 0 && !visited[start] {
            visited[start] = true
            queue.removeAll(keepingCapacity: true)
            queue.append(start)
            var touchesBorder = false
            var head = 0
            while head < queue.count {
                let cur = queue[head]; head += 1
                let cx = cur % w, cy = cur / w
                if cx == 0 || cx == w - 1 || cy == 0 || cy == h - 1 { touchesBorder = true }
                if cx > 0 && mask[cur - 1] == 0 && !visited[cur - 1] { visited[cur - 1] = true; queue.append(cur - 1) }
                if cx + 1 < w && mask[cur + 1] == 0 && !visited[cur + 1] { visited[cur + 1] = true; queue.append(cur + 1) }
                if cy > 0 && mask[cur - w] == 0 && !visited[cur - w] { visited[cur - w] = true; queue.append(cur - w) }
                if cy + 1 < h && mask[cur + w] == 0 && !visited[cur + w] { visited[cur + w] = true; queue.append(cur + w) }
            }
            if !touchesBorder && queue.count <= maxHoleArea {
                for idx in queue { mask[idx] = 1 }
            }
        }
    }

    /// Propagates interior foreground depth outward into the expanded silhouette rim and border skirt
    /// via multi-source BFS so foreground triangles never bend backward into a cliff.
    private static func propagateDepthOutward(
        z: [Float], seedMask: [UInt8], width w: Int, height h: Int, maxSteps: Int
    ) -> [Float] {
        let n = w * h
        var out = z
        var dist = [Int32](repeating: -1, count: n)
        var queue = [Int]()
        queue.reserveCapacity(n / 4)
        for i in 0..<n where seedMask[i] == 1 {
            dist[i] = 0
            queue.append(i)
        }
        var head = 0
        while head < queue.count {
            let cur = queue[head]; head += 1
            let d = dist[cur]
            if d >= maxSteps { continue }
            let cx = cur % w, cy = cur / w
            let val = out[cur]
            @inline(__always) func spread(_ nb: Int) {
                guard dist[nb] < 0 else { return }
                dist[nb] = d + 1
                out[nb] = val
                queue.append(nb)
            }
            if cx > 0 { spread(cur - 1) }
            if cx + 1 < w { spread(cur + 1) }
            if cy > 0 { spread(cur - w) }
            if cy + 1 < h { spread(cur + w) }
        }
        return out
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

/// Smooth bilinear push-pull fill with no model: a weighted pyramid average of
/// trustworthy far-side `source` pixels pulled back down with bilinear interpolation
/// so made-up pixels continue the surrounding background smoothly without blocky steps.
public struct PushPullFiller: PlateFiller {
    public init() {}

    public func fill(_ request: PlateFillRequest) async throws -> PlateFillRequest {
        var r = request
        let w = r.width, h = r.height
        // Channels: R, G, B, depth, weight.
        var level0 = [Float](repeating: 0, count: w * h * 5)
        for i in 0..<(w * h) where r.source[i] == 1 {
            level0[i * 5] = Float(r.rgba[i * 4])
            level0[i * 5 + 1] = Float(r.rgba[i * 4 + 1])
            level0[i * 5 + 2] = Float(r.rgba[i * 4 + 2])
            level0[i * 5 + 3] = r.depth[i]
            level0[i * 5 + 4] = 1
        }
        var levels: [(w: Int, h: Int, data: [Float])] = [(w, h, level0)]
        // Push: halve with weighted sum.
        while let last = levels.last, last.w > 1 || last.h > 1 {
            let nw = max(1, (last.w + 1) / 2), nh = max(1, (last.h + 1) / 2)
            var next = [Float](repeating: 0, count: nw * nh * 5)
            for y in 0..<last.h {
                let ny = y / 2
                for x in 0..<last.w {
                    let s = (y * last.w + x) * 5, d = (ny * nw + x / 2) * 5
                    next[d] += last.data[s]
                    next[d + 1] += last.data[s + 1]
                    next[d + 2] += last.data[s + 2]
                    next[d + 3] += last.data[s + 3]
                    next[d + 4] += last.data[s + 4]
                }
            }
            levels.append((nw, nh, next))
            if levels.count > 14 { break }
        }
        // Pull: from coarsest down to finest using bilinear interpolation of the parent level
        // and smooth alpha-blending wherever a level only has partial source coverage.
        var parent: (w: Int, h: Int, mean: [Float], has: [Bool])? = nil
        for li in stride(from: levels.count - 1, through: 0, by: -1) {
            let lv = levels[li]
            let lw = lv.w, lh = lv.h
            var mean = [Float](repeating: 0, count: lw * lh * 4)
            var has = [Bool](repeating: false, count: lw * lh)
            for y in 0..<lh {
                for x in 0..<lw {
                    let i = y * lw + x
                    let wgt = lv.data[i * 5 + 4]
                    if wgt >= 1.0 && li == 0 {
                        mean[i * 4] = lv.data[i * 5] / wgt
                        mean[i * 4 + 1] = lv.data[i * 5 + 1] / wgt
                        mean[i * 4 + 2] = lv.data[i * 5 + 2] / wgt
                        mean[i * 4 + 3] = lv.data[i * 5 + 3] / wgt
                        has[i] = true
                        continue
                    }
                    // Bilinear sample from parent level.
                    var p0: Float = 0, p1: Float = 0, p2: Float = 0, p3: Float = 0, pW: Float = 0
                    if let p = parent {
                        let fx = (Float(x) + 0.5) * 0.5 - 0.5
                        let fy = (Float(y) + 0.5) * 0.5 - 0.5
                        let x0 = max(0, min(Int(fx.rounded(.down)), p.w - 1))
                        let y0 = max(0, min(Int(fy.rounded(.down)), p.h - 1))
                        let x1 = min(x0 + 1, p.w - 1)
                        let y1 = min(y0 + 1, p.h - 1)
                        let tx = max(0, min(fx - Float(x0), 1))
                        let ty = max(0, min(fy - Float(y0), 1))
                        let coords: [(Int, Int, Float)] = [
                            (x0, y0, (1 - tx) * (1 - ty)),
                            (x1, y0, tx * (1 - ty)),
                            (x0, y1, (1 - tx) * ty),
                            (x1, y1, tx * ty),
                        ]
                        for (px, py, bw) in coords where bw > 0 {
                            let pi = py * p.w + px
                            if p.has[pi] {
                                p0 += p.mean[pi * 4] * bw
                                p1 += p.mean[pi * 4 + 1] * bw
                                p2 += p.mean[pi * 4 + 2] * bw
                                p3 += p.mean[pi * 4 + 3] * bw
                                pW += bw
                            }
                        }
                    }
                    if wgt > 0 && pW > 0 {
                        // Smoothly blend partial-coverage pyramid cells with bilinear parent.
                        let alpha = min(wgt, 1.0)
                        let invP = (1 - alpha) / pW
                        let invL = alpha / wgt
                        mean[i * 4] = lv.data[i * 5] * invL + p0 * invP
                        mean[i * 4 + 1] = lv.data[i * 5 + 1] * invL + p1 * invP
                        mean[i * 4 + 2] = lv.data[i * 5 + 2] * invL + p2 * invP
                        mean[i * 4 + 3] = lv.data[i * 5 + 3] * invL + p3 * invP
                        has[i] = true
                    } else if wgt > 0 {
                        mean[i * 4] = lv.data[i * 5] / wgt
                        mean[i * 4 + 1] = lv.data[i * 5 + 1] / wgt
                        mean[i * 4 + 2] = lv.data[i * 5 + 2] / wgt
                        mean[i * 4 + 3] = lv.data[i * 5 + 3] / wgt
                        has[i] = true
                    } else if pW > 0 {
                        mean[i * 4] = p0 / pW
                        mean[i * 4 + 1] = p1 / pW
                        mean[i * 4 + 2] = p2 / pW
                        mean[i * 4 + 3] = p3 / pW
                        has[i] = true
                    }
                }
            }
            parent = (lw, lh, mean, has)
        }
        guard let finest = parent else { return r }
        var color = finest.mean
        let fillMask = r.fill
        for _ in 0..<2 { separableSmooth(&color, width: w, height: h, mask: fillMask, radius: 3) }
        for i in 0..<(w * h) where r.fill[i] == 1 && finest.has[i] {
            r.rgba[i * 4] = UInt8(max(0, min(255, color[i * 4] + 0.5)))
            r.rgba[i * 4 + 1] = UInt8(max(0, min(255, color[i * 4 + 1] + 0.5)))
            r.rgba[i * 4 + 2] = UInt8(max(0, min(255, color[i * 4 + 2] + 0.5)))
            r.depth[i] = color[i * 4 + 3]
        }
        return r
    }

    private func separableSmooth(_ a: inout [Float], width w: Int, height h: Int, mask: [UInt8], radius: Int) {
        var tmp = a
        for y in 0..<h {
            let row = y * w
            for x in 0..<w where mask[row + x] == 1 {
                var s0: Float = 0, s1: Float = 0, s2: Float = 0, s3: Float = 0, count: Float = 0
                for xx in max(0, x - radius)...min(w - 1, x + radius) {
                    let j = (row + xx) * 4
                    s0 += a[j]; s1 += a[j + 1]; s2 += a[j + 2]; s3 += a[j + 3]; count += 1
                }
                let i = (row + x) * 4
                tmp[i] = s0 / count; tmp[i + 1] = s1 / count; tmp[i + 2] = s2 / count; tmp[i + 3] = s3 / count
            }
        }
        var out = tmp
        for y in 0..<h {
            for x in 0..<w where mask[y * w + x] == 1 {
                var s0: Float = 0, s1: Float = 0, s2: Float = 0, s3: Float = 0, count: Float = 0
                for yy in max(0, y - radius)...min(h - 1, y + radius) {
                    let j = (yy * w + x) * 4
                    s0 += tmp[j]; s1 += tmp[j + 1]; s2 += tmp[j + 2]; s3 += tmp[j + 3]; count += 1
                }
                let i = (y * w + x) * 4
                out[i] = s0 / count; out[i + 1] = s1 / count; out[i + 2] = s2 / count; out[i + 3] = s3 / count
            }
        }
        a = out
    }
}
