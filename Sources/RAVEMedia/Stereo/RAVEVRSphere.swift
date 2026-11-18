/*
 RAVEMedia - VR video and photos on a sphere around the viewer

 Our own renderer for 180° and 360° equirectangular and fisheye pictures,
 mono or packed side by side / over under (Vergence's `VRFormat`), drawn in
 an immersive space. Nothing of Apple's projected-media support is used:
 the sphere is `VRSphereMesh` (each vertex carries where its direction
 lands in one eye's picture, so a fisheye needs no remap pass), and one
 Shader Graph material samples the packed frame twice, each eye's
 coordinates moved into that eye's part of the frame, through a Camera
 Index Switch. The material is written out as USDA on first use, like
 `StereoStillMaterial`, so the package carries no Reality Composer project.

 Video: frames are pulled from the player with an `AVPlayerItemVideoOutput`
 (BGRA, decoded to the display's timing by a `CADisplayLink`) and copied
 into a `LowLevelTexture` with one blit, so the picture follows the player
 through seeks, rate changes and item replacements. The texture is sRGB:
 HDR video is shown tone mapped to SDR by the decoder. Photos: one
 `TextureResource` from the image.

 The sphere's radius (`radius`, metres) is far enough that its own
 geometry adds no noticeable parallax between the eyes: the depth is the
 picture's.
 */

#if os(visionOS)
import AVFoundation
import CoreVideo
import Metal
import QuartzCore
import RealityKit
import UniformTypeIdentifiers
import VergenceCore

@MainActor
public final class RAVEVRSphere {
    /// Holds the sphere; place it at the viewer's head, facing where the
    /// picture's centre should be (-Z).
    public let entity = Entity()
    private let sphere = Entity()

    public private(set) var format: VRFormat?
    /// The eyes are swapped (a file that stores the right eye first).
    public var swapsEyes = false { didSet { if swapsEyes != oldValue { applyEyeRegions() } } }
    public var radius: Float = 12 { didSet { sphere.scale = SIMD3(repeating: radius) } }
    /// Frames shown since the player was set, for diagnostics.
    public private(set) var framesShown = 0
    /// The packed frame's size in pixels, once one arrived.
    public private(set) var frameSize: CGSize?

    private var material: ShaderGraphMaterial?
    private var meshProjection: VRProjection?
    private var texture: LowLevelTexture?
    private var textureResource: TextureResource?

    private var player: AVPlayer?
    private var output: AVPlayerItemVideoOutput?
    private var outputItem: AVPlayerItem?
    private var displayLink: CADisplayLink?
    private let device = MTLCreateSystemDefaultDevice()
    private lazy var queue = device?.makeCommandQueue()
    private var textureCache: CVMetalTextureCache?

    public init() {
        entity.name = "rave-vr-sphere"
        sphere.name = "rave-vr-sphere-mesh"
        sphere.scale = SIMD3(repeating: radius)
        entity.addChild(sphere)
    }

