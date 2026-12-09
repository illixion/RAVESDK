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
        var o = DepthPlateBuilder.Options()
        o.reach = 6
        o.edgeGrow = 0
        o.edgeMargin = 1
        let set = try await DepthPlateBuilder.build(rgba: rgba, depth: depth, options: o)
        #expect(set.plates.count == 2)
        let back = set.plates[0]
        let w = depth.width
        // Just inside the square's edge: made up, green, and drawn.
        let i = 24 * w + 22
        #expect(back.rgba[i * 4 + 3] == 255)
        #expect(back.rgba[i * 4 + 1] > 200 && back.rgba[i * 4] < 60)
        // Deep inside, beyond reach: not drawn on the back plate.
        let deep = 24 * w + 32
        #expect(back.rgba[deep * 4 + 3] == 0)
        // The square belongs to the top plate, red, and the back plate's filled depth stays behind the square.
        let top = set.plates[1]
        #expect(top.rgba[deep * 4 + 3] == 255 && top.rgba[deep * 4] == 255)
        #expect(back.depth[i] < top.depth[i])
    }

    @Test func continuousSurfaceProducesSingleUnbrokenPlate() async throws {
        let w = 128, h = 64
        let rgba = [UInt8](repeating: 180, count: w * h * 4)
        var z = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                // Continuous floor/wall spanning almost the entire depth range (0.05 … 0.95).
                z[y * w + x] = 0.05 + 0.90 * Float(x) / Float(w - 1)
            }
        }
        let set = try await DepthPlateBuilder.build(rgba: rgba, depth: PlateDepth(width: w, height: h, values: z))
        #expect(set.plates.count == 1)
        #expect(set.plates[0].filledPixels == 0)
    }

    @Test func tinyNoisyDepthPatchesDoNotFloat() async throws {
        let w = 128, h = 96
        let rgba = [UInt8](repeating: 140, count: w * h * 4)
        var z = [Float](repeating: 0.2, count: w * h)
        // Scatter 4 tiny 3×3 noisy near-depth spikes (< minComponentFraction).
        for (ox, oy) in [(20, 20), (60, 30), (95, 50), (40, 75)] {
            for dy in 0..<3 {
                for dx in 0..<3 {
                    z[(oy + dy) * w + (ox + dx)] = 0.95
                }
            }
        }
        let set = try await DepthPlateBuilder.build(rgba: rgba, depth: PlateDepth(width: w, height: h, values: z))
        #expect(set.plates.count == 1)
    }

    @Test func vividForegroundNeverTintsNeutralGrayBackground() async throws {
        // Regression test: a vivid purple foreground occluder over a neutral gray background
        // must produce pure neutral gray in the disoccluded background fill (zero purple bleed or tint).
        let w = 160, h = 120
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        var z = [Float](repeating: 0.15, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let inForeground = (50..<110).contains(x) && (20..<120).contains(y)
                if inForeground {
                    rgba[i * 4] = 190; rgba[i * 4 + 1] = 20; rgba[i * 4 + 2] = 220 // vivid purple
                    z[i] = 0.85
                } else {
                    rgba[i * 4] = 160; rgba[i * 4 + 1] = 160; rgba[i * 4 + 2] = 160 // neutral gray
                }
            }
        }
        var o = DepthPlateBuilder.Options()
        o.reach = 20
        o.edgeGrow = 1
        o.edgeMargin = 4
        let set = try await DepthPlateBuilder.build(rgba: rgba, depth: PlateDepth(width: w, height: h, values: z), options: o)
        #expect(set.plates.count == 2)
        let back = set.plates[0]
        var checked = 0
        for y in 25..<115 {
            for x in 52..<66 {
                let i = y * w + x
                guard back.rgba[i * 4 + 3] == 255 else { continue }
                let r = Int(back.rgba[i * 4]), g = Int(back.rgba[i * 4 + 1]), b = Int(back.rgba[i * 4 + 2])
                #expect(abs(r - 160) <= 2 && abs(g - 160) <= 2 && abs(b - 160) <= 2)
                checked += 1
            }
        }
        #expect(checked > 500)
    }
}

@Suite struct DepthPlateRimTests {
    /// A soft ramp between a far and a near surface must produce only the far and near surfaces,
    /// never intermediate ghost sliver plates.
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
        #expect(plan.drawn.count == 2)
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
