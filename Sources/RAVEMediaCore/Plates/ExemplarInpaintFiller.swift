/*
 RAVEMediaCore - Structure-Preserving Exemplar Inpaint Filler

 Fills disoccluded background strips behind peeled foreground silhouettes in two stages:
   1. Local boundary-guided directional diffusion (horizontal + 2D Voronoi + masked
      harmonic relaxation) for colour-accurate, horizon-preserving initialization and depth.
   2. Coarse-to-fine PatchMatch exemplar synthesis strictly copying from `source == 1`
      far-side background patches so filled regions preserve real photo texture, bokeh,
      and structures without global colour averaging or neural-model colour shifts.

 Foundation only; deterministic; builds and tests on Linux.
 */

import Foundation

public struct ExemplarInpaintFiller: PlateFiller {
    public init() {}

    public func fill(_ request: PlateFillRequest) async throws -> PlateFillRequest {
        var r = request
        let w = r.width, h = r.height, n = w * h
        guard w >= 4, h >= 4 else { return r }

        var fillIndices: [Int] = []
        fillIndices.reserveCapacity(n / 8)
        for i in 0..<n where r.fill[i] == 1 { fillIndices.append(i) }
        guard !fillIndices.isEmpty else { return r }

        // Stage 1: Local boundary-guided directional fill (RGB + depth).
        var workR = [Float](repeating: 0, count: n)
        var workG = [Float](repeating: 0, count: n)
        var workB = [Float](repeating: 0, count: n)
        var workZ = r.depth
        for i in 0..<n {
            workR[i] = Float(r.rgba[i * 4])
            workG[i] = Float(r.rgba[i * 4 + 1])
            workB[i] = Float(r.rgba[i * 4 + 2])
        }

        // Only consider pixels strictly inside `source == 1` as trustworthy far-side colour/depth.
        // Build 2D nearest-source Voronoi via multi-source BFS from `source == 1` pixels.
        let (nearestSrc, nearestDist) = Self.voronoiFromMask(r.source, width: w, height: h)

        // Horizontal row-scan to nearest left/right `source == 1` pixels (preserves horizons, walls, floors).
        let maxHoriz = max(w / 3, 256)
        var leftSrc = [Int32](repeating: -1, count: n)
        var leftDist = [Int32](repeating: Int32.max, count: n)
        var rightSrc = [Int32](repeating: -1, count: n)
        var rightDist = [Int32](repeating: Int32.max, count: n)
        for y in 0..<h {
            let row = y * w
            var last: Int32 = -1
            var d: Int32 = 0
            for x in 0..<w {
                let i = row + x
                if r.source[i] == 1 {
                    last = Int32(i); d = 0
                } else if last >= 0 {
                    d += 1
                    if d <= Int32(maxHoriz) {
                        leftSrc[i] = last; leftDist[i] = d
                    }
                }
            }
            last = -1; d = 0
            for x in stride(from: w - 1, through: 0, by: -1) {
                let i = row + x
                if r.source[i] == 1 {
                    last = Int32(i); d = 0
                } else if last >= 0 {
                    d += 1
                    if d <= Int32(maxHoriz) {
                        rightSrc[i] = last; rightDist[i] = d
                    }
                }
            }
        }

        // Initialize every non-source pixel (including both `fill == 1` and the `edgeMargin` ring)
        // from its local horizontal + 2D nearest `source == 1` pixels so masked harmonic smoothing
        // never pulls foreground colour across the `edgeMargin` gap.
        for i in 0..<n where r.source[i] == 0 {
            let ns = Int(nearestSrc[i])
            guard ns >= 0 else { continue }
            let nd = max(Float(nearestDist[i]), 1)
            let ls = Int(leftSrc[i]), rs = Int(rightSrc[i])

            var hr: Float = 0, hg: Float = 0, hb: Float = 0, hz: Float = 0
            var hasHoriz = false
            var minHD: Float = .infinity
            if ls >= 0 && rs >= 0 {
                let ld = Float(leftDist[i]), rd = Float(rightDist[i])
                let wl = 1.0 / (ld + 1.0)
                let wr = 1.0 / (rd + 1.0)
                let inv = 1.0 / (wl + wr)
                hr = (Float(r.rgba[ls * 4]) * wl + Float(r.rgba[rs * 4]) * wr) * inv
                hg = (Float(r.rgba[ls * 4 + 1]) * wl + Float(r.rgba[rs * 4 + 1]) * wr) * inv
                hb = (Float(r.rgba[ls * 4 + 2]) * wl + Float(r.rgba[rs * 4 + 2]) * wr) * inv
                hz = (r.depth[ls] * wl + r.depth[rs] * wr) * inv
                minHD = min(ld, rd)
                hasHoriz = true
            } else if ls >= 0 {
                hr = Float(r.rgba[ls * 4]); hg = Float(r.rgba[ls * 4 + 1]); hb = Float(r.rgba[ls * 4 + 2])
                hz = r.depth[ls]; minHD = Float(leftDist[i]); hasHoriz = true
            } else if rs >= 0 {
                hr = Float(r.rgba[rs * 4]); hg = Float(r.rgba[rs * 4 + 1]); hb = Float(r.rgba[rs * 4 + 2])
                hz = r.depth[rs]; minHD = Float(rightDist[i]); hasHoriz = true
            }

            let nr = Float(r.rgba[ns * 4]), ng = Float(r.rgba[ns * 4 + 1]), nb = Float(r.rgba[ns * 4 + 2])
            let nz = r.depth[ns]

            if hasHoriz {
                // Favor horizontal continuation when a horizontal source is reasonably close,
                // smoothly transitioning to 2D nearest near tops/bottoms of occluders.
                let ratio = minHD / (nd + 1.0)
                let hWeight: Float = ratio <= 2.2 ? 0.78 : (ratio <= 4.0 ? 0.45 : 0.15)
                let nWeight = 1.0 - hWeight
                workR[i] = hr * hWeight + nr * nWeight
                workG[i] = hg * hWeight + ng * nWeight
                workB[i] = hb * hWeight + nb * nWeight
                workZ[i] = hz * hWeight + nz * nWeight
            } else {
                workR[i] = nr; workG[i] = ng; workB[i] = nb; workZ[i] = nz
            }
        }

        // Masked Gauss-Seidel harmonic relaxation on non-source pixels (keeps `source == 1` pinned)
        // to remove any Voronoi creases while preserving horizontal gradients and local colours.
        var nonSourceIndices: [Int] = []
        nonSourceIndices.reserveCapacity(n / 4)
        for y in 1..<(h - 1) {
            let row = y * w
            for x in 1..<(w - 1) {
                let i = row + x
                if r.source[i] == 0 { nonSourceIndices.append(i) }
            }
        }
        for _ in 0..<10 {
            for i in nonSourceIndices {
                // Slightly anisotropic (horizontal-favoring) 4-neighbor harmonic stencil.
                workR[i] = (0.30 * (workR[i - 1] + workR[i + 1]) + 0.20 * (workR[i - w] + workR[i + w]))
                workG[i] = (0.30 * (workG[i - 1] + workG[i + 1]) + 0.20 * (workG[i - w] + workG[i + w]))
                workB[i] = (0.30 * (workB[i - 1] + workB[i + 1]) + 0.20 * (workB[i - w] + workB[i + w]))
                workZ[i] = (0.25 * (workZ[i - 1] + workZ[i + 1] + workZ[i - w] + workZ[i + w]))
            }
        }

        // Stage 2: Coarse-to-fine PatchMatch exemplar texture synthesis strictly from `source == 1`.
        // Skip PatchMatch on tiny synthetic images (< 32 px) where Stage 1 is already exact.
        if min(w, h) >= 32 {
            Self.patchMatchSynthesize(
                workR: &workR, workG: &workG, workB: &workB,
                origRGBA: r.rgba, source: r.source, fill: r.fill,
                width: w, height: h
            )
        }

        for i in fillIndices {
            r.rgba[i * 4] = UInt8(max(0, min(255, workR[i] + 0.5)))
            r.rgba[i * 4 + 1] = UInt8(max(0, min(255, workG[i] + 0.5)))
            r.rgba[i * 4 + 2] = UInt8(max(0, min(255, workB[i] + 0.5)))
            r.depth[i] = workZ[i]
        }
        return r
    }

