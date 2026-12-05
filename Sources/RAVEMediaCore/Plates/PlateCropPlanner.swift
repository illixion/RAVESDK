/*
 RAVEMediaCore - Plate Crop Planner

 A windowed inpainting model (fixed 512×512 input) only has to see the pixels
 that are made up. This picks the fewest windows that cover them, so the work
 is the count of windows, not the size of the picture.
 */

import Foundation

public enum PlateCropPlanner {
    public struct Window: Hashable, Sendable {
        public let x: Int
        public let y: Int
        public let size: Int
    }

    /// Greedy cover of the 1s in `fill` by `size`-pixel windows, each placed on a
    /// `stride` grid and clamped inside the picture (a picture smaller than a window
    /// gets one window at the origin, which the caller pads). Stops when under
    /// `ignoring` pixels remain uncovered.
    public static func windows(
        fill: [UInt8], width: Int, height: Int, size: Int = 512, stride: Int = 64, ignoring: Int = 16
    ) -> [Window] {
        var need = fill
        var out: [Window] = []
        let maxX = max(width - size, 0), maxY = max(height - size, 0)
        var xs = Array(Swift.stride(from: 0, through: maxX, by: stride))
        var ys = Array(Swift.stride(from: 0, through: maxY, by: stride))
        if xs.last != maxX { xs.append(maxX) }
        if ys.last != maxY { ys.append(maxY) }
        while out.count < 64 {
            // Integral image of what is still uncovered.
            let w1 = width + 1
            var integral = [Int32](repeating: 0, count: w1 * (height + 1))
            for y in 0..<height {
                var row: Int32 = 0
                for x in 0..<width {
                    row += Int32(need[y * width + x])
                    integral[(y + 1) * w1 + x + 1] = integral[y * w1 + x + 1] + row
                }
            }
            var best: (Int, Int, Int32)?
            for y in ys {
                for x in xs {
                    let x1 = min(x + size, width), y1 = min(y + size, height)
                    let c = integral[y1 * w1 + x1] - integral[y * w1 + x1] - integral[y1 * w1 + x] + integral[y * w1 + x]
                    if c > (best?.2 ?? 0) { best = (x, y, c) }
                }
            }
            guard let b = best, Int(b.2) >= ignoring else { break }
            out.append(Window(x: b.0, y: b.1, size: size))
            for y in b.1..<min(b.1 + size, height) {
                for x in b.0..<min(b.0 + size, width) { need[y * width + x] = 0 }
            }
        }
        return out
    }
}
