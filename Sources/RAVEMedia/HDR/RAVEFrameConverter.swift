#if canImport(Metal) && canImport(CoreVideo)
import CoreVideo
import Foundation
import Metal
import RAVEMediaCore

/// Draws a decoded frame, whatever it is, into a Metal texture in the display
/// convention: linear Display P3 where 1.0 is SDR white and HDR highlights
/// are values above 1 (`HDRColorMath`). That is what RealityKit keeps colour
/// textures in and what an extended-range layer shows, so one conversion
/// serves a curved desktop, a video backdrop and anything else that draws
/// frames itself.
///
/// Takes 8-bit BGRA, half-float RGBA and 8- or 10-bit biplanar YCbCr, with
/// SDR, PQ or HLG values in BT.709, Display P3 or BT.2020 (`RAVEFrameSignal`),
/// so a decoder can hand over its native output instead of being forced to
/// BGRA, where 8 bits of PQ band and the transfer function is lost.
///
/// Into a float target the picture keeps its highlights, rolled off to the
/// display's headroom. Into an 8-bit sRGB target it is brought down to SDR,
/// which is also the right thing for an HDR clip headed somewhere SDR.
public final class RAVEFrameConverter {
    /// How bright things are, as the viewer should see them.
    public struct Settings: Equatable, Sendable {
        /// What PQ and HLG put SDR white at. A PC's HDR desktop puts its own
        /// white where its "SDR content brightness" says, so a stream may
        /// want this raised to keep the desktop's white on the window's.
        public var referenceWhiteNits: Double
        /// How far above SDR white the display goes (`RAVEDisplayHeadroom`).
        public var headroom: Double
        /// The content's brightest value in nits; nil reads it off the frame
        /// (MaxCLL or the mastering peak), else assumes 1000.
        public var contentPeakNits: Double?

        public init(referenceWhiteNits: Double = HDRColorMath.referenceWhiteNits,
                    headroom: Double = RAVEDisplayHeadroom.measuredVisionWindow,
                    contentPeakNits: Double? = nil) {
            self.referenceWhiteNits = referenceWhiteNits
            self.headroom = headroom
            self.contentPeakNits = contentPeakNits
        }
    }

    /// The target formats: half float keeps HDR, 8-bit sRGB is SDR.
    public static let hdrFormat = MTLPixelFormat.rgba16Float
    public static let sdrFormat = MTLPixelFormat.bgra8Unorm_srgb

    public let device: MTLDevice
    private let library: MTLLibrary
    private var pipelines: [MTLPixelFormat: MTLRenderPipelineState] = [:]
    private let sampler: MTLSamplerState
    private var cache: CVMetalTextureCache?