    // MARK: - Coarse-to-Fine PatchMatch Exemplar Synthesis

    private static func patchMatchSynthesize(
        workR: inout [Float], workG: inout [Float], workB: inout [Float],
        origRGBA: [UInt8], source: [UInt8], fill: [UInt8],
        width w: Int, height h: Int
    ) {
        let n = w * h
        let pr = 2 // 5x5 patches

        // Build half-resolution level for coarse structure alignment, then refine at full working res.
        let cw = max(16, w / 2), ch = max(16, h / 2), cn = cw * ch
        var cWorkR = [Float](repeating: 0, count: cn)
        var cWorkG = [Float](repeating: 0, count: cn)
        var cWorkB = [Float](repeating: 0, count: cn)
        var cOrigR = [Float](repeating: 0, count: cn)
        var cOrigG = [Float](repeating: 0, count: cn)
        var cOrigB = [Float](repeating: 0, count: cn)
        var cSource = [UInt8](repeating: 0, count: cn)
        var cFill = [UInt8](repeating: 0, count: cn)

        for cy in 0..<ch {
            let sy = min(cy * 2, h - 1), sy1 = min(sy + 1, h - 1)
            for cx in 0..<cw {
                let sx = min(cx * 2, w - 1), sx1 = min(sx + 1, w - 1)
                let i00 = sy * w + sx, i10 = sy * w + sx1, i01 = sy1 * w + sx, i11 = sy1 * w + sx1
                let ci = cy * cw + cx
                cWorkR[ci] = 0.25 * (workR[i00] + workR[i10] + workR[i01] + workR[i11])
                cWorkG[ci] = 0.25 * (workG[i00] + workG[i10] + workG[i01] + workG[i11])
                cWorkB[ci] = 0.25 * (workB[i00] + workB[i10] + workB[i01] + workB[i11])
                cOrigR[ci] = 0.25 * (Float(origRGBA[i00 * 4]) + Float(origRGBA[i10 * 4]) + Float(origRGBA[i01 * 4]) + Float(origRGBA[i11 * 4]))
                cOrigG[ci] = 0.25 * (Float(origRGBA[i00 * 4 + 1]) + Float(origRGBA[i10 * 4 + 1]) + Float(origRGBA[i01 * 4 + 1]) + Float(origRGBA[i11 * 4 + 1]))
                cOrigB[ci] = 0.25 * (Float(origRGBA[i00 * 4 + 2]) + Float(origRGBA[i10 * 4 + 2]) + Float(origRGBA[i01 * 4 + 2]) + Float(origRGBA[i11 * 4 + 2]))
                // Strict source: all 4 fine pixels must be trustworthy `source == 1`.
                cSource[ci] = (source[i00] == 1 && source[i10] == 1 && source[i01] == 1 && source[i11] == 1) ? 1 : 0
                cFill[ci] = (fill[i00] == 1 || fill[i10] == 1 || fill[i01] == 1 || fill[i11] == 1) ? 1 : 0
            }
        }

        // Run 2 EM passes at coarse level.
        let coarseNN = runPatchMatchLevel(
            workR: &cWorkR, workG: &cWorkG, workB: &cWorkB,
            origR: cOrigR, origG: cOrigG, origB: cOrigB,
            source: cSource, fill: cFill,
            width: cw, height: ch, patchRadius: pr,
            initNNX: nil, initNNY: nil,
            emPasses: 2, pmIterations: 5, maxSearchR: max(48, min(cw, ch) / 4)
        )

        // Upsample coarse NNF to initialize fine level, and blend coarse synthesized colour into fine `work`.
        var fineInitX: [Int32]? = nil
        var fineInitY: [Int32]? = nil
        if let cnn = coarseNN {
            var ix = [Int32](repeating: -1, count: n)
            var iy = [Int32](repeating: -1, count: n)
            for y in 0..<h {
                let cy = min(y / 2, ch - 1)
                for x in 0..<w {
                    let i = y * w + x
                    guard fill[i] == 1 else { continue }
                    let ci = cy * cw + min(x / 2, cw - 1)
                    if cnn.x[ci] >= 0 {
                        ix[i] = min(Int32(w - 1 - pr), max(Int32(pr), cnn.x[ci] * 2 + Int32(x & 1)))
                        iy[i] = min(Int32(h - 1 - pr), max(Int32(pr), cnn.y[ci] * 2 + Int32(y & 1)))
                    }
                    workR[i] = cWorkR[ci]
                    workG[i] = cWorkG[ci]
                    workB[i] = cWorkB[ci]
                }
            }
            fineInitX = ix
            fineInitY = iy
        }

        // Prepare fine original channels.
        var fOrigR = [Float](repeating: 0, count: n)
        var fOrigG = [Float](repeating: 0, count: n)
        var fOrigB = [Float](repeating: 0, count: n)
        for i in 0..<n {
            fOrigR[i] = Float(origRGBA[i * 4])
            fOrigG[i] = Float(origRGBA[i * 4 + 1])
            fOrigB[i] = Float(origRGBA[i * 4 + 2])
        }

        // Run 1 crisp EM pass at full working resolution to restore fine texture, grain, and bokeh.
        _ = runPatchMatchLevel(
            workR: &workR, workG: &workG, workB: &workB,
            origR: fOrigR, origG: fOrigG, origB: fOrigB,
            source: source, fill: fill,
            width: w, height: h, patchRadius: pr,
            initNNX: fineInitX, initNNY: fineInitY,
            emPasses: 1, pmIterations: 3, maxSearchR: max(64, min(w, h) / 5)
        )
    }

