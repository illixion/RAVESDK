#if canImport(CoreImage) && canImport(ImageIO)
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO

/// HDR photos (an iPhone's gain-map HEIC, an ISO 21496 gain map, a PQ or HLG
/// still) as the display convention has them: extended linear Display P3,
/// where 1.0 is SDR white and highlights are values above it, brought within
/// the display's headroom with Core Image's headroom tone map (which leaves
/// everything well below the peak as it was).
///
/// This is Convolution's `HDRStills` recipe, device-checked there against
/// the flat extended-range view and the AI 3D still (`RAVEStereoPhotoView`,
/// which takes exactly these images), moved here so every app decodes an HDR
/// still the same way. An SDR photo decodes to the same pixels as without it.
@available(macOS 15.0, iOS 18.0, tvOS 18.0, visionOS 2.0, *)
public enum RAVEHDRStill {
    /// A half-float image and the headroom it is shown with. A rendered
    /// CGImage no longer reports its headroom, so it travels beside it.
    public struct Image: @unchecked Sendable {
        public let image: CGImage
        public let headroom: Float
    }

    /// Options asking ImageIO for the HDR rendition (gain map applied, PQ or
    /// HLG expanded), added to `options`.
    public static func decodeOptions(_ options: [CFString: Any] = [:]) -> [CFString: Any] {
        var options = options
        options[kCGImageSourceDecodeRequest] = kCGImageSourceDecodeToHDR
        return options
    }

    /// `image` (an HDR decode) as Core Image input, its highlights brought
    /// within `headroom`. Nil for an SDR image: use it as it is.
    public static func toneMapped(_ image: CGImage, headroom target: Float) -> (image: CIImage, headroom: Float)? {
        let content = Float(image.contentHeadroom)
        guard content > 1 else { return nil }
        let input = CIImage(cgImage: image)
        guard content > target else { return (input, content) }
        let filter = CIFilter.toneMapHeadroom()
        filter.inputImage = input
        filter.sourceHeadroom = content
        filter.targetHeadroom = target
        guard let output = filter.outputImage else { return nil }
        return (output, target)
    }

    private static let linear = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    private static let context = CIContext(options: [.workingColorSpace: linear, .cacheIntermediates: false])

    /// `toneMapped` baked into a half-float, extended linear P3 bitmap, for
    /// consumers that take a CGImage (`RAVEStereoPhotoView`). Nil for SDR.
    public static func toneMappedImage(_ image: CGImage, headroom: Float) -> Image? {
        guard let mapped = toneMapped(image, headroom: headroom),
              let baked = context.createCGImage(mapped.image, from: mapped.image.extent,
                                                format: .RGBAh, colorSpace: linear) else { return nil }
        return Image(image: baked, headroom: mapped.headroom)
    }

    /// Decodes encoded photo `data` as HDR and bakes it for display with
    /// `headroom` (default: the headset's measured window headroom). Nil
    /// when the photo is SDR or can't be read: show it the usual way.
    public static func decode(_ data: Data,
                              headroom: Float = Float(RAVEDisplayHeadroom.measuredVisionWindow)) -> Image? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions() as CFDictionary) else { return nil }
        return toneMappedImage(image, headroom: headroom)
    }
}
#endif
