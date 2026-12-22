#if os(visionOS)
import RealityKit
import SwiftUI

/// Windowed stereo for a host-owned decoder/clock (browser or Atmos film).
/// Transport always stays with that host. Keep its controls in a bottom-front
/// ornament and reserve space below the picture so it cannot occlude them.
///
/// `packedStereo` plays a source that already holds both eyes as real 3D (no
/// depth model); nil is the fake-3D warp of a mono source. It is read when a
/// source attaches, so changing it needs a new source: re-attaching invalidates
/// the old one (a `SampleBufferFrameSource` drops its decoder).
///
/// `subtitles` are drawn into the picture itself (see `StereoSubtitleFrame`).
///
/// `interpolatesFrames` doubles a 24-60 fps mono source with interpolated
/// frames (`Pseudo3DStereoEngine.interpolatesFrames`), and a packed pair too
/// when `sharedFields` has fields computed ahead for it; like `packedStereo`
/// both are read when a source attaches.
///
/// `speed` is the host clock's playback speed: the pump ticks faster with it
/// so a faster speed shows more frames a second (60 fps at 2×, 120).
///
/// `limitsAI3DPicture` holds AI 3D to 1080p60 (`Pseudo3DStereoEngine`); like
/// `packedStereo` it is read when a source attaches, so a host that changes it
/// gives a new source.
///
/// `onEngine` hands the host the engine that draws the picture (nil when the
/// view goes), so a host with a bigger screen can borrow its plane
/// (`Pseudo3DStereoEngine.lendPicture`/`reclaimPicture`) without reloading.
@available(visionOS 26.0, *)
public struct RAVEExternalStereoVideoView: View {
    private let source: any PumpFrameSource
    private let settings: Pseudo3DSettings
    private let chromeOpen: Bool
    private let chromeTakesInput: Bool
    private let onUnavailable: (Pseudo3DFailure?) -> Void
    private let onToggleChrome: () -> Void
    private let packedStereo: PackedStereoLayout?
    private let squareCorners: Bool
    private let subtitles: StereoSubtitleFrame?
    private let interpolatesFrames: Bool
    private let speed: Double
    private let sharedFields: SharedFieldProvider?
    private let limitsAI3DPicture: Bool
    private let onProcessingBuffering: ((Bool) -> Void)?
    private let onPerformance: ((StereoPerformance) -> Void)?
    private let onFirstFrame: (() -> Void)?
    private let onEngine: ((Pseudo3DStereoEngine?) -> Void)?
    @State private var engine = Pseudo3DStereoEngine()

    public init(source: any PumpFrameSource, settings: Pseudo3DSettings = .default,
                chromeOpen: Bool = false, chromeTakesInput: Bool = false,
                packedStereo: PackedStereoLayout? = nil,
                squareCorners: Bool = false,
                subtitles: StereoSubtitleFrame? = nil,
                interpolatesFrames: Bool = false,
                speed: Double = 1,
                sharedFields: SharedFieldProvider? = nil,
                limitsAI3DPicture: Bool = false,
                onUnavailable: @escaping (Pseudo3DFailure?) -> Void,
                onToggleChrome: @escaping () -> Void = {},
                onPerformance: ((StereoPerformance) -> Void)? = nil,
                onProcessingBuffering: ((Bool) -> Void)? = nil,
                onFirstFrame: (() -> Void)? = nil,
                onEngine: ((Pseudo3DStereoEngine?) -> Void)? = nil) {
        self.onEngine = onEngine
        self.onFirstFrame = onFirstFrame
        self.onProcessingBuffering = onProcessingBuffering
        self.onPerformance = onPerformance
        self.packedStereo = packedStereo
        self.squareCorners = squareCorners
        self.subtitles = subtitles
        self.interpolatesFrames = interpolatesFrames
        self.speed = speed
        self.sharedFields = sharedFields
        self.limitsAI3DPicture = limitsAI3DPicture
        self.source = source
        self.settings = settings
        self.chromeOpen = chromeOpen
        self.chromeTakesInput = chromeTakesInput
        self.onUnavailable = onUnavailable
        self.onToggleChrome = onToggleChrome
    }

    public var body: some View {
        GeometryReader3D { geometry in
            RealityView { content in
                engine.configure(adjustments: .neutral, settings: settings, isFlipped: false)
                engine.setChromeOpen(chromeOpen, takesInput: chromeTakesInput)
                engine.setSquareCorners(squareCorners)
                engine.onPlaybackError = { [engine] in onUnavailable(engine.failure) }
                engine.onPerformance = onPerformance
                engine.onProcessingBufferingChanged = onProcessingBuffering
                // The pump has processed a frame: the picture is on its way to the screen.
                engine.onFrameSignal = { _ in onFirstFrame?() }
                engine.setSubtitles(subtitles)
                content.add(engine.makeVideoEntity())
                engine.observeVideoSize(content: content)
                engine.interpolatesFrames = interpolatesFrames
                engine.sharedFields = sharedFields
                engine.limitsAI3DPicture = limitsAI3DPicture
                engine.setRate(Float(speed))
                engine.attach(frameSource: source, packedStereo: packedStereo)
                onEngine?(engine)
            } update: { content in
                engine.updateViewBounds(content.convert(geometry.frame(in: .local), from: .local, to: .scene))
            }
            .frame(depth: 0, alignment: .front)
            .gesture(SpatialTapGesture().targetedToAnyEntity().onEnded { _ in onToggleChrome() })
        }
        // See RAVEVideoPlane.viewRecess.
        .offset(z: RAVEVideoPlane.viewRecess)
        .onChange(of: ObjectIdentifier(source)) { _, _ in
            engine.interpolatesFrames = interpolatesFrames
            engine.sharedFields = sharedFields
            engine.limitsAI3DPicture = limitsAI3DPicture
            engine.attach(frameSource: source, packedStereo: packedStereo)
        }
        .onChange(of: settings) { _, value in
            engine.configure(adjustments: .neutral, settings: value, isFlipped: false)
        }
        // Swap Eyes on a disc's 3D: the next frame is cropped the new way.
        .onChange(of: packedStereo) { _, value in
            if let value { engine.setPackedStereo(value) }
        }
        .onChange(of: chromeOpen) { _, value in engine.setChromeOpen(value, takesInput: chromeTakesInput) }
        .onChange(of: chromeTakesInput) { _, value in engine.setChromeOpen(chromeOpen, takesInput: value) }
        .onChange(of: speed) { _, value in engine.setRate(Float(value)) }
        .onChange(of: squareCorners) { _, value in engine.setSquareCorners(value) }
        .onChange(of: subtitles) { _, value in engine.setSubtitles(value) }
        .onDisappear {
            onEngine?(nil)
            engine.cleanup()
        }
    }
}
#endif
