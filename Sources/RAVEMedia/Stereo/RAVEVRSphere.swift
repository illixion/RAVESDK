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
    public var radius: Float = 12 { didSet { applyScale() } }

    /// How the picture is shown: around the viewer, or as a flat 1 × 1 m
    /// panel (scaled by its parent) looking into it (`VRViewport`), the
    /// cinema's Big Screen for a VR video.
    public enum Presentation: Hashable, Sendable {
        case sphere
        case panel(VRViewport)
    }
    public private(set) var presentation: Presentation = .sphere
    /// Frames shown since the player was set, for diagnostics.
    public private(set) var framesShown = 0
    /// The packed frame's size in pixels, once one arrived.
    public private(set) var frameSize: CGSize?
    /// Finds a fisheye's picture ellipse in the first frame (`FisheyeEllipseFit`)
    /// when the format leaves it at `.inscribed`: circles and ovals on black
    /// rarely touch the eye's edges. A host that set the ellipse by hand
    /// passes a non-inscribed one and is left alone.
    public var fitsFisheyeEllipse = true
    /// The ellipse found in the picture, once one was.
    public private(set) var fittedEllipse: EyeEllipse?
    private var ellipseChecked = false

    private var material: ShaderGraphMaterial?
    /// What the mesh was built for.
    private var meshKey: MeshKey?
    private struct MeshKey: Equatable {
        var projection: VRProjection
        var presentation: Presentation
    }
    private var texture: LowLevelTexture?
    private var textureResource: TextureResource?

    private var player: AVPlayer?
    private var output: AVPlayerItemVideoOutput?
    private var outputItem: AVPlayerItem?
    private var displayLink: CADisplayLink?
    private let device = MTLCreateSystemDefaultDevice()
    private lazy var queue = device?.makeCommandQueue()
    private var textureCache: CVMetalTextureCache?
    /// Display-link ticks since the player was set without a frame shown,
    /// and whether the reason was logged; a sphere that never gets a frame
    /// says why once instead of staying silent.
    private var ticksWithoutFrame = 0
    private var reportedNoFrame = false
    private var reportedUploadFailure = false

    public init() {
        entity.name = "rave-vr-sphere"
        sphere.name = "rave-vr-sphere-mesh"
        applyScale()
        entity.addChild(sphere)
    }

    /// Sets how the picture is laid out; rebuilds the mesh when the
    /// projection changes. A flat format shows nothing.
    public func setFormat(_ format: VRFormat?) async {
        var format = format
        if let fittedEllipse, let given = format, case .fisheye(_, .inscribed) = given.projection {
            format?.projection = given.projection.withEllipse(fittedEllipse)
        }
        if format?.projection != self.format?.projection { ellipseChecked = fittedEllipse != nil }
        self.format = format
        guard let format, format.projection.isImmersive else {
            sphere.components.remove(ModelComponent.self)
            meshKey = nil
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
        guard rebuildMeshIfNeeded() else { return }
        applyEyeRegions()
    }

    /// Shows the picture around the viewer, or as a panel looking into it.
    /// A panel's view can change every frame of a drag: only its picture
    /// coordinates are rebuilt, the material stays.
    public func setPresentation(_ presentation: Presentation) {
        var presentation = presentation
        if case .panel(let view) = presentation, let projection = format?.projection {
            presentation = .panel(view.clamped(to: projection))
        }
        guard presentation != self.presentation else { return }
        self.presentation = presentation
        applyScale()
        _ = rebuildMeshIfNeeded()
    }

    private func applyScale() {
        sphere.scale = presentation == .sphere ? SIMD3(repeating: radius) : SIMD3(repeating: 1)
    }

    /// Builds the mesh for the format and presentation if it isn't already;
    /// false when it couldn't be.
    private func rebuildMeshIfNeeded() -> Bool {
        guard let projection = format?.projection, projection.isImmersive else { return false }
        let key = MeshKey(projection: projection, presentation: presentation)
        guard meshKey != key else { return true }
        let built: VRSphereMesh? = switch presentation {
        case .sphere: VRSphereMesh.make(for: projection)
        case .panel(let view): VRSphereMesh.viewport(view, projection: projection)
        }
        guard let built else { return false }
        var descriptor = MeshDescriptor(name: "vr-sphere")
        descriptor.positions = MeshBuffer(built.positions)
        // RealityKit's texture coordinates run bottom-up; the mesh's are
        // the picture's own, top-down.
        descriptor.textureCoordinates = MeshBuffer(built.eyeCoordinates.map { SIMD2($0.x, 1 - $0.y) })
        descriptor.primitives = .triangles(built.indices)
        do {
            let mesh = try MeshResource.generate(from: [descriptor])
            meshKey = key
            if var model = sphere.components[ModelComponent.self] {
                model.mesh = mesh
                sphere.components.set(model)
            } else {
                // Black until a frame is bound: a model without a material
                // draws RealityKit's purple stripes.
                sphere.components.set(ModelComponent(mesh: mesh, materials: [Self.waitingMaterial]))
            }
            return true
        } catch {
            RAVEMediaLog.vr.error("VR sphere mesh failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private static var waitingMaterial: UnlitMaterial {
        var material = UnlitMaterial(color: .black)
        material.faceCulling = .none
        return material
    }

    /// Shows `image` (a packed photo) on the sphere.
    public func show(image: CGImage) async throws {
        stopVideo()
        fitEllipseIfNeeded(width: image.width, height: image.height) { region in
            Self.luma(of: image, region: region)
        }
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
        ticksWithoutFrame = 0
        reportedNoFrame = false
        reportedUploadFailure = false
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
        fittedEllipse = nil
        ellipseChecked = false
        texture = nil
        textureResource = nil
        frameSize = nil
        sphere.components.remove(ModelComponent.self)
        meshKey = nil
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
              let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else {
            noteNoFrame(item: item, player: player, time: time)
            return
        }
        upload(buffer)
    }

    /// Logs once, about two seconds in, why no frame has reached the sphere.
    private func noteNoFrame(item: AVPlayerItem, player: AVPlayer, time: CMTime) {
        guard framesShown == 0, !reportedNoFrame else { return }
        ticksWithoutFrame += 1
        guard ticksWithoutFrame >= 180 else { return }
        reportedNoFrame = true
        RAVEMediaLog.vr.error("""
            VR sphere: no frame from the player after \(self.ticksWithoutFrame, privacy: .public) ticks: \
            item status \(item.status.rawValue, privacy: .public), rate \(player.rate, privacy: .public), \
            item time \(time.seconds, privacy: .public), outputs \(item.outputs.count, privacy: .public), \
            presentation \(Int(item.presentationSize.width), privacy: .public)×\(Int(item.presentationSize.height), privacy: .public)
            """)
    }

    private func noteUploadFailure(_ reason: String, buffer: CVPixelBuffer) {
        guard !reportedUploadFailure else { return }
        reportedUploadFailure = true
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let code = String(format: "%c%c%c%c", (format >> 24) & 0xFF, (format >> 16) & 0xFF, (format >> 8) & 0xFF, format & 0xFF)
        RAVEMediaLog.vr.error("""
            VR sphere: frame not copied (\(reason, privacy: .public)): \(CVPixelBufferGetWidth(buffer), privacy: .public)×\
            \(CVPixelBufferGetHeight(buffer), privacy: .public) '\(code, privacy: .public)', \
            IOSurface \(CVPixelBufferGetIOSurface(buffer) != nil, privacy: .public)
            """)
    }

    private func upload(_ buffer: CVPixelBuffer) {
        guard let queue, let textureCache else { return }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        fitEllipseIfNeeded(width: width, height: height) { region in Self.luma(of: buffer, region: region) }
        if texture == nil || texture?.descriptor.width != width || texture?.descriptor.height != height {
            var descriptor = LowLevelTexture.Descriptor()
            descriptor.textureType = .type2D
            descriptor.width = width
            descriptor.height = height
            descriptor.depth = 1
            descriptor.arrayLength = 1
            descriptor.mipmapLevelCount = 1
            descriptor.pixelFormat = .bgra8Unorm_srgb
            descriptor.textureUsage = [.shaderRead, .renderTarget]
            do {
                let texture = try LowLevelTexture(descriptor: descriptor)
                clearToBlack(texture)
                let resource = try TextureResource(from: texture)
                self.texture = texture
                frameSize = CGSize(width: width, height: height)
                setTexture(resource)
            } catch {
                RAVEMediaLog.vr.error("VR sphere texture failed: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else {
            noteUploadFailure("not BGRA", buffer: buffer)
            return
        }
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, buffer, nil, .bgra8Unorm_srgb,
                                                               width, height, 0, &cvTexture)
        guard let texture, let cvTexture, let source = CVMetalTextureGetTexture(cvTexture),
              let commands = queue.makeCommandBuffer() else {
            noteUploadFailure("Metal texture \(status)", buffer: buffer)
            return
        }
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

    /// A new texture holds whatever the GPU memory held (coloured stripes)
    /// until the first frame lands: it starts black instead.
    private func clearToBlack(_ texture: LowLevelTexture) {
        guard let queue, let commands = queue.makeCommandBuffer() else { return }
        let destination = texture.replace(using: commands)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = destination
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        commands.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
        commands.commit()
    }

    // MARK: Fisheye ellipse

    /// Fits the left eye's picture ellipse once per fisheye format, from a
    /// small grey copy of that eye, and rebuilds the mesh with it.
    private func fitEllipseIfNeeded(width: Int, height: Int, luma: (CGRect) -> LumaPlane?) {
        guard fitsFisheyeEllipse, !ellipseChecked, let format,
              case .fisheye(_, let ellipse) = format.projection, ellipse == .inscribed else { return }
        ellipseChecked = true
        let region = format.eyeRegion(.left)
        let rect = CGRect(x: CGFloat(region.offset.x) * CGFloat(width), y: CGFloat(region.offset.y) * CGFloat(height),
                          width: CGFloat(region.scale.x) * CGFloat(width), height: CGFloat(region.scale.y) * CGFloat(height))
        guard let plane = luma(rect), let found = FisheyeEllipseFit.fit(plane) else {
            RAVEMediaLog.vr.info("VR sphere: no fisheye ellipse found, using the whole eye")
            return
        }
        fittedEllipse = found
        RAVEMediaLog.vr.info("VR sphere: fisheye ellipse centre \(found.centerX, format: .fixed(precision: 3), privacy: .public), \(found.centerY, format: .fixed(precision: 3), privacy: .public), radii \(found.radiusX, format: .fixed(precision: 3), privacy: .public) × \(found.radiusY, format: .fixed(precision: 3), privacy: .public)")
        var refined = format
        refined.projection = format.projection.withEllipse(found)
        Task { await setFormat(refined) }
    }

    /// At most this many pixels along an eye's longer side for the fit.
    private static let fitSide = 384

    private static func luma(of buffer: CVPixelBuffer, region: CGRect) -> LumaPlane? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let row = CVPixelBufferGetBytesPerRow(buffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        return sample(region: region) { x, y in
            let p = bytes + y * row + x * 4
            return (Int(p[2]) * 3 + Int(p[1]) * 6 + Int(p[0])) / 10
        }
    }

    private static func luma(of image: CGImage, region: CGRect) -> LumaPlane? {
        guard let cropped = image.cropping(to: region.integral) else { return nil }
        let scale = min(1, CGFloat(fitSide) / CGFloat(max(cropped.width, cropped.height)))
        let w = max(16, Int(CGFloat(cropped.width) * scale)), h = max(16, Int(CGFloat(cropped.height) * scale))
        var pixels = [UInt8](repeating: 0, count: w * h)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return drawn ? LumaPlane(width: w, height: h, pixels: pixels) : nil
    }

    private static func sample(region: CGRect, luma: (Int, Int) -> Int) -> LumaPlane? {
        let scale = min(1, CGFloat(fitSide) / max(region.width, region.height))
        let w = max(16, Int(region.width * scale)), h = max(16, Int(region.height * scale))
        var pixels = [UInt8](repeating: 0, count: w * h)
        for y in 0 ..< h {
            let sy = Int(region.minY + (CGFloat(y) + 0.5) / CGFloat(h) * region.height)
            for x in 0 ..< w {
                let sx = Int(region.minX + (CGFloat(x) + 0.5) / CGFloat(w) * region.width)
                pixels[y * w + x] = UInt8(clamping: luma(sx, sy))
            }
        }
        return LumaPlane(width: w, height: h, pixels: pixels)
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