    public init?(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let device,
              let library = try? device.makeLibrary(source: Self.source, options: nil) else { return nil }
        self.device = device
        self.library = library
        let descriptor = MTLSamplerDescriptor()
        descriptor.minFilter = .linear
        descriptor.magFilter = .linear
        descriptor.sAddressMode = .clampToEdge
        descriptor.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: descriptor) else { return nil }
        self.sampler = sampler
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard cache != nil else { return nil }
    }

    /// Encodes the conversion of `frame` into `destination` (level 0; a
    /// render target in `hdrFormat` or `sdrFormat`, or any other colour
    /// format) on `commandBuffer`. False when the frame's format isn't one
    /// this takes; nothing is encoded then.
    @discardableResult
    public func encode(_ frame: CVPixelBuffer, signal: RAVEFrameSignal? = nil, into destination: MTLTexture,
                       settings: Settings = Settings(), commandBuffer: MTLCommandBuffer) -> Bool {
        guard let cache, let signal = signal ?? RAVEFrameSignal(frame),
              let pipeline = pipeline(for: destination.pixelFormat) else { return false }

        var held: [CVMetalTexture] = []
        func plane(_ index: Int, _ format: MTLPixelFormat) -> MTLTexture? {
            let planar = CVPixelBufferIsPlanar(frame)
            let width = planar ? CVPixelBufferGetWidthOfPlane(frame, index) : CVPixelBufferGetWidth(frame)
            let height = planar ? CVPixelBufferGetHeightOfPlane(frame, index) : CVPixelBufferGetHeight(frame)
            var texture: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, frame, nil, format, width, height, index,
                                                            &texture) == kCVReturnSuccess, let texture else { return nil }
            held.append(texture)
            return CVMetalTextureGetTexture(texture)
        }
        let first: MTLTexture?, second: MTLTexture?
        switch signal.layout {
        case .rgb(let float):
            first = plane(0, float ? .rgba16Float : .bgra8Unorm)
            second = first
        case .biplanar(let bitDepth, _):
            first = plane(0, bitDepth > 8 ? .r16Unorm : .r8Unorm)
            second = plane(1, bitDepth > 8 ? .rg16Unorm : .rg8Unorm)
        }
        guard let first, let second else { return false }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = destination
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        var uniforms = Self.uniforms(for: signal, settings: settings,
                                     sdrTarget: destination.pixelFormat != Self.hdrFormat)
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(first, index: 0)
        encoder.setFragmentTexture(second, index: 1)
        encoder.setFragmentSamplerState(sampler, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SIMD4<Float>>.stride * uniforms.count, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        // The decoder's surfaces stay alive until the GPU has read them.
        commandBuffer.addCompletedHandler { _ in _ = held }
        return true
    }

    private func pipeline(for format: MTLPixelFormat) -> MTLRenderPipelineState? {
        if let pipeline = pipelines[format] { return pipeline }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "raveFrameVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "raveFrameFragment")
        descriptor.colorAttachments[0].pixelFormat = format
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        pipelines[format] = pipeline
        return pipeline
    }

    // MARK: Uniforms

    /// The shader's inputs, eight `float4`s, all computed from `HDRColorMath`
    /// so the shader carries no constants of its own beyond the transfer
    /// curves (which are generated from the same source):
    /// 0-2 YCbCr→R'G'B' rows (xyz) and bias (w); 3-5 gamut rows (xyz) and
    /// HLG luminance weights (w); 6 layout, transfer, scale to SDR-white
    /// units, HLG system gamma; 7 roll-off knee, peak, ceiling, enabled.
    static func uniforms(for signal: RAVEFrameSignal, settings: Settings, sdrTarget: Bool) -> [SIMD4<Float>] {
        var ycc = (matrix: HDRColorMath.Matrix3.identity, bias: (0.0, 0.0, 0.0))
        var layout: Float = 0
        if case .biplanar(let bitDepth, let fullRange) = signal.layout {
            layout = 1
            ycc = HDRColorMath.yCbCrToRGB(signal.matrix, bitDepth: bitDepth, fullRange: fullRange,
                                          codeScale: bitDepth > 8 ? 65535.0 / 64 : 255)
        }
        let gamut = HDRColorMath.conversion(from: signal.primaries, to: .displayP3)
        let luma = signal.primaries.luminanceWeights
        let white = max(settings.referenceWhiteNits, 1)
        let transfer: Float, scale: Double, statedPeak: Double
        switch signal.transfer {
        case .sdr: transfer = 0; scale = 1; statedPeak = white
        case .pq: transfer = 1; scale = HDRColorMath.PQ.peakNits / white
            statedPeak = settings.contentPeakNits ?? signal.statedPeakNits ?? 1000
        case .hlg: transfer = 2; scale = HDRColorMath.hlgNominalPeakNits / white
            statedPeak = HDRColorMath.hlgNominalPeakNits
        case .linear: transfer = 3; scale = 1
            statedPeak = settings.contentPeakNits ?? signal.statedPeakNits ?? 1000
        }
        // An 8-bit target shows nothing above 1.
        let ceiling = sdrTarget ? 1 : max(settings.headroom, 1)
        let rolloff = signal.transfer == .sdr ? nil
            : HDRColorMath.Rolloff(contentPeak: statedPeak / white, headroom: ceiling)
        func row(_ r: [Double], _ w: Double) -> SIMD4<Float> { SIMD4(Float(r[0]), Float(r[1]), Float(r[2]), Float(w)) }
        return [
            row(ycc.matrix.rows[0], ycc.bias.0), row(ycc.matrix.rows[1], ycc.bias.1), row(ycc.matrix.rows[2], ycc.bias.2),
            row(gamut.rows[0], luma.0), row(gamut.rows[1], luma.1), row(gamut.rows[2], luma.2),
            SIMD4(layout, transfer, Float(scale), Float(HDRColorMath.hlgSystemGamma())),
            SIMD4(Float(rolloff?.knee ?? 0), Float(rolloff?.peak ?? 0), Float(rolloff?.ceiling ?? 0), rolloff == nil ? 0 : 1),
        ]
    }

    // MARK: Shader

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct FrameVertex { float4 position [[position]]; float2 uv; };

    struct FrameUniforms {
        float4 yccR, yccG, yccB;
        float4 gamutR, gamutG, gamutB;
        float4 signal;
        float4 rolloff;
    };

    vertex FrameVertex raveFrameVertex(uint id [[vertex_id]]) {
        float2 p = float2(float((id << 1) & 2), float(id & 2));
        FrameVertex out;
        out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        out.uv = float2(p.x, 1.0 - p.y);
        return out;
    }

    static float3 srgbDecode(float3 v) {
        v = saturate(v);
        return select(pow((v + 0.055) / 1.055, float3(2.4)), v / 12.92, v <= 0.04045);
    }

    // SMPTE ST 2084, to a fraction of 10000 nits.
    static float3 pqDecode(float3 v) {
        float3 p = pow(saturate(v), float3(1.0 / \(HDRColorMath.PQ.m2)));
        return pow(max(p - \(HDRColorMath.PQ.c1), 0.0) / (\(HDRColorMath.PQ.c2) - \(HDRColorMath.PQ.c3) * p),
                   float3(1.0 / \(HDRColorMath.PQ.m1)));
    }

    // BT.2100 HLG inverse OETF, to scene light 0-1.
    static float3 hlgDecode(float3 v) {
        v = saturate(v);
        return select((exp((v - \(HDRColorMath.HLG.c)) / \(HDRColorMath.HLG.a)) + \(HDRColorMath.HLG.b)) / 12.0,
                      v * v / 3.0, v <= 0.5);
    }

    fragment float4 raveFrameFragment(FrameVertex in [[stage_in]],
                                      texture2d<float> first [[texture(0)]],
                                      texture2d<float> second [[texture(1)]],
                                      sampler s [[sampler(0)]],
                                      constant FrameUniforms &u [[buffer(0)]]) {
        float3 c;
        if (u.signal.x > 0.5) {
            float3 ycc = float3(first.sample(s, in.uv).r, second.sample(s, in.uv).rg);
            c = float3(dot(u.yccR.xyz, ycc) + u.yccR.w,
                       dot(u.yccG.xyz, ycc) + u.yccG.w,
                       dot(u.yccB.xyz, ycc) + u.yccB.w);
        } else {
            c = first.sample(s, in.uv).rgb;
        }
        int transfer = int(u.signal.y + 0.5);
        if (transfer == 0) {
            c = srgbDecode(c);
        } else if (transfer == 1) {
            c = pqDecode(c);
        } else if (transfer == 2) {
            // The OOTF works on luminance, not per channel.
            c = hlgDecode(c);
            float y = max(dot(c, float3(u.gamutR.w, u.gamutG.w, u.gamutB.w)), 1e-6);
            c *= pow(y, u.signal.w - 1.0);
        }
        c *= u.signal.z;
        c = float3(dot(u.gamutR.xyz, c), dot(u.gamutG.xyz, c), dot(u.gamutB.xyz, c));
        if (u.rolloff.w > 0.5) {
            // On the brightest channel, scaling all three, so hue holds.
            float knee = u.rolloff.x, peak = u.rolloff.y, ceiling = u.rolloff.z;
            float m = max(max(c.r, c.g), c.b);
            if (m > knee) {
                float span = (ceiling - knee) / (peak - knee);
                float a = span / (1.0 - span);
                float t = min((m - knee) / (peak - knee), 1.0);
                c *= (knee + (ceiling - knee) * t * (1.0 + a) / (t + a)) / m;
            }
        }
        return float4(c, 1.0);
    }
    """
}
#endif
