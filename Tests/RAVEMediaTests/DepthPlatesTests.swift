import Testing
@testable import RAVEMediaCore

@Suite struct DepthPlatesTests {
    /// Red square (near) on a green background (far).
    static func scene(_ w: Int = 64, _ h: Int = 48) -> (rgba: [UInt8], depth: PlateDepth) {
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        var z = [Float](repeating: 0.1, count: w * h)
        for y in 0..<h { for x in 0..<w {
            let i = y * w + x
            let inside = (20..<44).contains(x) && (12..<36).contains(y)
            rgba[i * 4] = inside ? 255 : 0; rgba[i * 4 + 1] = inside ? 0 : 255; rgba[i * 4 + 2] = 0
            if inside { z[i] = 0.9 }
        } }
        return (rgba, PlateDepth(width: w, height: h, values: z))
    }

    @Test func distanceIsExact() {
        var mask = [UInt8](repeating: 0, count: 100)
        mask[55] = 1
        let d = DepthPlateBuilder.distanceToOne(of: mask, width: 10, height: 10, cap: 50)
        #expect(d[55] == 0)
        #expect(abs(d[58] - 3) < 1e-4)
        #expect(abs(d[66] - Float(2.0).squareRoot()) < 1e-4)
    }

    @Test func fillIsFarSideColourUnderTheNearSquare() async throws {
        let (rgba, depth) = Self.scene()
        var o = DepthPlateBuilder.Options(); o.reach = 6
        let set = try await DepthPlateBuilder.build(rgba: rgba, depth: depth, options: o)
        #expect(set.plates.count == 5)
        let back = set.plates[0]
        let w = depth.width
        // Just inside the square's edge: made up, green, and drawn.
        let i = 24 * w + 22
        #expect(back.rgba[i * 4 + 3] == 255)
        #expect(back.rgba[i * 4 + 1] > 200 && back.rgba[i * 4] < 60)
        // Deep inside, beyond reach: not drawn on the back plate.
        let deep = 24 * w + 32
        #expect(back.rgba[deep * 4 + 3] == 0)
        // The square belongs to the top plate, red, and the back plate's surface never rises above its bound.
        let top = set.plates[4]
        #expect(top.rgba[deep * 4 + 3] == 255 && top.rgba[deep * 4] == 255)
        #expect(back.depth.max()! <= back.upper + 1e-6)
    }
}

@Suite struct DepthPlateRimTests {
    /// A soft ramp between a far and a near surface falls through every middle plate's band; those slivers
    /// must not become plates of their own.
    @Test func softRampLeavesNoSliversInTheMiddlePlates() async throws {
        let w = 96, h = 32
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        var z = [Float](repeating: 0.1, count: w * h)
        for y in 0..<h { for x in 0..<w {
            let t = min(max(Float(x - 44) / 8, 0), 1)            // 8 px ramp from 0.1 to 0.9
            z[y * w + x] = 0.1 + 0.8 * t
            rgba[(y * w + x) * 4 + 1] = UInt8(t * 255)
        } }
        var o = DepthPlateBuilder.Options(); o.reach = 6; o.edgeMargin = 0
        let plan = DepthPlateBuilder.plan(depth: PlateDepth(width: w, height: h, values: z), options: o)
        for k in 1...3 {
            let own = (0..<(w * h)).filter { plan.drawn[k][$0] == 1 && plan.fill[k][$0] == 0 }.count
            #expect(own == 0, "plate \(k) kept \(own) rim pixels")
        }
        var keep = o; keep.rimWidth = 0; keep.edgeMargin = 0
        let old = DepthPlateBuilder.plan(depth: PlateDepth(width: w, height: h, values: z), options: keep)
        let slivers = (1...3).map { k in (0..<(w * h)).filter { old.drawn[k][$0] == 1 && old.fill[k][$0] == 0 }.count }.reduce(0, +)
        #expect(slivers > 0)
        _ = rgba
    }
}

@Suite struct PlateCropPlannerTests {
    @Test func coversEveryMadeUpPixelWithFewWindows() {
        let w = 1024, h = 768
        var fill = [UInt8](repeating: 0, count: w * h)
        for y in 100..<300 { for x in 50..<90 { fill[y * w + x] = 1 } }      // one strip
        for y in 600..<640 { for x in 900..<1000 { fill[y * w + x] = 1 } }   // a far corner
        let windows = PlateCropPlanner.windows(fill: fill, width: w, height: h)
        #expect(windows.count == 2)
        for y in 0..<h { for x in 0..<w where fill[y * w + x] == 1 {
            #expect(windows.contains { x >= $0.x && x < $0.x + $0.size && y >= $0.y && y < $0.y + $0.size })
        } }
    }

    @Test func emptyMaskNeedsNoWindow() {
        #expect(PlateCropPlanner.windows(fill: [UInt8](repeating: 0, count: 100 * 100), width: 100, height: 100).isEmpty)
    }
}
