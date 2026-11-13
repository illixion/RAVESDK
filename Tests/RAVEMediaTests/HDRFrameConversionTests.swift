import CoreVideo
import Metal
import XCTest
@testable import RAVEMedia
import RAVEMediaCore

final class HDRColorMathTests: XCTestCase {
    func testGamutMatricesMatchWhatRealityKitStores() {
        // Measured: RealityKit stored an sRGB red image as these P3 values.
        let red = HDRColorMath.conversion(from: .bt709, to: .displayP3).applied(to: (1, 0, 0))
        XCTAssertEqual(red.0, 0.8223, accuracy: 0.001)
        XCTAssertEqual(red.1, 0.0332, accuracy: 0.001)
        XCTAssertEqual(red.2, 0.0171, accuracy: 0.001)
        // And a BT.2020 red (out of P3's gamut) as these.
        let wide = HDRColorMath.conversion(from: .bt2020, to: .displayP3).applied(to: (1, 0, 0))
        XCTAssertEqual(wide.0, 1.3438, accuracy: 0.001)
        XCTAssertEqual(wide.1, -0.0653, accuracy: 0.001)
        XCTAssertEqual(wide.2, 0.0028, accuracy: 0.001)
    }

    func testWhiteStaysWhiteAcrossGamuts() {
        for source in HDRColorMath.Primaries.allCases {
            let white = HDRColorMath.conversion(from: source, to: .displayP3).applied(to: (1, 1, 1))
            XCTAssertEqual(white.0, 1, accuracy: 1e-6)
            XCTAssertEqual(white.1, 1, accuracy: 1e-6)
            XCTAssertEqual(white.2, 1, accuracy: 1e-6)
        }
    }

    func testPQ() {
        XCTAssertEqual(HDRColorMath.pqToNits(1), 10000, accuracy: 0.01)
        XCTAssertEqual(HDRColorMath.pqToNits(0), 0, accuracy: 1e-9)
        // BT.2408: 203 nits is PQ 0.58; 1000 nits is 0.7518.
        XCTAssertEqual(HDRColorMath.nitsToPQ(203), 0.5807, accuracy: 0.0005)
        XCTAssertEqual(HDRColorMath.nitsToPQ(1000), 0.7518, accuracy: 0.0005)
        for nits in [0.5, 10, 100, 203, 1000, 4000] {
            XCTAssertEqual(HDRColorMath.pqToNits(HDRColorMath.nitsToPQ(nits)), nits, accuracy: nits * 1e-6)
        }
    }

    func testHLGReferenceWhiteIsSDRWhite() {
        // Signal 0.75 is HLG's reference white: 203 nits on a 1000-nit display.
        let white = HDRColorMath.hlgToNits((0.75, 0.75, 0.75))
        XCTAssertEqual(white.0, 203, accuracy: 2)
        let peak = HDRColorMath.hlgToNits((1, 1, 1))
        XCTAssertEqual(peak.1, 1000, accuracy: 0.5)
    }

    func testYCbCrVideoRange() {
        // 10-bit video range: 64 is black, 940 white, 512 neutral chroma.
        let m = HDRColorMath.yCbCrToRGB(.bt2020, bitDepth: 10, fullRange: false, codeScale: 1023)
        func rgb(_ y: Double, _ cb: Double, _ cr: Double) -> (Double, Double, Double) {
            let v = m.matrix.applied(to: (y / 1023, cb / 1023, cr / 1023))
            return (v.0 + m.bias.0, v.1 + m.bias.1, v.2 + m.bias.2)
        }
        let black = rgb(64, 512, 512), white = rgb(940, 512, 512)
        for v in [black.0, black.1, black.2] { XCTAssertEqual(v, 0, accuracy: 1e-9) }
        for v in [white.0, white.1, white.2] { XCTAssertEqual(v, 1, accuracy: 1e-9) }
        // Full-scale Cr is pure red's chroma: R = 1 at Y = Kr.
        let red = rgb(64 + 876 * 0.2627, 512 - 896 * 0.2627 / 1.8814, 960)
        XCTAssertEqual(red.0, 1, accuracy: 1e-3)
        XCTAssertEqual(red.1, 0, accuracy: 1e-3)
        XCTAssertEqual(red.2, 0, accuracy: 1e-3)
    }

