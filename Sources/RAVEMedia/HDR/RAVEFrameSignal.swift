#if canImport(CoreVideo)
import CoreVideo
import Foundation
import RAVEMediaCore

/// What a decoded frame is: how its pixels are laid out and what its values
/// mean. Read once from the buffer's format and colour attachments, so every
/// presenter asks the same question the same way (there were five separate
/// "is this HDR" tests before this).
public struct RAVEFrameSignal: Equatable, Sendable {
    public enum Layout: Equatable, Sendable {
        /// Interleaved RGB: 8-bit BGRA, or half-float RGBA.
        case rgb(float: Bool)
        /// Luma plane plus an interleaved CbCr plane (4:2:0, 4:2:2 or 4:4:4).
        case biplanar(bitDepth: Int, fullRange: Bool)
    }

    public enum Transfer: String, Sendable {
        /// Gamma-coded SDR (sRGB, BT.709).
        case sdr
        /// PQ code values (HDR10, Dolby Vision's base layer).
        case pq
        /// HLG signal values.
        case hlg
        /// Already linear light, 1.0 = SDR white (a half-float frame with no
        /// PQ or HLG tag).
        case linear
    }

    public var layout: Layout
    public var transfer: Transfer
    public var primaries: HDRColorMath.Primaries
    public var matrix: HDRColorMath.YCbCrMatrix
    /// The brightest the content says it gets, in nits (MaxCLL, else the
    /// mastering display's peak); nil when the frame carries neither.
    public var statedPeakNits: Double?

    /// Anything but gamma-coded SDR: it can hold values above SDR white.
    public var isHDR: Bool { transfer != .sdr }

    public init(layout: Layout, transfer: Transfer, primaries: HDRColorMath.Primaries,
                matrix: HDRColorMath.YCbCrMatrix, statedPeakNits: Double? = nil) {
        self.layout = layout; self.transfer = transfer; self.primaries = primaries
        self.matrix = matrix; self.statedPeakNits = statedPeakNits
    }

    /// Nil for a pixel format the converter doesn't take.
    public init?(_ buffer: CVPixelBuffer) {
        guard let layout = Self.layout(of: CVPixelBufferGetPixelFormatType(buffer)) else { return nil }
        self.layout = layout
        func tag(_ key: CFString) -> String? { CVBufferCopyAttachment(buffer, key, nil) as? String }
        let transferTag = tag(kCVImageBufferTransferFunctionKey)
        if transferTag == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) {
            transfer = .pq
        } else if transferTag == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) {
            transfer = .hlg
        } else if transferTag == (kCVImageBufferTransferFunction_Linear as String) || layout == .rgb(float: true) {
            transfer = .linear
        } else {
            transfer = .sdr
        }
        let primariesTag = tag(kCVImageBufferColorPrimariesKey)
        if primariesTag == (kCVImageBufferColorPrimaries_ITU_R_2020 as String) {
            primaries = .bt2020
        } else if primariesTag == (kCVImageBufferColorPrimaries_P3_D65 as String) {
            primaries = .displayP3
        } else if primariesTag == nil, transfer == .pq || transfer == .hlg {
            // HDR video with no primaries stated is BT.2020 in practice.
            primaries = .bt2020
        } else {
            primaries = .bt709
        }
        let matrixTag = tag(kCVImageBufferYCbCrMatrixKey)
        if matrixTag == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) {
            matrix = .bt2020
        } else if matrixTag == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
                    || matrixTag == (kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String) {
            matrix = .bt601
        } else if matrixTag == nil, primaries == .bt2020 {
            matrix = .bt2020
        } else {
            matrix = .bt709
        }
        statedPeakNits = Self.statedPeak(of: buffer)
    }

    /// True for a pixel format `RAVEFrameConverter` takes.
    public static func isSupported(_ format: OSType) -> Bool { layout(of: format) != nil }

    static func layout(of format: OSType) -> Layout? {
        switch format {
        case kCVPixelFormatType_32BGRA: .rgb(float: false)
        case kCVPixelFormatType_64RGBAHalf: .rgb(float: true)
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange: .biplanar(bitDepth: 8, fullRange: false)
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_444YpCbCr8BiPlanarFullRange: .biplanar(bitDepth: 8, fullRange: true)
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange: .biplanar(bitDepth: 10, fullRange: false)
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarFullRange: .biplanar(bitDepth: 10, fullRange: true)
        default: nil
        }
    }

    /// MaxCLL, else the mastering display's peak luminance, in nits.
    static func statedPeak(of buffer: CVPixelBuffer) -> Double? {
        if let light = CVBufferCopyAttachment(buffer, kCVImageBufferContentLightLevelInfoKey, nil) as? Data,
           light.count >= 2 {
            let maxCLL = Double(UInt16(light[light.startIndex]) << 8 | UInt16(light[light.startIndex + 1]))
            if maxCLL > 0 { return maxCLL }
        }
        if let mastering = CVBufferCopyAttachment(buffer, kCVImageBufferMasteringDisplayColorVolumeKey, nil) as? Data,
           mastering.count >= 24 {
            // Primaries and white point (8 × UInt16), then max and min
            // luminance as UInt32 in units of 0.0001 nits, all big-endian.
            let bytes = [UInt8](mastering)
            let raw = bytes[16..<20].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            if raw > 0 { return Double(raw) / 10000 }
        }
        return nil
    }
}
#endif
