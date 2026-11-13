import Foundation

/// The colour arithmetic every HDR path shares, in one place: the PQ and HLG
/// transfer functions, the gamut and YCbCr matrices, the reference white and
/// the highlight roll-off. Foundation only, so it is testable anywhere; the
/// Metal conversion pass (`RAVEFrameConverter`) is generated from these same
/// constants rather than carrying a second copy.
///
/// **The display convention** is the one Convolution's HDR stills were
/// verified in on the headset (2026-11-02): extended linear Display P3,
/// where 1.0 is SDR white (the window's own white) and HDR highlights are
/// values above 1. RealityKit stores colour textures in exactly that form
/// (measured: a `TextureResource` made from an sRGB red image reads back as
/// 0.8223, 0.0332, 0.0171, which is `conversion(from: .bt709, to: .displayP3)`),
/// so a texture written this way needs no tagging at all.
public enum HDRColorMath {
    /// What SDR white is in an HDR signal: BT.2408's 203 nits. Core Image
    /// uses the same value (its PQ puts linear 1.0 at 203.7 nits), and HLG's
    /// reference white (signal 0.75) lands on it at a 1000-nit peak.
    public static let referenceWhiteNits = 203.0
    /// HLG's nominal peak, which fixes its system gamma at 1.2.
    public static let hlgNominalPeakNits = 1000.0

    // MARK: Matrices

    /// A 3×3 matrix, row-major.
    public struct Matrix3: Equatable, Sendable {
        public var rows: [[Double]]

        public init(rows: [[Double]]) { self.rows = rows }

        public static let identity = Matrix3(rows: [[1, 0, 0], [0, 1, 0], [0, 0, 1]])

        public func applied(to v: (Double, Double, Double)) -> (Double, Double, Double) {
            (rows[0][0] * v.0 + rows[0][1] * v.1 + rows[0][2] * v.2,
             rows[1][0] * v.0 + rows[1][1] * v.1 + rows[1][2] * v.2,
             rows[2][0] * v.0 + rows[2][1] * v.1 + rows[2][2] * v.2)
        }

        public static func * (a: Matrix3, b: Matrix3) -> Matrix3 {
            var out = [[Double]](repeating: [0, 0, 0], count: 3)
            for i in 0..<3 { for j in 0..<3 { for k in 0..<3 { out[i][j] += a.rows[i][k] * b.rows[k][j] } } }
            return Matrix3(rows: out)
        }

        public var inverse: Matrix3 {
            let m = rows
            let c00 = m[1][1] * m[2][2] - m[1][2] * m[2][1]
            let c01 = m[1][2] * m[2][0] - m[1][0] * m[2][2]
            let c02 = m[1][0] * m[2][1] - m[1][1] * m[2][0]
            let det = m[0][0] * c00 + m[0][1] * c01 + m[0][2] * c02
            return Matrix3(rows: [
                [c00 / det, (m[0][2] * m[2][1] - m[0][1] * m[2][2]) / det, (m[0][1] * m[1][2] - m[0][2] * m[1][1]) / det],
                [c01 / det, (m[0][0] * m[2][2] - m[0][2] * m[2][0]) / det, (m[0][2] * m[1][0] - m[0][0] * m[1][2]) / det],
                [c02 / det, (m[0][1] * m[2][0] - m[0][0] * m[2][1]) / det, (m[0][0] * m[1][1] - m[0][1] * m[1][0]) / det],
            ])
        }
    }

    /// RGB primaries with a D65 white.
    public enum Primaries: String, Sendable, CaseIterable {
        case bt709, displayP3, bt2020

        /// CIE xy of red, green and blue.
        var chromaticities: [(x: Double, y: Double)] {
            switch self {
            case .bt709: [(0.640, 0.330), (0.300, 0.600), (0.150, 0.060)]
            case .displayP3: [(0.680, 0.320), (0.265, 0.690), (0.150, 0.060)]
            case .bt2020: [(0.708, 0.292), (0.170, 0.797), (0.131, 0.046)]
            }
        }