    private static func runPatchMatchLevel(
        workR: inout [Float], workG: inout [Float], workB: inout [Float],
        origR: [Float], origG: [Float], origB: [Float],
        source: [UInt8], fill: [UInt8],
        width w: Int, height h: Int, patchRadius pr: Int,
        initNNX: [Int32]?, initNNY: [Int32]?,
        emPasses: Int, pmIterations: Int, maxSearchR: Int
    ) -> (x: [Int32], y: [Int32])? {
        let n = w * h
        guard w > pr * 2 + 2, h > pr * 2 + 2 else { return nil }

        // A pixel (sx, sy) is a valid exemplar patch center iff the ENTIRE (2*pr+1)x(2*pr+1) patch is `source == 1`.
        var validPatch = [UInt8](repeating: 0, count: n)
        var anyValid = false
        for y in pr..<(h - pr) {
            for x in pr..<(w - pr) {
                var ok = true
                outer: for dy in -pr...pr {
                    let row = (y + dy) * w
                    for dx in -pr...pr {
                        if source[row + x + dx] == 0 { ok = false; break outer }
                    }
                }
                if ok { validPatch[y * w + x] = 1; anyValid = true }
            }
        }
        guard anyValid else { return nil }

        // Build target mask = `fill == 1` (plus 1px border inside valid range) and collect bounding box.
        var minX = w, maxX = -1, minY = h, maxY = -1
        for y in pr..<(h - pr) {
            let row = y * w
            for x in pr..<(w - pr) where fill[row + x] == 1 {
                if x < minX { minX = x }; if x > maxX { maxX = x }
                if y < minY { minY = y }; if y > maxY { maxY = y }
            }
        }
        guard minX <= maxX, minY <= maxY else { return nil }

        // Nearest valid patch center for fallback initialization.
        let (nearestValid, _) = voronoiFromMask(validPatch, width: w, height: h)

        var nnX = [Int32](repeating: -1, count: n)
        var nnY = [Int32](repeating: -1, count: n)
        var nnCost = [Float](repeating: .infinity, count: n)

        // Deterministic fast PRNG (xorshift64*).
        var rng: UInt64 = 0x9E37_79B9_7F4A_7C15
        @inline(__always) func nextInt(_ bound: Int) -> Int {
            rng ^= rng >> 12; rng ^= rng << 25; rng ^= rng >> 27
            let val = rng &* 0x2545_F491_4F6C_DD1D
            return Int(val % UInt64(max(bound, 1)))
        }

        for y in minY...maxY {
            let row = y * w
            for x in minX...maxX {
                let i = row + x
                guard fill[i] == 1 else { continue }
                var sx: Int = -1, sy: Int = -1
                if let ix = initNNX, let iy = initNNY, ix[i] >= 0 {
                    let cx = Int(ix[i]), cy = Int(iy[i])
                    if cx >= pr && cx < w - pr && cy >= pr && cy < h - pr && validPatch[cy * w + cx] == 1 {
                        sx = cx; sy = cy
                    }
                }
                if sx < 0 {
                    let nv = Int(nearestValid[i])
                    if nv >= 0 {
                        let baseX = nv % w, baseY = nv / w
                        sx = baseX; sy = baseY
                        // Jitter initial seed within a small valid local neighborhood so entire rows
                        // don't collapse onto a single boundary pixel and streak horizontally/vertically.
                        let jitR = min(24, max(8, maxSearchR / 3))
                        let xLo = max(pr, baseX - jitR), xHi = min(w - 1 - pr, baseX + jitR)
                        let yLo = max(pr, baseY - jitR / 2), yHi = min(h - 1 - pr, baseY + jitR / 2)
                        for _ in 0..<4 {
                            let cx = xLo + nextInt(xHi - xLo + 1)
                            let cy = yLo + nextInt(yHi - yLo + 1)
                            if validPatch[cy * w + cx] == 1 { sx = cx; sy = cy; break }
                        }
                    }
                }
                guard sx >= 0 else { continue }
                nnX[i] = Int32(sx)
                nnY[i] = Int32(sy)
            }
        }

        let invMaxR2: Float = 1.0 / Float(max(maxSearchR * maxSearchR, 1))

        @inline(__always) func patchCost(
            tx: Int, ty: Int, sx: Int, sy: Int,
            wr: UnsafeBufferPointer<Float>, wg: UnsafeBufferPointer<Float>, wb: UnsafeBufferPointer<Float>,
            or: UnsafeBufferPointer<Float>, og: UnsafeBufferPointer<Float>, ob: UnsafeBufferPointer<Float>,
            src: UnsafeBufferPointer<UInt8>, best: Float
        ) -> Float {
            // Mild locality preference so nearby coherent background beats distant coincidence.
            let ddx = Float(sx - tx), ddy = Float(sy - ty)
            var sum: Float = (ddx * ddx + 2.5 * ddy * ddy) * invMaxR2 * 220.0
            if sum >= best { return sum }
            for dy in -pr...pr {
                let tRow = (ty + dy) * w
                let sRow = (sy + dy) * w
                for dx in -pr...pr {
                    let ti = tRow + tx + dx
                    let si = sRow + sx + dx
                    let dr = wr[ti] - or[si]
                    let dg = wg[ti] - og[si]
                    let db = wb[ti] - ob[si]
                    // Anchor strongly on known `source == 1` pixels at the hole boundary.
                    let wt: Float = src[ti] == 1 ? 3.0 : 1.0
                    sum += (dr * dr + dg * dg + db * db) * wt
                }
                if sum >= best { return sum }
            }
            return sum
        }

        for _ in 0..<emPasses {
            workR.withUnsafeBufferPointer { wr in
                workG.withUnsafeBufferPointer { wg in
                    workB.withUnsafeBufferPointer { wb in
                        origR.withUnsafeBufferPointer { or in
                            origG.withUnsafeBufferPointer { og in
                                origB.withUnsafeBufferPointer { ob in
                                    source.withUnsafeBufferPointer { src in
                                        validPatch.withUnsafeBufferPointer { vp in
                                            // Recompute costs against updated working image.
                                            for y in minY...maxY {
                                                let row = y * w
                                                for x in minX...maxX {
                                                    let i = row + x
                                                    guard fill[i] == 1, nnX[i] >= 0 else { continue }
                                                    nnCost[i] = patchCost(
                                                        tx: x, ty: y, sx: Int(nnX[i]), sy: Int(nnY[i]),
                                                        wr: wr, wg: wg, wb: wb, or: or, og: og, ob: ob, src: src, best: .infinity
                                                    )
                                                }
                                            }

                                            for iter in 0..<pmIterations {
                                                let forward = (iter % 2 == 0)
                                                let yRange = forward ? Array(minY...maxY) : Array((minY...maxY).reversed())
                                                let xRange = forward ? Array(minX...maxX) : Array((minX...maxX).reversed())
                                                let step = forward ? -1 : 1

                                                for y in yRange {
                                                    let row = y * w
                                                    for x in xRange {
                                                        let i = row + x
                                                        guard fill[i] == 1, nnX[i] >= 0 else { continue }
                                                        var bestX = Int(nnX[i])
                                                        var bestY = Int(nnY[i])
                                                        var bestC = nnCost[i]

                                                        // 1. Spatial propagation from already-updated neighbors.
                                                        let nx = x + step
                                                        if nx >= minX && nx <= maxX && fill[row + nx] == 1 && nnX[row + nx] >= 0 {
                                                            let cx = Int(nnX[row + nx]) - step
                                                            let cy = Int(nnY[row + nx])
                                                            if cx >= pr && cx < w - pr && cy >= pr && cy < h - pr && vp[cy * w + cx] == 1 {
                                                                let c = patchCost(tx: x, ty: y, sx: cx, sy: cy, wr: wr, wg: wg, wb: wb, or: or, og: og, ob: ob, src: src, best: bestC)
                                                                if c < bestC { bestC = c; bestX = cx; bestY = cy }
                                                            }
                                                        }
                                                        let ny = y + step
                                                        if ny >= minY && ny <= maxY && fill[ny * w + x] == 1 && nnX[ny * w + x] >= 0 {
                                                            let cx = Int(nnX[ny * w + x])
                                                            let cy = Int(nnY[ny * w + x]) - step
                                                            if cx >= pr && cx < w - pr && cy >= pr && cy < h - pr && vp[cy * w + cx] == 1 {
                                                                let c = patchCost(tx: x, ty: y, sx: cx, sy: cy, wr: wr, wg: wg, wb: wb, or: or, og: og, ob: ob, src: src, best: bestC)
                                                                if c < bestC { bestC = c; bestX = cx; bestY = cy }
                                                            }
                                                        }

                                                        // 2. Exponentially shrinking random local search (favoring same-elevation bands).
                                                        var rad = maxSearchR
                                                        while rad >= 2 {
                                                            let vRad = max(2, rad / 2)
                                                            let xLo = max(pr, bestX - rad), xHi = min(w - 1 - pr, bestX + rad)
                                                            let yLo = max(pr, bestY - vRad), yHi = min(h - 1 - pr, bestY + vRad)
                                                            if xHi >= xLo && yHi >= yLo {
                                                                for _ in 0..<2 {
                                                                    let cx = xLo + nextInt(xHi - xLo + 1)
                                                                    let cy = yLo + nextInt(yHi - yLo + 1)
                                                                    if vp[cy * w + cx] == 1 {
                                                                        let c = patchCost(tx: x, ty: y, sx: cx, sy: cy, wr: wr, wg: wg, wb: wb, or: or, og: og, ob: ob, src: src, best: bestC)
                                                                        if c < bestC { bestC = c; bestX = cx; bestY = cy }
                                                                    }
                                                                }
                                                            }
                                                            rad >>= 1
                                                        }

                                                        nnX[i] = Int32(bestX)
                                                        nnY[i] = Int32(bestY)
                                                        nnCost[i] = bestC
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // Coherent patch voting: reconstruct every `fill == 1` pixel strictly from matched `source == 1` patches.
            var accR = [Float](repeating: 0, count: n)
            var accG = [Float](repeating: 0, count: n)
            var accB = [Float](repeating: 0, count: n)
            var accW = [Float](repeating: 0, count: n)

            for y in minY...maxY {
                let row = y * w
                for x in minX...maxX {
                    let i = row + x
                    guard fill[i] == 1, nnX[i] >= 0 else { continue }
                    let sx = Int(nnX[i]), sy = Int(nnY[i])
                    for dy in -pr...pr {
                        let ty = y + dy
                        let syy = sy + dy
                        let tRow = ty * w
                        let sRow = syy * w
                        for dx in -pr...pr {
                            let ti = tRow + x + dx
                            guard fill[ti] == 1 else { continue }
                            let si = sRow + sx + dx
                            // Center-weighted Gaussian-like vote for smooth coherent blending.
                            let wt: Float = (dx == 0 && dy == 0) ? 2.0 : ((abs(dx) <= 1 && abs(dy) <= 1) ? 1.5 : 1.0)
                            accR[ti] += origR[si] * wt
                            accG[ti] += origG[si] * wt
                            accB[ti] += origB[si] * wt
                            accW[ti] += wt
                        }
                    }
                }
            }

            for y in minY...maxY {
                let row = y * w
                for x in minX...maxX {
                    let i = row + x
                    guard fill[i] == 1, accW[i] > 0 else { continue }
                    let inv = 1.0 / accW[i]
                    workR[i] = accR[i] * inv
                    workG[i] = accG[i] * inv
                    workB[i] = accB[i] * inv
                }
            }
        }

        return (nnX, nnY)
    }

    // MARK: - Multi-source BFS Voronoi

    private static func voronoiFromMask(_ mask: [UInt8], width w: Int, height h: Int) -> (src: [Int32], dist: [Int32]) {
        let n = w * h
        var nearest = [Int32](repeating: -1, count: n)
        var dist = [Int32](repeating: -1, count: n)
        var queue = [Int]()
        queue.reserveCapacity(n / 4)

        for y in 0..<h {
            let row = y * w
            for x in 0..<w {
                let i = row + x
                guard mask[i] == 1 else { continue }
                nearest[i] = Int32(i)
                dist[i] = 0
                // Only enqueue boundary pixels of `mask == 1`.
                let isBoundary =
                    (x > 0 && mask[i - 1] == 0) ||
                    (x + 1 < w && mask[i + 1] == 0) ||
                    (y > 0 && mask[i - w] == 0) ||
                    (y + 1 < h && mask[i + w] == 0)
                if isBoundary { queue.append(i) }
            }
        }

        var head = 0
        while head < queue.count {
            let cur = queue[head]; head += 1
            let cx = cur % w, cy = cur / w
            let s = nearest[cur]
            let nd = dist[cur] + 1
            @inline(__always) func spread(_ nb: Int) {
                guard dist[nb] < 0 else { return }
                dist[nb] = nd
                nearest[nb] = s
                queue.append(nb)
            }
            if cx > 0 { spread(cur - 1) }
            if cx + 1 < w { spread(cur + 1) }
            if cy > 0 { spread(cur - w) }
            if cy + 1 < h { spread(cur + w) }
        }

        return (nearest, dist)
    }
}