    func testRolloff() throws {
        XCTAssertNil(HDRColorMath.Rolloff(contentPeak: 2, headroom: 2.5))
        let rolloff = try XCTUnwrap(HDRColorMath.Rolloff(contentPeak: 1000 / 203, headroom: 2.5))
        // SDR tones and everything under the knee are untouched.
        XCTAssertEqual(rolloff.applied(to: 0.5), 0.5)
        XCTAssertEqual(rolloff.applied(to: 1), 1)
        XCTAssertEqual(rolloff.applied(to: rolloff.knee), rolloff.knee)
        // The content's peak lands on the ceiling, and nothing passes it.
        XCTAssertEqual(rolloff.applied(to: rolloff.peak), 2.5, accuracy: 1e-9)
        XCTAssertEqual(rolloff.applied(to: 50), 2.5, accuracy: 1e-9)
        // Monotone, and no step at the knee.
        var last = 0.0
        for i in 0...500 {
            let value = rolloff.applied(to: Double(i) / 100)
            XCTAssertGreaterThanOrEqual(value, last)
            last = value
        }
        XCTAssertEqual(rolloff.applied(to: rolloff.knee + 0.001) - rolloff.knee, 0.001, accuracy: 1e-5)
    }
}

/// Runs the real Metal conversion on synthetic frames and reads the result
/// back, against the same values worked out with `HDRColorMath`.
final class RAVEFrameConverterTests: XCTestCase {
    private var device: MTLDevice!
    private var converter: RAVEFrameConverter!

    override func setUpWithError() throws {
        device = try XCTUnwrap(MTLCreateSystemDefaultDevice(), "no Metal device")
        converter = try XCTUnwrap(RAVEFrameConverter(device: device))
    }