        /// The weights of R, G and B in luminance (the Y row of RGB→XYZ).
        public var luminanceWeights: (Double, Double, Double) {
            let row = HDRColorMath.rgbToXYZ(self).rows[1]
            return (row[0], row[1], row[2])
        }
    }

    private static let d65 = (x: 0.3127, y: 0.3290)

    /// Linear RGB in `primaries` to CIE XYZ, derived from the chromaticities.
    public static func rgbToXYZ(_ primaries: Primaries) -> Matrix3 {
        let p = primaries.chromaticities
        // Columns are each primary's XYZ at Y = 1, scaled so they sum to white.
        let columns = p.map { (X: $0.x / $0.y, Y: 1.0, Z: (1 - $0.x - $0.y) / $0.y) }
        let unscaled = Matrix3(rows: [
            columns.map(\.X), columns.map(\.Y), columns.map(\.Z),
        ])
        let white = (d65.x / d65.y, 1.0, (1 - d65.x - d65.y) / d65.y)
        let scale = unscaled.inverse.applied(to: white)
        let s = [scale.0, scale.1, scale.2]
        return Matrix3(rows: unscaled.rows.map { row in (0..<3).map { row[$0] * s[$0] } })
    }

    /// Linear RGB in one set of primaries to another.
    public static func conversion(from source: Primaries, to destination: Primaries) -> Matrix3 {
        guard source != destination else { return .identity }
        return rgbToXYZ(destination).inverse * rgbToXYZ(source)
    }

    // MARK: YCbCr

    public enum YCbCrMatrix: String, Sendable, CaseIterable {
        case bt601, bt709, bt2020

        var kr: Double { switch self { case .bt601: 0.299; case .bt709: 0.2126; case .bt2020: 0.2627 } }
        var kb: Double { switch self { case .bt601: 0.114; case .bt709: 0.0722; case .bt2020: 0.0593 } }
    }

    /// R'G'B' = `matrix` × (Y', Cb, Cr as sampled) + `bias`, for samples read
    /// as normalised values whose 1.0 is `codeScale` code values: 255 for an
    /// 8-bit plane, 65535/64 for 10 bits in the high bits of 16.
    public static func yCbCrToRGB(_ matrix: YCbCrMatrix, bitDepth: Int, fullRange: Bool,
                                  codeScale: Double) -> (matrix: Matrix3, bias: (Double, Double, Double)) {
        let kr = matrix.kr, kb = matrix.kb, kg = 1 - kr - kb
        let toRGB = Matrix3(rows: [
            [1, 0, 2 * (1 - kr)],
            [1, -2 * kb * (1 - kb) / kg, -2 * kr * (1 - kr) / kg],
            [1, 2 * (1 - kb), 0],
        ])
        let step = pow(2.0, Double(bitDepth - 8))
        let lumaSpan = fullRange ? pow(2.0, Double(bitDepth)) - 1 : 219 * step
        let chromaSpan = fullRange ? pow(2.0, Double(bitDepth)) - 1 : 224 * step
        let lumaZero = fullRange ? 0 : 16 * step
        let chromaZero = 128 * step
        let scale = [codeScale / lumaSpan, codeScale / chromaSpan, codeScale / chromaSpan]
        let offset = (-lumaZero / lumaSpan, -chromaZero / chromaSpan, -chromaZero / chromaSpan)
        let scaled = Matrix3(rows: toRGB.rows.map { row in (0..<3).map { row[$0] * scale[$0] } })
        return (scaled, toRGB.applied(to: offset))
    }

    // MARK: Transfer functions

    public enum PQ {
        public static let m1 = 2610.0 / 16384
        public static let m2 = 2523.0 / 4096 * 128
        public static let c1 = 3424.0 / 4096
        public static let c2 = 2413.0 / 4096 * 32
        public static let c3 = 2392.0 / 4096 * 32
        public static let peakNits = 10000.0
    }