    /// Sets how the picture is laid out; rebuilds the mesh when the
    /// projection changes. A flat format shows nothing.
    public func setFormat(_ format: VRFormat?) async {
        self.format = format
        guard let format, format.projection.isImmersive else {
            sphere.components.remove(ModelComponent.self)
            meshProjection = nil
            return
        }
        do {
            if material == nil {
                var template = try await VRSphereMaterial.template()
                // Seen from inside only, but a sphere has nothing to hide
                // behind it: no culling, whichever way RealityKit winds.
                template.faceCulling = .none
                material = template
            }
        } catch {
            RAVEMediaLog.vr.error("VR sphere material failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        if meshProjection != format.projection {
            guard let built = VRSphereMesh.make(for: format.projection) else { return }
            var descriptor = MeshDescriptor(name: "vr-sphere")
            descriptor.positions = MeshBuffer(built.positions)
            // RealityKit's texture coordinates run bottom-up; the mesh's are
            // the picture's own, top-down.
            descriptor.textureCoordinates = MeshBuffer(built.eyeCoordinates.map { SIMD2($0.x, 1 - $0.y) })
            descriptor.primitives = .triangles(built.indices)
            do {
                let mesh = try MeshResource.generate(from: [descriptor])
                meshProjection = format.projection
                sphere.components.set(ModelComponent(mesh: mesh, materials: []))
            } catch {
                RAVEMediaLog.vr.error("VR sphere mesh failed: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
        applyEyeRegions()
    }

    /// Shows `image` (a packed photo) on the sphere.
    public func show(image: CGImage) async throws {
        stopVideo()
        let resource = try await TextureResource(image: image, options: .init(semantic: .color))
        texture = nil
        frameSize = CGSize(width: image.width, height: image.height)
        setTexture(resource)
    }

    /// Shows `player`'s picture on the sphere, frame by frame, until another
    /// player, an image or nil replaces it.
    public func show(player: AVPlayer?) {
        guard player !== self.player else { return }
        stopVideo()
        self.player = player
        framesShown = 0
        guard player != nil else { return }
        if let device, textureCache == nil {
            CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
        }
        let link = CADisplayLink(target: DisplayLinkTarget { [weak self] in self?.tick() },
                                 selector: #selector(DisplayLinkTarget.fire))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    /// Stops pulling frames and lets the texture go.
    public func stop() {
        stopVideo()
        texture = nil
        textureResource = nil
        frameSize = nil
        sphere.components.remove(ModelComponent.self)
        meshProjection = nil
    }

    private func stopVideo() {
        displayLink?.invalidate()
        displayLink = nil
        if let output, let outputItem { outputItem.remove(output) }
        output = nil
        outputItem = nil
        player = nil
    }

    // MARK: Frames

    private func tick() {
        guard let player, let item = player.currentItem else { return }
        if outputItem !== item {
            if let output, let outputItem { outputItem.remove(output) }
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ])
            item.add(output)
            self.output = output
            outputItem = item
        }
        guard let output else { return }
        let time = output.itemTime(forHostTime: CACurrentMediaTime())
        guard output.hasNewPixelBuffer(forItemTime: time),
              let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { return }
        upload(buffer)
    }

    private func upload(_ buffer: CVPixelBuffer) {
        guard let queue, let textureCache else { return }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        if texture == nil || texture?.descriptor.width != width || texture?.descriptor.height != height {
            var descriptor = LowLevelTexture.Descriptor()
            descriptor.textureType = .type2D
            descriptor.width = width
            descriptor.height = height
            descriptor.depth = 1
            descriptor.arrayLength = 1
            descriptor.mipmapLevelCount = 1
            descriptor.pixelFormat = .bgra8Unorm_srgb
            descriptor.textureUsage = [.shaderRead]
            do {
                let texture = try LowLevelTexture(descriptor: descriptor)
                let resource = try TextureResource(from: texture)
                self.texture = texture
                frameSize = CGSize(width: width, height: height)
                setTexture(resource)
            } catch {
                RAVEMediaLog.vr.error("VR sphere texture failed: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
        var cvTexture: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, buffer, nil, .bgra8Unorm_srgb,
                                                  width, height, 0, &cvTexture)
        guard let texture, let cvTexture, let source = CVMetalTextureGetTexture(cvTexture),
              let commands = queue.makeCommandBuffer() else { return }
        let destination = texture.replace(using: commands)
        guard let blit = commands.makeBlitCommandEncoder() else { return }
        blit.copy(from: source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: destination, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
        blit.endEncoding()
        // The pixel buffer must outlive the copy.
        commands.addCompletedHandler { _ in _ = cvTexture; _ = buffer }
        commands.commit()
        framesShown += 1
        if framesShown == 1 {
            RAVEMediaLog.vr.info("VR sphere: first frame \(width, privacy: .public)×\(height, privacy: .public)")
        }
    }

    // MARK: Material

    private func setTexture(_ resource: TextureResource) {
        textureResource = resource
        applyEyeRegions()
    }

    private func applyEyeRegions() {
        guard var material, let format else { return }
        // Bottom-up texture space: a region at top-down offset y with height
        // h starts at 1 - h - y.
        func bottomUp(_ region: (scale: SIMD2<Float>, offset: SIMD2<Float>)) -> (SIMD2<Float>, SIMD2<Float>) {
            (region.scale, SIMD2(region.offset.x, 1 - region.scale.y - region.offset.y))
        }
        var left = bottomUp(format.eyeRegion(.left))
        var right = bottomUp(format.eyeRegion(.right))
        if swapsEyes { swap(&left, &right) }
        do {
            // A frame can arrive before the material has loaded: bind it here too.
            if let textureResource {
                try material.setParameter(name: VRSphereMaterial.frameParameter, value: .textureResource(textureResource))
            }
            try material.setParameter(name: "LeftScale", value: .simd2Float(left.0))
            try material.setParameter(name: "LeftOffset", value: .simd2Float(left.1))
            try material.setParameter(name: "RightScale", value: .simd2Float(right.0))
            try material.setParameter(name: "RightOffset", value: .simd2Float(right.1))
        } catch {
            RAVEMediaLog.vr.error("VR sphere eye parameters failed")
            return
        }
        self.material = material
        if textureResource != nil, var model = sphere.components[ModelComponent.self] {
            model.materials = [material]
            sphere.components.set(model)
        }
    }
}

/// `CADisplayLink` retains its target; this keeps the sphere out of it.
private final class DisplayLinkTarget: NSObject {
    let action: @MainActor () -> Void
    init(_ action: @escaping @MainActor () -> Void) { self.action = action }
    @MainActor @objc func fire() { action() }
}

/// The sphere's material: one packed-frame texture sampled for each eye at
/// `uv * EyeScale + EyeOffset`, chosen by a Camera Index Switch, into an
/// unlit surface with RealityKit's tone map off.
@MainActor
enum VRSphereMaterial {
    static let frameParameter = "Frame"
    private static var loaded: ShaderGraphMaterial?

    static func template() async throws -> ShaderGraphMaterial {
        if let loaded { return loaded }
        let url = try writeFiles()
        let material = try await ShaderGraphMaterial(named: "/Root/VRSphere", from: url)
        loaded = material
        return material
    }

    private static func writeFiles() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("RAVEVRSphere", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let placeholder = directory.appendingPathComponent("placeholder.png")
        if !FileManager.default.fileExists(atPath: placeholder.path) {
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            guard let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let image = context.makeImage(),
                  let destination = CGImageDestinationCreateWithURL(placeholder as CFURL, UTType.png.identifier as CFString, 1, nil)
            else { throw CocoaError(.fileWriteUnknown) }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        }
        let url = directory.appendingPathComponent("VRSphere.usda")
        try usda.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private static func eye(_ name: String) -> String {
        """
                def Shader "\(name)Mul"
                {
                    uniform token info:id = "ND_multiply_vector2"
                    float2 inputs:in1.connect = </Root/VRSphere/UV.outputs:out>
                    float2 inputs:in2.connect = </Root/VRSphere.inputs:\(name)Scale>
                    float2 outputs:out
                }

                def Shader "\(name)Add"
                {
                    uniform token info:id = "ND_add_vector2"
                    float2 inputs:in1.connect = </Root/VRSphere/\(name)Mul.outputs:out>
                    float2 inputs:in2.connect = </Root/VRSphere.inputs:\(name)Offset>
                    float2 outputs:out
                }

                def Shader "\(name)Image"
                {
                    uniform token info:id = "ND_image_color4"
                    asset inputs:file.connect = </Root/VRSphere.inputs:Frame>
                    float2 inputs:texcoord.connect = </Root/VRSphere/\(name)Add.outputs:out>
                    string inputs:uaddressmode = "clamp"
                    string inputs:vaddressmode = "clamp"
                    color4f outputs:out
                }

        """
    }

    private static let usda = """
    #usda 1.0
    (
        defaultPrim = "Root"
        metersPerUnit = 1
        upAxis = "Y"
    )

    def Xform "Root"
    {
        def Material "VRSphere"
        {
            asset inputs:Frame = @placeholder.png@
            float2 inputs:LeftScale = (1, 1)
            float2 inputs:LeftOffset = (0, 0)
            float2 inputs:RightScale = (1, 1)
            float2 inputs:RightOffset = (0, 0)
            prepend token outputs:mtlx:surface.connect = </Root/VRSphere/Surface.outputs:out>
            token outputs:realitykit:vertex

            def Shader "Surface"
            {
                uniform token info:id = "ND_realitykit_unlit_surfaceshader"
                bool inputs:applyPostProcessToneMap = false
                color3f inputs:color.connect = </Root/VRSphere/Combine3.outputs:out>
                float inputs:opacity = 1
                token outputs:out
            }

            def Shader "UV"
            {
                uniform token info:id = "ND_texcoord_vector2"
                int inputs:index = 0
                float2 outputs:out
            }

    \(eye("Left"))\(eye("Right"))
            def Shader "EyeSwitch"
            {
                uniform token info:id = "ND_realitykit_geometry_switch_cameraindex_color4"
                color4f inputs:left.connect = </Root/VRSphere/LeftImage.outputs:out>
                color4f inputs:mono.connect = </Root/VRSphere/LeftImage.outputs:out>
                color4f inputs:right.connect = </Root/VRSphere/RightImage.outputs:out>
                color4f outputs:out
            }

            def Shader "Separate4"
            {
                uniform token info:id = "ND_separate4_color4"
                color4f inputs:in.connect = </Root/VRSphere/EyeSwitch.outputs:out>
                float outputs:outa
                float outputs:outb
                float outputs:outg
                float outputs:outr
            }

            def Shader "Combine3"
            {
                uniform token info:id = "ND_combine3_color3"
                float inputs:in1.connect = </Root/VRSphere/Separate4.outputs:outr>
                float inputs:in2.connect = </Root/VRSphere/Separate4.outputs:outg>
                float inputs:in3.connect = </Root/VRSphere/Separate4.outputs:outb>
                color3f outputs:out
            }
        }
    }
    """
}
#endif