    private func buffer(_ format: OSType, tags: [CFString: CFString] = [:]) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true,
                                           kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]()]
        CVPixelBufferCreate(nil, 16, 16, format, attributes as CFDictionary, &buffer)
        let made = try XCTUnwrap(buffer)
        for (key, value) in tags { CVBufferSetAttachment(made, key, value, .shouldPropagate) }
        return made
    }

    /// A 10-bit video-range biplanar frame of one colour, given as code values.
    private func tenBit(y: UInt16, cb: UInt16, cr: UInt16, tags: [CFString: CFString]) throws -> CVPixelBuffer {
        let frame = try buffer(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, tags: tags)
        CVPixelBufferLockBaseAddress(frame, [])
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(frame, plane)!
            let stride = CVPixelBufferGetBytesPerRowOfPlane(frame, plane)
            let height = CVPixelBufferGetHeightOfPlane(frame, plane)
            let width = CVPixelBufferGetWidthOfPlane(frame, plane)
            for row in 0..<height {
                let line = (base + row * stride).assumingMemoryBound(to: UInt16.self)
                for x in 0..<width {
                    if plane == 0 { line[x] = y << 6 } else { line[2 * x] = cb << 6; line[2 * x + 1] = cr << 6 }
                }
            }
        }
        return frame
    }

    private func bgra(_ b: UInt8, _ g: UInt8, _ r: UInt8, tags: [CFString: CFString] = [:]) throws -> CVPixelBuffer {
        let frame = try buffer(kCVPixelFormatType_32BGRA, tags: tags)
        CVPixelBufferLockBaseAddress(frame, [])
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        let base = CVPixelBufferGetBaseAddress(frame)!
        let stride = CVPixelBufferGetBytesPerRow(frame)
        for row in 0..<16 {
            let line = (base + row * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<16 { line[4 * x] = b; line[4 * x + 1] = g; line[4 * x + 2] = r; line[4 * x + 3] = 255 }
        }
        return frame
    }

    /// Converts `frame` into a texture of `format` and returns its centre
    /// pixel as linear RGB.
    private func convert(_ frame: CVPixelBuffer, to format: MTLPixelFormat,
                         settings: RAVEFrameConverter.Settings = .init()) throws -> (Float, Float, Float) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 16, height: 16, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        let target = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let commands = try XCTUnwrap(device.makeCommandQueue()?.makeCommandBuffer())
        XCTAssertTrue(converter.encode(frame, into: target, settings: settings, commandBuffer: commands))
        #if os(macOS)
        if target.storageMode == .managed, let blit = commands.makeBlitCommandEncoder() {
            blit.synchronize(resource: target)
            blit.endEncoding()
        }
        #endif
        commands.commit()
        commands.waitUntilCompleted()
        let region = MTLRegionMake2D(8, 8, 1, 1)
        if format == .rgba16Float {
            var pixel = [UInt16](repeating: 0, count: 4)
            target.getBytes(&pixel, bytesPerRow: 8, from: region, mipmapLevel: 0)
            let v = pixel.map { Float(Float16(bitPattern: $0)) }
            return (v[0], v[1], v[2])
        }
        var pixel = [UInt8](repeating: 0, count: 4)
        target.getBytes(&pixel, bytesPerRow: 4, from: region, mipmapLevel: 0)
        let v = pixel.map { Float(HDRColorMath.srgbToLinear(Double($0) / 255)) }
        return (v[2], v[1], v[0])
    }

    private let pqTags: [CFString: CFString] = [
        kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
        kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_2020,
        kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_2020,
    ]

    /// The 10-bit video-range luma code for a PQ grey of `nits`.
    private func pqCode(_ nits: Double) -> UInt16 {
        UInt16((64 + 876 * HDRColorMath.nitsToPQ(nits)).rounded())
    }

    func testPQReferenceWhiteIsOne() throws {
        let white = try convert(tenBit(y: pqCode(203), cb: 512, cr: 512, tags: pqTags), to: .rgba16Float)
        for v in [white.0, white.1, white.2] { XCTAssertEqual(v, 1, accuracy: 0.02) }
    }

    func testPQHighlightsStayAboveWhiteAndUnderTheCeiling() throws {
        // 400 nits is under the knee (1.25× at 2.5 headroom is 254 nits)…
        let settings = RAVEFrameConverter.Settings(headroom: 2.5, contentPeakNits: 1000)
        let mid = try convert(tenBit(y: pqCode(240), cb: 512, cr: 512, tags: pqTags), to: .rgba16Float, settings: settings)
        XCTAssertEqual(mid.0, 240 / 203, accuracy: 0.02)
        // …the content's peak lands on the ceiling…
        let peak = try convert(tenBit(y: pqCode(1000), cb: 512, cr: 512, tags: pqTags), to: .rgba16Float, settings: settings)
        XCTAssertEqual(peak.0, 2.5, accuracy: 0.03)
        // …and what the shader does in between is the Swift roll-off.
        let rolloff = try XCTUnwrap(HDRColorMath.Rolloff(contentPeak: 1000 / 203, headroom: 2.5))
        let bright = try convert(tenBit(y: pqCode(600), cb: 512, cr: 512, tags: pqTags), to: .rgba16Float, settings: settings)
        XCTAssertEqual(Double(bright.0), rolloff.applied(to: 600 / 203), accuracy: 0.03)
    }

    func testPQWithEnoughHeadroomIsExact() throws {
        let settings = RAVEFrameConverter.Settings(headroom: 8, contentPeakNits: 1000)
        let peak = try convert(tenBit(y: pqCode(1000), cb: 512, cr: 512, tags: pqTags), to: .rgba16Float, settings: settings)
        XCTAssertEqual(peak.0, 1000 / 203, accuracy: 0.06)
    }

    func testHLGReferenceWhiteIsOne() throws {
        var tags = pqTags
        tags[kCVImageBufferTransferFunctionKey] = kCVImageBufferTransferFunction_ITU_R_2100_HLG
        let code = UInt16((64 + 876 * 0.75).rounded())
        let white = try convert(tenBit(y: code, cb: 512, cr: 512, tags: tags), to: .rgba16Float)
        for v in [white.0, white.1, white.2] { XCTAssertEqual(v, 1, accuracy: 0.03) }
    }

    func testHDRIntoAnSDRTargetNeverClipsToWhiteEarly() throws {
        let dim = try convert(tenBit(y: pqCode(100), cb: 512, cr: 512, tags: pqTags), to: .bgra8Unorm_srgb)
        XCTAssertEqual(dim.0, 100 / 203, accuracy: 0.02)
        let bright = try convert(tenBit(y: pqCode(600), cb: 512, cr: 512, tags: pqTags), to: .bgra8Unorm_srgb)
        XCTAssertGreaterThan(bright.0, 0.8)
        XCTAssertLessThan(bright.0, 0.995)
    }

    func testSDRRedBecomesItsDisplayP3Values() throws {
        let red = try convert(bgra(0, 0, 255), to: .bgra8Unorm_srgb)
        XCTAssertEqual(red.0, 0.8223, accuracy: 0.01)
        XCTAssertEqual(red.1, 0.0332, accuracy: 0.01)
        XCTAssertEqual(red.2, 0.0171, accuracy: 0.01)
        let grey = try convert(bgra(128, 128, 128), to: .bgra8Unorm_srgb)
        XCTAssertEqual(grey.0, Float(HDRColorMath.srgbToLinear(128.0 / 255)), accuracy: 0.01)
        XCTAssertEqual(grey.0, grey.2, accuracy: 0.005)
    }

    func testEightBitPQBGRAIsDecodedNotShownAsSRGB() throws {
        // What an AVPlayerItemVideoOutput hands over for an HDR clip when
        // asked for BGRA: PQ code values in 8 bits.
        let code = UInt8((255 * HDRColorMath.nitsToPQ(203)).rounded())
        let tags: [CFString: CFString] = [
            kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
            kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_2020,
        ]
        let white = try convert(bgra(code, code, code, tags: tags), to: .bgra8Unorm_srgb)
        // Into SDR, the HDR picture's white sits a little under 1 so its
        // highlights have somewhere to go; read as sRGB it would be 0.30.
        let rolloff = try XCTUnwrap(HDRColorMath.Rolloff(contentPeak: 1000 / 203, headroom: 1))
        XCTAssertEqual(Double(white.0), rolloff.applied(to: 1), accuracy: 0.03)
        XCTAssertGreaterThan(white.0, 0.8)
    }

    func testSignalReadsTagsAndPeak() throws {
        let frame = try tenBit(y: 64, cb: 512, cr: 512, tags: pqTags)
        var light = Data([0x03, 0xE8, 0x00, 0xC8])  // MaxCLL 1000, MaxFALL 200
        CVBufferSetAttachment(frame, kCVImageBufferContentLightLevelInfoKey, light as CFData, .shouldPropagate)
        let signal = try XCTUnwrap(RAVEFrameSignal(frame))
        XCTAssertEqual(signal.transfer, .pq)
        XCTAssertEqual(signal.primaries, .bt2020)
        XCTAssertEqual(signal.matrix, .bt2020)
        XCTAssertEqual(signal.layout, .biplanar(bitDepth: 10, fullRange: false))
        XCTAssertEqual(signal.statedPeakNits, 1000)
        XCTAssertTrue(signal.isHDR)
        light = Data()
        let sdr = try XCTUnwrap(RAVEFrameSignal(try bgra(0, 0, 0)))
        XCTAssertFalse(sdr.isHDR)
        XCTAssertEqual(sdr.primaries, .bt709)
        XCTAssertNil(RAVEFrameSignal(try buffer(kCVPixelFormatType_32ARGB)))
    }
}
