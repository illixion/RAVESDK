#if canImport(RealityKit) && canImport(Metal)
import CoreVideo
import Foundation
import Metal
import RealityKit
#if canImport(UIKit)
import UIKit
#endif

/// A RealityKit texture that shows decoded video frames, HDR included, on a
/// mesh of your own: a curved screen, a backdrop, anything a
/// `VideoPlayerComponent` (which draws its own flat screen) can't be.
///
/// It is Convolution's HDR-stills recipe made per-frame. Those stills are
/// half-float extended-linear Display P3 textures on an unlit material with
/// tone mapping off, which matched the flat extended-range view step for step
/// past SDR white on the headset. A texture that changes every frame is a
/// `LowLevelTexture`, which can't be created from an image or given the
/// `.hdrColor` semantic, so each frame is converted (`RAVEFrameConverter`)
/// into the form RealityKit stores such a texture in.
///
/// An HDR frame gets a half-float texture, an SDR one an 8-bit sRGB texture
/// (in Display P3 too: sRGB frames copied in unconverted showed with P3's
/// wider primaries, oversaturated). The texture is rebuilt when the picture
/// changes size or range; `update` says so, and the material needs
/// `resource` again.
@available(macOS 15.0, iOS 18.0, tvOS 26.0, visionOS 2.0, *)
@MainActor
public final class RAVEFrameTexture {
    public enum Range: Sendable {
        /// HDR frames keep their highlights.
        case display
        /// Everything is brought to SDR, for a picture headed somewhere
        /// 8-bit (a virtual camera, a recording).
        case sdr
    }

    public private(set) var resource: TextureResource?
    /// The picture is HDR and shown as such.
    public private(set) var isHDR = false
    public var settings: RAVEFrameConverter.Settings

    private let range: Range
    private let mipmapped: Bool
    private let converter: RAVEFrameConverter?
    private let queue: MTLCommandQueue?
    private var texture: LowLevelTexture?
    private var built: (width: Int, height: Int, format: MTLPixelFormat) = (0, 0, .invalid)
    private var warnedUnsupported = false
    /// Set from a Metal completion handler if a command buffer aborts (for
    /// example a race with backgrounding), so the next foreground frame
    /// replaces the `LowLevelTexture` cleanly instead of keeping unwritten
    /// swapchain surfaces.
    private let errorLock = NSLock()
    private nonisolated(unsafe) var commandBufferFailed = false

    /// - Parameter mipmapped: rebuild a mip chain each frame. Worth it for
    ///   fine detail drawn small or at an angle (a desktop's text shimmers
    ///   without it); not for a picture seen about 1:1.
    public init(mipmapped: Bool = true, range: Range = .display,
                settings: RAVEFrameConverter.Settings = .init()) {
        self.mipmapped = mipmapped
        self.range = range
        self.settings = settings
        converter = RAVEFrameConverter()
        queue = converter?.device.makeCommandQueue()
    }

    /// Draws `frame`. True when the texture was rebuilt (first frame, a new
    /// size, SDR to HDR or back), so the material needs the new `resource`.
    @discardableResult
    public func update(_ frame: CVPixelBuffer) -> Bool {
        #if canImport(UIKit)
        // visionOS and iOS abort GPU work submitted from the background
        // (`kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted`).
        // Calling `LowLevelTexture.replace(using:)` with an aborted buffer
        // hands RealityKit unwritten swapchain textures; skip until foreground.
        guard UIApplication.shared.applicationState != .background else { return false }
        #endif
        guard let converter, let queue else { return false }
        guard let signal = RAVEFrameSignal(frame) else {
            if !warnedUnsupported {
                warnedUnsupported = true
                RAVEMediaLog.hdr.error("Frame texture: pixel format \(CVPixelBufferGetPixelFormatType(frame), privacy: .public) is not one the converter takes")
            }
            return false
        }
        let width = CVPixelBufferGetWidth(frame), height = CVPixelBufferGetHeight(frame)
        let hdr = range == .display && signal.isHDR
        let format = hdr ? RAVEFrameConverter.hdrFormat : RAVEFrameConverter.sdrFormat
        errorLock.lock()
        let hadGPUError = commandBufferFailed
        commandBufferFailed = false
        errorLock.unlock()
        var rebuilt = false
        if texture == nil || hadGPUError || built != (width, height, format) {
            guard rebuild(width: width, height: height, format: format) else { return false }
            rebuilt = true
            isHDR = hdr
            RAVEMediaLog.hdr.info("Frame texture: \(width, privacy: .public)×\(height, privacy: .public) \(signal.transfer.rawValue, privacy: .public) \(signal.primaries.rawValue, privacy: .public), \(hdr ? "half float" : "8-bit", privacy: .public)")
        }
        guard let texture, let commandBuffer = queue.makeCommandBuffer() else { return rebuilt }
        let destination = texture.replace(using: commandBuffer)
        guard converter.encode(frame, signal: signal, into: destination, settings: settings,
                               commandBuffer: commandBuffer) else { return rebuilt }
        if mipmapped, let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: destination)
            blit.endEncoding()
        }
        commandBuffer.addCompletedHandler { [weak self] buffer in
            guard buffer.status == .error, let self else { return }
            self.errorLock.lock()
            let first = !self.commandBufferFailed
            self.commandBufferFailed = true
            self.errorLock.unlock()
            if first {
                RAVEMediaLog.hdr.error("Frame texture: Metal command buffer failed (\(buffer.error?.localizedDescription ?? "unknown", privacy: .public)); rebuilding texture on next frame")
            }
        }
        commandBuffer.commit()
        return rebuilt
    }

    /// An unlit material showing the texture as it is: tone mapping off, so
    /// SDR white is the window's white and highlights go above it.
    public func material(sampler: MTLSamplerDescriptor? = nil) -> UnlitMaterial? {
        guard let resource else { return nil }
        var material = UnlitMaterial(applyPostProcessToneMap: false)
        let texture: MaterialParameters.Texture = sampler.map { .init(resource, sampler: .init($0)) } ?? .init(resource)
        material.color = .init(tint: .white, texture: texture)
        return material
    }

    private func rebuild(width: Int, height: Int, format: MTLPixelFormat) -> Bool {
        let levels = mipmapped ? Int(log2(Double(max(width, height)))) + 1 : 1
        let descriptor = LowLevelTexture.Descriptor(
            textureType: .type2D, pixelFormat: format, width: width, height: height,
            mipmapLevelCount: levels, textureUsage: [.shaderRead, .shaderWrite, .renderTarget])
        guard let texture = try? LowLevelTexture(descriptor: descriptor),
              let resource = try? TextureResource(from: texture) else { return false }
        self.texture = texture
        self.resource = resource
        built = (width, height, format)
        return true
    }
}
#endif