    /// SMPTE ST 2084: a PQ code value (0-1) to nits.
    public static func pqToNits(_ code: Double) -> Double {
        let p = pow(max(code, 0), 1 / PQ.m2)
        return PQ.peakNits * pow(max(p - PQ.c1, 0) / (PQ.c2 - PQ.c3 * p), 1 / PQ.m1)
    }

    /// Nits to a PQ code value (0-1).
    public static func nitsToPQ(_ nits: Double) -> Double {
        let y = pow(max(nits, 0) / PQ.peakNits, PQ.m1)
        return pow((PQ.c1 + PQ.c2 * y) / (1 + PQ.c3 * y), PQ.m2)
    }

    public enum HLG {
        public static let a = 0.17883277
        public static let b = 1 - 4 * a
        public static let c = 0.5 - a * log(4 * a)
    }

    /// BT.2100 HLG inverse OETF: a signal value (0-1) to scene light (0-1).
    public static func hlgToScene(_ signal: Double) -> Double {
        signal <= 0.5 ? signal * signal / 3 : (exp((signal - HLG.c) / HLG.a) + HLG.b) / 12
    }

    /// HLG's system gamma for a display of `peakNits` (1.2 at 1000).
    public static func hlgSystemGamma(peakNits: Double = hlgNominalPeakNits) -> Double {
        1.2 + 0.42 * log10(peakNits / 1000)
    }

    /// HLG signal RGB (in `primaries`) to display light in nits, through the
    /// OOTF (applied on luminance, as BT.2100 says, not per channel).
    public static func hlgToNits(_ signal: (Double, Double, Double), primaries: Primaries = .bt2020,
                                 peakNits: Double = hlgNominalPeakNits) -> (Double, Double, Double) {
        let scene = (hlgToScene(signal.0), hlgToScene(signal.1), hlgToScene(signal.2))
        let w = primaries.luminanceWeights
        let luminance = max(w.0 * scene.0 + w.1 * scene.1 + w.2 * scene.2, 1e-9)
        let gain = peakNits * pow(luminance, hlgSystemGamma(peakNits: peakNits) - 1)
        return (scene.0 * gain, scene.1 * gain, scene.2 * gain)
    }

    /// The sRGB decode (IEC 61966-2-1).
    public static func srgbToLinear(_ value: Double) -> Double {
        value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    // MARK: Highlight roll-off

    /// How highlights brighter than a display can show are brought under its
    /// ceiling. Everything up to `knee` is left exactly as it was; from there
    /// to `peak` (the content's brightest value) the curve bends, with slope 1
    /// at the knee so no edge shows, to land on `ceiling` at `peak`. All in
    /// multiples of SDR white.
    public struct Rolloff: Equatable, Sendable {
        public var knee: Double
        public var peak: Double
        public var ceiling: Double

        public init(knee: Double, peak: Double, ceiling: Double) {
            self.knee = knee; self.peak = peak; self.ceiling = ceiling
        }

        /// The roll-off for content peaking at `peak` on a display with
        /// `headroom`; nil when the content already fits.
        public init?(contentPeak peak: Double, headroom: Double) {
            guard peak > headroom, headroom > 0 else { return nil }
            // SDR tones are never touched while there is real headroom; with
            // little or none (an SDR target) the top 30% makes room.
            let knee = headroom >= 1.5 ? max(1, headroom * 0.5) : headroom * 0.7
            self.init(knee: knee, peak: peak, ceiling: headroom)
        }

        public func applied(to value: Double) -> Double {
            guard value > knee else { return value }
            let span = (ceiling - knee) / (peak - knee)
            guard span < 1 else { return min(value, ceiling) }
            let a = span / (1 - span)
            let t = min((value - knee) / (peak - knee), 1)
            return knee + (ceiling - knee) * t * (1 + a) / (t + a)
        }
    }
}
