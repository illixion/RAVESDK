/*
 RAVEMedia - Pseudo3DStereoEngine.

 Real-time "fake 3D" video in an ordinary Shared-Space window — no immersive
 space, no MV-HEVC pre-compute. Architecture:

   AVPlayer (audio + master clock + transport + scrubbing + A-B loop)
        |  decoded mono frames via AVPlayerItemVideoOutput
        v
   StereoPump (dedicated background queue): warp the mono frame into LEFT +
        |  RIGHT eye buffers using Core ML depth
        v
   tagged CMReadySampleBuffer (.leftEye / .rightEye)
        v
   AVSampleBufferVideoRenderer -> VideoPlayerComponent(.stereo) in a RealityView

 The renderer's synchronizer free-runs at rate 1; each warped frame is tagged
 with the host time AVPlayer's clock has it due, relative to that start, so
 AVPlayer stays the only clock governing audio/pause/seek and the sample-buffer
 renderer is purely a stereoscopic presentation surface. The pump takes frames
 a little ahead of the playhead to have them ready by then, and reads pauses,
 seeks and speed changes off the clock itself, so none of the transport calls
 here need to tell it. The eye pool is bounded (allocation threshold) and the
 pump is rate-capped so it can never flood the compositor.

 **What is deliberately not here.** The SwiftUI view stays in the app: it is
 where window-chrome constants, gesture wiring and per-app models live, and
 none of that generalises. So does the binding of transport commands to an
 app's own playback model — this exposes `play`/`pause`/`seek`/`setMuted` and
 publishes `RAVEPlaybackState`, and the app decides what to wire them to.

 visionOS 26 APIs: CMReadySampleBuffer / CMTaggedDynamicBuffer / CVReadOnlyPixelBuffer.
 */

#if os(visionOS)

import AVFoundation
import CoreMedia
import Foundation
import Observation
import os
import QuartzCore
import RealityKit
import SwiftUI

/// Diagnostics for the windowed-stereo pipeline. While `useStaticTestPattern`
/// is true, the engine bypasses AVPlayer and the Metal warp entirely and feeds
/// the renderer a static stereo test pattern built exactly like Apple's
/// "Rendering stereoscopic video with RealityKit" sample (420v buffers from a
/// pool merged with `recommendedPixelBufferAttributes`, proper format
/// description, pull-model enqueue). This isolates whether the windowed-stereo
/// plumbing itself is stable on-device before re-introducing our own decode/warp.
public enum Pseudo3DDiagnostics {
    public static let useStaticTestPattern = false
}

/// What the engine publishes about playback, for an app to mirror into whatever
/// model drives its transport UI.
///
/// A struct rather than the app type it replaced: the engine has no business
/// knowing about a particular app's window model, and two apps that both want
/// a scrubber want the same five numbers.
public struct RAVEPlaybackState: Equatable, Sendable {
    public let currentTime: Double
    public let duration: Double
    public let paused: Bool
    public let muted: Bool
    /// Furthest buffered position, in seconds.
    public let buffered: Double
    /// Waiting for data while it means to play (a stall, not a pause), so a
    /// host can tell a stream that can't keep up.
    public let waiting: Bool

    public init(currentTime: Double, duration: Double, paused: Bool, muted: Bool, buffered: Double,
                waiting: Bool = false) {
        self.currentTime = currentTime
        self.duration = duration
        self.paused = paused
        self.muted = muted
        self.buffered = buffered
        self.waiting = waiting
    }
}

/// Colour adjustments folded into the warp shader, so the stereo path keeps the
/// same look as the flat player. Only the three the shader consumes — an app's
/// wider adjustment model (opacity, sharpen, auto-enhance) is applied elsewhere
/// and has no meaning here.
public struct RAVEColorAdjustments: Equatable, Sendable {
    public var brightness: Double
    public var contrast: Double
    public var saturation: Double

    public init(brightness: Double = 0, contrast: Double = 1, saturation: Double = 1) {
        self.brightness = brightness
        self.contrast = contrast
        self.saturation = saturation
    }

    public static let neutral = RAVEColorAdjustments()
}

/// What the engine is doing before the first 3D frame shows, for a host's
/// loading indicator. Nil once the picture is up.
public enum Pseudo3DPreparation: Equatable, Sendable {
    /// The depth model is loading (and on its first use, compiling). Core ML
    /// reports no progress, so `progress` follows the time the last load took
    /// on this device; it stops short of 1 until the load returns.
    case loadingModel(progress: Double)
    /// Working out depth for the first frames; `progress` is how much of what
    /// playback waits for is ready.
    case preparingPicture(progress: Double)

    public var progress: Double {
        switch self {
        case .loadingModel(let progress), .preparingPicture(let progress): return progress
        }
    }
}

/// Why the stereo engine gave up, where the host has something to tell the
/// viewer beyond "it failed".
public enum Pseudo3DFailure: Sendable, Equatable {
    /// Dolby Vision profile 5: only the system's renderer shows it right (it
    /// applies the RPU, which nothing here does), so it plays in 2D unless a
    /// server converts it to HDR10 first.
    case needsSystemRenderer
}

// MARK: - Engine (main-actor: SwiftUI + transport only)

@MainActor
// Vergence's stereo pump and the spatial audio experience need visionOS 26.
@available(visionOS 26.0, *)
@Observable
public final class Pseudo3DStereoEngine {
    // Presentation
    public let videoRenderer = AVSampleBufferVideoRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private var didStartSynchronizer = false

    // Source / clock
    public var onAnalysisPlayerChanged: ((AVPlayer?) -> Void)?
    private var analysisBuffering = false
    public var onProcessingBufferingChanged: ((Bool) -> Void)?
    private var depthBuffering = false
    /// The real-time model is loading off the main actor; the player waits.
    private var modelLoading = false
    private var isAnalysisHeld: Bool { analysisBuffering || depthBuffering || modelLoading }
    @ObservationIgnored private var loggedHold = false
    /// See `Pseudo3DPreparation`. Observable, for the host's loading card.
    public private(set) var preparation: Pseudo3DPreparation?
    /// Bumped per load and teardown, so a model load that finishes after the
    /// video changed starts nothing.
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var modelProgressTask: Task<Void, Never>?
    /// The first 3D frame was shown for this load; later holds keep the last
    /// frame on screen and need no loading card.
    @ObservationIgnored private var hasShownPicture = false
    public func setAnalysisBuffering(_ held: Bool) {
        analysisBuffering = held
        applyAnalysisHold()
    }
    private func setDepthBuffering(_ held: Bool) {
        guard depthBuffering != held else { return }
        depthBuffering = held
        onProcessingBufferingChanged?(held)
        applyAnalysisHold()
        updatePreparation()
    }

    /// The loading card's state, from the model load, the pump's hold and
    /// whether a frame has come yet.
    private func updatePreparation(pictureProgress: Double? = nil) {
        guard !hasShownPicture, loadedURL != nil else {
            preparation = nil
            return
        }
        if modelLoading { return } // the progress task owns it
        if knownVideoSize != nil, !depthBuffering {
            hasShownPicture = true
            preparation = nil
            return
        }
        let current = preparation.flatMap { if case .preparingPicture(let p) = $0 { p } else { nil } } ?? 0
        preparation = .preparingPicture(progress: pictureProgress ?? current)
    }

    /// Seconds the last real-time model load took here, per model; what the
    /// load bar paces itself by. A first load (compiling) has no history.
    private static let modelLoadHistoryKey = "RAVEMedia.realtimeDepthModelLoadSeconds"
    private static func expectedModelLoadSeconds(_ model: String?) -> Double {
        let history = UserDefaults.standard.dictionary(forKey: modelLoadHistoryKey) as? [String: Double]
        return model.flatMap { history?[$0] } ?? 3
    }
    private static func recordModelLoad(_ model: String?, seconds: Double) {
        guard let model else { return }
        var history = UserDefaults.standard.dictionary(forKey: modelLoadHistoryKey) as? [String: Double] ?? [:]
        history[model] = seconds
        UserDefaults.standard.set(history, forKey: modelLoadHistoryKey)
    }
    private func applyAnalysisHold() {
        let held = isAnalysisHeld
        if held != loggedHold {
            loggedHold = held
            RAVEMediaLog.pipeline.info("Pseudo-3D hold \(held ? "on" : "off", privacy: .public) (analysis \(self.analysisBuffering, privacy: .public), depth \(self.depthBuffering, privacy: .public), model \(self.modelLoading, privacy: .public)), intends to play \(self.intendsToPlay, privacy: .public)")
        }
        if held { player?.pause() }
        else if intendsToPlay, isRoomActive { player?.play() }
        reportPlaybackState()
    }
    private var player: AVPlayer?
    /// What the window's display should run at while Smooth Motion doubles
    /// the picture: twice the video's standard rate (48 fps on a 96 Hz
    /// display, not unevenly on 90), with the video's format. Nil while the
    /// picture is the source's own frames; the host then leaves the display
    /// to the system. A host states it with `.raveDisplayCriteria(_:)`.
    public private(set) var displayCriteria: AVDisplayCriteria?
    @ObservationIgnored private var displayCriteriaTask: Task<Void, Never>?
    /// The decoded frames' format (colour tags and HDR static metadata),
    /// from the pump. An HLS item describes no format for its tracks, and
    /// criteria stated with a plain one say nothing of HDR, which is what
    /// makes visionOS dim an HDR picture once it plays.
    @ObservationIgnored private var frameFormat: CMVideoFormatDescription?
    /// The criteria in force were built without a format of the track's or
    /// the frames' own, so they are worth restating once the frames say.
    @ObservationIgnored private var criteriaLackFormat = false
    /// The pump's source doubles the frames (Smooth Motion): a host's
    /// readout says "24 → 48 fps".
    public private(set) var showsDoubledFrames = false
    private var spatialAudioSceneIdentifier: String?
    private var playerItem: AVPlayerItem? {
        didSet { playerItem?.preferredMaximumResolution = appliedMaximumResolution }
    }
    /// The largest picture an adaptive (HLS) source may choose; zero leaves
    /// it to the player. A host lowers it when the conversion can't keep up.
    public var preferredMaximumResolution: CGSize = .zero {
        didSet {
            guard preferredMaximumResolution != oldValue, let playerItem else { return }
            playerItem.preferredMaximumResolution = appliedMaximumResolution
            for copy in looper?.loopingPlayerItems ?? [] { copy.preferredMaximumResolution = appliedMaximumResolution }
            // The player keeps what it has buffered (up to a minute or more)
            // at the old size; a seek to the playhead drops it, and the new
            // cap shows within about a second (measured on Apple's HLS sample).
            if Self.isLower(preferredMaximumResolution, than: oldValue) { seek(to: currentTime) }
        }
    }
    /// Holds AI 3D to `AI3DLimits` (1080p60): the picture is decoded no
    /// bigger, an adaptive stream is asked for no rendition above it, the pump
    /// draws at most 60 frames a second and Smooth Motion doubles nothing that
    /// would pass it. A packed stereo pair is not AI 3D and is left alone, as
    /// is 2D playback elsewhere. Off unless the host turns it on.
    @ObservationIgnored public var limitsAI3DPicture = false {
        didSet {
            guard oldValue != limitsAI3DPicture, packedLayout == nil else { return }
            pump?.setFrameInterval(pumpFrameInterval)
            // A player of our own is rebuilt, since its frame output is fixed.
            // A host's source is read when it attaches.
            reloadDepthPipeline()
        }
    }
    /// Whether the limit applies to what is loaded now.
    private var isLimited: Bool { limitsAI3DPicture && packedLayout == nil }
    /// What `preferredMaximumResolution` and the limit leave an adaptive source.
    private var appliedMaximumResolution: CGSize {
        guard isLimited else { return preferredMaximumResolution }
        let side = CGFloat(AI3DLimits.maximumSquareSide)
        guard preferredMaximumResolution != .zero else { return CGSize(width: side, height: side) }
        return CGSize(width: min(preferredMaximumResolution.width, side),
                      height: min(preferredMaximumResolution.height, side))
    }

    /// Whether `cap` allows less than `previous` (zero is no cap).
    nonisolated static func isLower(_ cap: CGSize, than previous: CGSize) -> Bool {
        guard cap != .zero else { return false }
        return previous == .zero || cap.width < previous.width || cap.height < previous.height
    }
    private var videoOutput: AVPlayerItemVideoOutput?
    private var loadedURL: URL?
    /// Headers for the loaded source — see `load(url:roomActive:…)`.
    private var httpHeaderFields: [String: String] = [:]
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    /// A looping file plays through `AVPlayerLooper`: copies of the item
    /// queued back to back, so each pass starts on a fresh item with no seek
    /// and no gap, however short the clip. Seeking back from the end left
    /// visionOS 27's player waiting for good on a server's file about one
    /// loop in four (Hypnos, 2026-11-16), and paused the picture at every
    /// seam. Each copy has its own frame output and source, attached before
    /// it plays; `loopSource` follows the one playing, under the pump and
    /// interpolator. HLS seeks back instead (the equalizer's stream path
    /// follows one item).
    @ObservationIgnored private var looper: AVPlayerLooper?
    @ObservationIgnored private var loopCopySources: [ObjectIdentifier: AVPlayerFrameSource] = [:]
    @ObservationIgnored private var loopObservations: [NSKeyValueObservation] = []
    @ObservationIgnored private var loopSource: LoopCopyFrameSource?
    /// A seek asked for before the looper queued its first copy (the
    /// resume position of an engage): applied once that copy is current.
    @ObservationIgnored private var pendingLoopSeek: Double?
    private var timeControlObservation: NSKeyValueObservation?
    /// Set by `play()`, cleared by `pause()`. visionOS pauses a player out
    /// from under its owner about a second after a window opens or a
    /// `pushWindow` transition settles, with no scenePhase or room change to
    /// react to, so the video sits on its first frame until the viewer
    /// presses pause and play. A pause while this is set and the room is
    /// active is that involuntary one, and is undone. Same fix as Hypnos's
    /// flat `NativeMetalVideoPlayerView`, which already had it; this engine
    /// didn't, so turning on auto-3D brought the frozen first frame back.
    /// Slideshow hosts can recover automatically; interactive viewers respect interrupts.
    public var resumesAfterInterruptions = true
    private var intendsToPlay = false
    /// Caps the involuntary resume so a system that insists on pausing can't
    /// drive a play/pause loop. Reset whenever playback actually runs.
    private var involuntaryResumeCount = 0
    private static let maxInvoluntaryResumes = 5
    private var isRoomActive = true
    /// Playback state captured at room exit; room re-entry restores it so a
    /// manual pause survives focus/room flaps.
    private var wasPlayingBeforeRoomExit = true

    // Off-main frame pump (owns all per-frame GPU work).
    private var pump: StereoPump?
    // Diagnostic static-pattern pump (used when Pseudo3DDiagnostics.useStaticTestPattern).
    private var testPump: StereoTestPatternPump?

    // RealityView video entity + fit-to-window state. VideoPlayerComponent's
    // screen defaults to ~2× our window (Apple's sample scales it to fit), so we
    // scale the entity to the RealityView's bounds.
    @ObservationIgnored public private(set) var videoEntity: Entity?
    @ObservationIgnored private var lastViewBounds: BoundingBox?
    @ObservationIgnored private var sizeSubscription: EventSubscription?
    @ObservationIgnored private var refitBurstTask: Task<Void, Never>?
    /// Decoded video dimensions from the pump's first frame — drives the
    /// content-aware fit (the component's screen mesh doesn't reflect them).
    @ObservationIgnored private var knownVideoSize: CGSize?
    @ObservationIgnored private var tapTargetInstalled = false
    /// Square the picture's corners. The component's screen mesh has rounded
    /// corners and no API to change them, but the window clips the plane
    /// square at its edges; so the plane overscans its view a little, enough
    /// for the edge to cut the rounding off (see `squareCornerOverscan`).
    @ObservationIgnored private var squareCorners = false
    /// See `RAVEVideoPlane.squareCornerOverscan`.
    static var squareCornerOverscan: Float { RAVEVideoPlane.squareCornerOverscan }
    /// While true, fade the video so an open menu/popover shows through it.
    @ObservationIgnored private var chromeOpen = false
    /// The open chrome is one the picture's tap target doesn't steal the gaze
    /// from (a popover), so a tap on the picture still lands and can close it.
    @ObservationIgnored private var chromeTakesInput = false
    /// Video opacity while a menu/popover is open (low = chrome clearly visible).
    @ObservationIgnored private let chromeDimOpacity: Float = 0.12
    /// How far the picture has gone into its menu state: 0 = normal, 1 =
    /// dimmed and flat. Eased rather than switched — a bright picture cutting
    /// to near-transparent and back is a flash, and a viewer opening and
    /// closing menus could make it strobe.
    @ObservationIgnored private var chromeBlend: Float = 0
    @ObservationIgnored private var chromeFadeTask: Task<Void, Never>?
    @ObservationIgnored private var lastChromeTransition: CFTimeInterval = 0
    @ObservationIgnored private var chromeFadeDuration = Pseudo3DStereoEngine.chromeFadeBaseDuration
    /// A full fade. Transitions under `chromeFadeRepeatWindow` apart double it,
    /// up to `chromeFadeMaxDuration`, so repeated toggling slows to well under
    /// three flashes a second (WCAG 2.3.1) however fast it comes.
    static let chromeFadeBaseDuration = 0.3
    static let chromeFadeMaxDuration = 2.0
    static let chromeFadeRepeatWindow = 1.0
    /// How long a menu may hold the picture's input off before a tap on the
    /// picture works again.
    static var chromeInputGrace: Double { 15 }
    /// See `RAVEVideoPlane.planeDepthTrim`.
    static var planeDepthTrim: Float { RAVEVideoPlane.planeDepthTrim }
    /// Caller-driven opacity (slideshow crossfades), multiplied with the chrome
    /// dim. SwiftUI's `.opacity` doesn't reach RealityKit content on visionOS.
    @ObservationIgnored private var contentOpacity: Float = 1

    // Config
    private var adjustments = RAVEColorAdjustments.neutral
    private var settings = Pseudo3DSettings.default
    private var isFlipped = false
    /// Where depth comes from: realtime inference (~30Hz, held for in-between
    /// frames at 60fps video) or a pre-processed cache entry (exact PTS sync).
    /// Changing it reloads the pump.
    private var depthMode: Pseudo3DDepthMode = .realtime
    /// Set when the video already carries both eyes (side by side, over/under):
    /// the pump crops each eye out instead of warping, and no depth model or
    /// cache is involved. Part of what is loaded, like the URL.
    public private(set) var packedLayout: PackedStereoLayout?
    /// Physical width of the fitted video plane in meters (videoAspect × entity
    /// scale, tracked by fitVideo). Drives plane-size disparity normalization —
    /// see makePumpConfig.
    @ObservationIgnored private var planeWidthMeters: Float?

    /// What the host wants drawn into the picture; kept so a rebuilt pump
    /// and a new eye size get it again. See `setSubtitles`.
    @ObservationIgnored private var subtitleFrame: StereoSubtitleFrame?
    @ObservationIgnored private var subtitleGeneration = 0

    // A-B loop
    private var loopA: Double?
    private var loopB: Double?

    /// Initial mute state applied to a freshly loaded player.
    @ObservationIgnored public var startMuted = true
    /// Volume (0…1) a newly made player starts at; `setVolume` changes it live.
    @ObservationIgnored public var startVolume: Float = 1
    /// Playback speed a newly made player plays at; `setRate` changes it live.
    @ObservationIgnored public var startRate: Float = 1
    /// Restart at the top when playback reaches the end. Turned off while a
    /// looper plays, the copy playing now is the last.
    @ObservationIgnored public var loops = true {
        didSet { if !loops { looper?.disableLooping() } }
    }
    /// Put an interpolated frame between each two of a 24-60 fps mono source
    /// (Vergence's `InterpolatingFrameSource` with its GPU interpolator,
    /// `FlowMidFrameInterpolator`), before depth and warp, so both
    /// eyes come from the same picture. Read when a pipeline starts, so set it
    /// before `load`/`attach` and reload to apply a change. Packed stereo
    /// passes through unless `sharedFields` has fields for it: interpolated
    /// one eye at a time, its eyes would disagree.
    @ObservationIgnored public var interpolatesFrames = false
    /// The fastest source the frame source in use doubles (Smooth Motion),
    /// nil when it doesn't interpolate.
    @ObservationIgnored private var doublingLimit: Double?
    /// The picture is a 50-60 fps source being doubled to 100-120, so the
    /// pump ticks at 120 (`pumpFrameInterval`); known once its rate is.
    @ObservationIgnored private var doublesFastSource = false
    /// Fields computed ahead for a packed pair (an analysis track from
    /// `vergence analyze`): with them and `interpolatesFrames`, a packed pair
    /// left eye first is interpolated by Vergence's `SharedFieldInterpolator`,
    /// both eyes from the left eye's one motion field. For a 2D source (AI
    /// 3D), a 2D track's fields (an analysis coordinator's `smooth-motion-2d`)
    /// make the in-between frames they cover, before depth and warp. Read with
    /// `interpolatesFrames`.
    @ObservationIgnored public var sharedFields: SharedFieldProvider?
    /// A 2D source's AI 3D depth made ahead by an analysis worker (the
    /// `ai-3d-depth` workload: the offline pipeline with a larger model). With
    /// it, real-time depth warps the track's map for every frame it holds and
    /// runs the device's model only for the rest. Read when a pipeline starts.
    @ObservationIgnored public var depthTrack: AnalysisDepthTrack?
    /// AI HDR for an SDR source (AI 3D or live 3D): a worker's gain grids
    /// (the `ai-hdr` workload). The pump warps in SDR, then makes each eye
    /// BT.2020 PQ with the frame's grid, ramped in and capped. Takes effect
    /// on the running pump at once.
    @ObservationIgnored public var gainGrids: GainGridPlayback? {
        didSet { pump?.gainGrids = gainGrids }
    }

    // Callbacks
    @ObservationIgnored public var onVideoSizeKnown: ((CGSize) -> Void)?
    @ObservationIgnored public var onPlaybackError: (() -> Void)?
    /// Whether the app's EQ (`RAVEMediaPolicy.audioEQ`) reached the item just opened: not for HLS.
    @ObservationIgnored public var onAudioEQResult: (@MainActor (EQAttachResult) -> Void)?
    /// Why the last `onPlaybackError` came, when there is more to say than
    /// "it failed": read it in the callback. Reset per load.
    @ObservationIgnored public private(set) var failure: Pseudo3DFailure?
    /// Every couple of seconds of playback: whether the conversion keeps up
    /// with the source (`StereoPerformance.isOverloaded`). Main actor.
    @ObservationIgnored public var onPerformance: ((StereoPerformance) -> Void)?
    /// What the source frames are (transfer function, Dolby Vision RPU),
    /// when playback starts and whenever it changes. Main actor. Both eyes
    /// keep the transfer; an RPU is never applied, so Dolby Vision shows as
    /// its base layer.
    @ObservationIgnored public var onFrameSignal: ((FrameColorSignal) -> Void)?
    @ObservationIgnored public var onDurationKnown: ((Double) -> Void)?
    /// One-shot latch for `onDurationKnown` (duration is polled from the
    /// periodic time observer, which fires ~30×/s). Reset per loaded item.
    @ObservationIgnored private var didReportDuration = false
    /// Publishes transport state on every periodic time observation. The app
    /// binds this to whatever model drives its scrubber; the engine has no
    /// opinion about what that model is.
    @ObservationIgnored public var onPlaybackUpdate: ((RAVEPlaybackState) -> Void)?

    public init() {
        RAVEMediaLog.routeVergenceLogs()
        synchronizer.addRenderer(videoRenderer)
        strengthObserver = NotificationCenter.default.addObserver(
            forName: Self.strengthScaleDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pump?.updateConfig(self.makePumpConfig())
            }
        }
    }

    /// Debug: a multiplier on the fake-3D strength for every engine, applied
    /// live, for finding by eye how much separation reads right. 1 is the
    /// shipped strength.
    public static var strengthScale: Float = 1 {
        didSet { NotificationCenter.default.post(name: strengthScaleDidChange, object: nil) }
    }
    static let strengthScaleDidChange = Notification.Name("RAVEStereoStrengthScaleDidChange")
    /// Debug: what the most recently configured engine warps with, for the
    /// host's depth readout beside `StereoDepthMetrics`.
    public private(set) static var lastConfigured: (planeWidthMeters: Float?, depthStrength: Float, convergence: Float)?
    @ObservationIgnored private var strengthObserver: NSObjectProtocol?

    // MARK: Entity

    public func makeVideoEntity() -> Entity {
        let entity = Entity()
        var component = VideoPlayerComponent(videoRenderer: videoRenderer)
        component.desiredViewingMode = VideoPlaybackController.ViewingMode.stereo
        component.isPassthroughTintingEnabled = false
        entity.components.set(component)
        videoEntity = entity
        // Sync the fade state now the entity exists — setChromeOpen may have
        // fired (with the initial chromeOpen) before this, when videoEntity was
        // still nil. Applied here (once, at creation) rather than in refitVideo,
        // which runs on every layout/ornament change and wrongly re-tied the
        // opacity to ornament visibility.
        applyChromeOpacity()
        return entity
    }

    // MARK: Lending the picture

    /// The plane is shown elsewhere, such as an immersive space's big screen,
    /// which places, sizes and fades it itself: the window's fit, chrome fade
    /// and tap target leave it alone until it comes back. The renderer is
    /// fed throughout, so the picture moves without a reload (making a second
    /// component on a renderer while it enqueues crashes).
    public private(set) var pictureLent = false
    @ObservationIgnored private weak var pictureHome: Entity?

    /// Takes the plane out of its view for a host to show. Nil before the
    /// plane exists.
    public func lendPicture() -> Entity? {
        guard let entity = videoEntity else { return nil }
        if !pictureLent {
            pictureHome = entity.parent
            pictureLent = true
            entity.removeFromParent()
        }
        return entity
    }

    /// The host's plane width in metres, which AI 3D's strength follows as it
    /// does a window's (a big screen needs less disparity for the same depth).
    public func noteLentPlaneWidth(_ meters: Float) {
        guard pictureLent, meters.isFinite, meters > 0, abs((planeWidthMeters ?? 0) - meters) > 0.01 else { return }
        planeWidthMeters = meters
        pump?.updateConfig(makePumpConfig())
    }

    // MARK: Motion parallax

    /// The farthest a viewer offset is drawn, in half eye spacings: at 1.5 the
    /// eye farther from the middle is drawn 2.5 eye-shifts out, and the strip
    /// of background a near outline uncovers is 2.5 times as wide in it. The
    /// picture's sides are cropped for this much while parallax is on.
    public static let viewerOffsetReach: Float = 1.5

    /// Motion parallax for AI 3D: where the wearer's head is, sideways, from
    /// where the picture is made for, in half eye spacings (+ = to the
    /// picture's right, as the wearer sees it). Content behind the glass then
    /// follows the head, as a scene behind a window does; without it the whole
    /// scene turns with the wearer. Only a host that knows the head's place
    /// can send it, which on visionOS means an immersive space: a window is
    /// never told where the wearer is. nil turns parallax off (and gives back
    /// the part of the picture's sides it had cropped). Values are limited to
    /// `viewerOffsetReach`; send them as often as the head moves, small
    /// changes are dropped here.
    public func setViewerOffset(_ offset: Float?) {
        guard let offset, offset.isFinite else {
            guard viewerOffset != nil else { return }
            viewerOffset = nil
            pump?.updateConfig(makePumpConfig())
            return
        }
        let limited = min(max(offset, -Self.viewerOffsetReach), Self.viewerOffsetReach)
        // A hundredth of a half eye spacing is 0.3 mm of head movement.
        if let viewerOffset, abs(viewerOffset - limited) < 0.01 { return }
        viewerOffset = limited
        pump?.updateConfig(makePumpConfig())
    }

    @ObservationIgnored private var viewerOffset: Float?

    /// The picture's aspect as shown (each eye's), once the pump knows it.
    public var pictureAspect: Float? {
        guard let size = knownVideoSize, size.width > 0, size.height > 0 else { return nil }
        return Float(size.width / size.height)
    }

    /// Puts the plane back in its view and fits it there again.
    public func reclaimPicture() {
        // A window can't be told where the wearer is, so parallax ends with the loan.
        setViewerOffset(nil)
        guard pictureLent, let entity = videoEntity else { pictureLent = false; return }
        pictureLent = false
        entity.removeFromParent()
        pictureHome?.addChild(entity)
        entity.components.remove(CollisionComponent.self)
        tapTargetInstalled = false
        applyChromeOpacity()
        if let bounds = lastViewBounds {
            // Forget the host's scale: the fit only applies a changed one.
            entity.transform = Transform()
            fitVideo(toViewBounds: bounds)
        }
        installTapTarget()
    }

    /// Subscribe to the video screen-size event so we re-fit once the plane has
    /// real dimensions (its visualBounds is empty until then). Call from the
    /// RealityView make closure where `content` is available.
    public func observeVideoSize(content: RealityViewContent) {
        guard let entity = videoEntity else { return }
        sizeSubscription = content.subscribe(
            to: VideoPlayerEvents.VideoSizeDidChange.self, on: entity
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refitVideo() }
        }
    }

    /// Store the latest RealityView bounds (scene space) and fit to them.
    /// See `squareCorners`. Refits at once.
    public func setSquareCorners(_ square: Bool) {
        guard square != squareCorners else { return }
        squareCorners = square
        refitVideo()
    }

    public func updateViewBounds(_ bounds: BoundingBox) {
        lastViewBounds = bounds
        refitVideo()
    }

    private func refitVideo() {
        guard !pictureLent, let bounds = lastViewBounds else { return }
        fitVideo(toViewBounds: bounds)
        installTapTarget()
    }

    /// Re-fit once the real video size is known (from the pump's first decoded
    /// frame) — fitVideo then scales from the video aspect, so the first pass
    /// fixes the size. The loop afterwards waits for the screen mesh to settle
    /// at its aspect-correct dims (it reads 1×1 until frames present, with no
    /// event on the change) and then rebuilds the tap target, which would
    /// otherwise keep the placeholder square's bounds; on timeout it rebuilds
    /// anyway (a square target is a harmless superset).
    private func scheduleRefitBurst() {
        refitBurstTask?.cancel()
        refitBurstTask = Task { [weak self] in
            guard let self else { return }
            let aspect = self.knownVideoSize.map { Float($0.width / max($0.height, 1)) }
            for _ in 0..<30 {
                guard !Task.isCancelled else { return }
                self.refitVideo()
                if let entity = self.videoEntity, let aspect {
                    let ext = entity.visualBounds(relativeTo: entity).extents
                    if ext.x > 1e-4, ext.y > 1e-4, abs(ext.x / ext.y - aspect) < aspect * 0.02 {
                        break // mesh adopted the video dims
                    }
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !Task.isCancelled else { return }
            self.tapTargetInstalled = false
            self.installTapTarget()
        }
    }

    /// Give the video entity a collision shape + input target so a SpatialTapGesture
    /// can land on it (a 2D overlay can't catch gaze over a RealityView). Sized to
    /// the video plane in local space so the entity's fit-scale maps it correctly.
    private func installTapTarget() {
        guard !pictureLent, let entity = videoEntity, !tapTargetInstalled else { return }
        let local = entity.visualBounds(relativeTo: entity)
        guard local.extents.x > 0.001, local.extents.y > 0.001 else { return }
        // Flat, on the plane: a 5 cm box reached 2.5 cm in front of it.
        let box = ShapeResource.generateBox(
            width: local.extents.x, height: local.extents.y, depth: 0.001
        ).offsetBy(translation: local.center)
        entity.components.set(CollisionComponent(shapes: [box], isStatic: true))
        var target = InputTargetComponent()
        target.isEnabled = !chromeOpen || chromeTakesInput
        entity.components.set(target)
        tapTargetInstalled = true
    }

    /// Scale the video entity so its plane fits within `bounds` (preserving
    /// aspect). Converges in one or two calls because it sets an absolute scale
    /// derived from the entity's unscaled size.
    private func fitVideo(toViewBounds bounds: BoundingBox) {
        guard let entity = videoEntity else { return }

        // Center the entity on the window plane. (Depth can't be used to dodge
        // an open menu — the zero-depth slab clips any off-plane entity, and a
        // SwiftUI .offset(z:) perturbs this fit; menu occlusion is handled by
        // fading the entity via OpacityComponent instead — see setChromeOpen.)
        // `bounds` is in scene space; the entity's parent (the RealityView's
        // content) already sits at the view's centre, so a scene-space centre
        // set as the local position doubled any offset. With a subtitle band
        // under the picture the view is 40 mm above the window's centre, and
        // the plane landed 80 mm up: clipped flat at the top, a gap and its
        // own rounded corners at the bottom (device, 2026-10-07).
        RAVEVideoPlane.place(entity, in: bounds)

        let extents = entity.visualBounds(relativeTo: nil).extents
        let scale = entity.scale.x
        guard extents.x > 1e-4, extents.y > 1e-4, scale > 1e-4,
              bounds.extents.x > 1e-4, bounds.extents.y > 1e-4 else { return }
        let unscaledX = extents.x / scale
        let unscaledY = extents.y / scale
        // The component's screen mesh reads 1×1 until the first frames
        // present, then settles at (videoAspect × 1)m — with no fit trigger:
        // VideoSizeDidChange doesn't fire for renderer-backed components, so
        // any scale derived from *measured* mesh bounds is computed against
        // the stale square (observed on visionOS 26: tall videos ended up
        // undersized, wide ones cropped by ~the aspect ratio, depending on
        // which formula met the square). Derive the screen dims from the
        // pump-reported video aspect instead — (a, 1) in mesh-local meters —
        // and only fall back to measured bounds before the size is known.
        var target: Float
        if let size = knownVideoSize, size.width > 0, size.height > 0,
           let fitted = RAVEVideoPlane.fittedHeight(in: bounds, aspect: Float(size.width / size.height),
                                                     squareCorners: squareCorners) {
            target = fitted
        } else {
            target = min(bounds.extents.x / unscaledX, bounds.extents.y / unscaledY)
            if squareCorners { target *= 1 + 2 * Self.squareCornerOverscan }
        }
        // Track the plane's physical width (the mesh is videoAspect × 1 m
        // pre-scale) and re-normalize disparity when it changes meaningfully.
        // Before the |target − scale| guard: the width must be known even when
        // the scale itself doesn't need re-applying.
        if let size = knownVideoSize, size.width > 0, size.height > 0,
           target.isFinite, target > 1e-4 {
            let width = Float(size.width / size.height) * target
            if abs((planeWidthMeters ?? 0) - width) > 0.01 {
                planeWidthMeters = width
                pump?.updateConfig(makePumpConfig())
            }
        }
        // A small threshold: this is an absolute scale, so skipping a 0.019
        // change left a plane fitted to the previous window shape ~4 % too
        // large, overhanging and clipped on every side (device, 2026-10-07).
        guard target.isFinite, target > 1e-4, abs(target - scale) > 0.001 else {
            logPlacementIfChanged(bounds: bounds, entity: entity)
            return
        }
        RAVEMediaLog.pipeline.info("fitVideo: bounds \(bounds.extents.x)x\(bounds.extents.y), mesh \(unscaledX)x\(unscaledY), videoAspect \(self.knownVideoSize.map { Float($0.width / $0.height) } ?? -1), scale \(scale) → \(target)")
        entity.scale = SIMD3<Float>(repeating: target)
        logPlacementIfChanged(bounds: bounds, entity: entity)
    }

    @ObservationIgnored private var lastPlacementLog = ""

    /// Where the plane sits against the view, once per change. A plane that
    /// overhangs the view is clipped flat on that side, so this is the line
    /// to read when a picture's edges or corners look wrong.
    /// The plane's extent comes from its scale and the video's aspect, not
    /// `visualBounds`: the component's screen mesh measures 1×1 long after
    /// the video shows (see `fitVideo`).
    private func logPlacementIfChanged(bounds: BoundingBox, entity: Entity) {
        func mm(_ v: Float) -> Int { Int((v * 1000).rounded()) }
        let center = entity.position(relativeTo: nil)
        let height = entity.scale(relativeTo: nil).y
        let aspect = knownVideoSize.map { Float($0.width / max($0.height, 1)) }
        let width = aspect.map { $0 * height }
        let planeX = width.map { "\(mm(center.x - $0 / 2))…\(mm(center.x + $0 / 2))" } ?? "?"
        let line = "view y \(mm(bounds.min.y))…\(mm(bounds.max.y)) x \(mm(bounds.min.x))…\(mm(bounds.max.x)) mm, plane y \(mm(center.y - height / 2))…\(mm(center.y + height / 2)) x \(planeX) z \(mm(center.z)) mm, view z \(mm(bounds.min.z))…\(mm(bounds.max.z)) mm"
        guard line != lastPlacementLog else { return }
        lastPlacementLog = line
        RAVEMediaLog.pipeline.info("plane placement: \(line, privacy: .public)")
    }

    // MARK: Config

    public func configure(adjustments: RAVEColorAdjustments, settings: Pseudo3DSettings, isFlipped: Bool) {
        self.adjustments = adjustments
        self.settings = settings
        self.isFlipped = isFlipped
        pump?.updateConfig(makePumpConfig())
    }

    /// Subtitles drawn into both eyes at a depth in front of the picture's
    /// content (see StereoSubtitles.swift). Nil turns them off. The frame's
    /// `render` runs now and again whenever the eye size changes.
    public func setSubtitles(_ frame: StereoSubtitleFrame?) {
        guard frame != subtitleFrame else { return }
        subtitleFrame = frame
        pushSubtitles()
    }

    private func pushSubtitles() {
        guard let pump else { return }
        guard let frame = subtitleFrame, let device = VergenceMetal.shared?.device else {
            pump.setSubtitles(nil)
            return
        }
        // Before the first frame there is no eye size to render for: arm the
        // pump (a packed pair starts measuring), and draw once the size comes.
        let subtitles = knownVideoSize.map { frame.render($0) } ?? []
        subtitleGeneration += 1
        pump.setSubtitles(StereoSubtitleOverlay(
            subtitles: subtitles, hdrWhiteNits: frame.hdrWhiteNits, depthOffset: frame.depthOffset,
            generation: subtitleGeneration, device: device
        ))
    }

    /// Fade/restore the video when a menu/popover opens/closes, so the presented
    /// chrome shows through the (front-plane) video instead of being occluded.
    /// The picture also goes flat while it's open: its pop-out still read in
    /// front of the menus (device, 2026-10-07).
    ///
    /// - Parameter takesInput: the picture keeps its tap target while this
    ///   chrome is open. A menu drawn over the picture gets the gaze only
    ///   while the picture takes none (even a flat target on the plane won
    ///   the hover, device 2026-10-07); a popover keeps it either way.
    public func setChromeOpen(_ open: Bool, takesInput: Bool = false) {
        chromeTakesInput = takesInput
        if !pictureLent { videoEntity?.components[InputTargetComponent.self]?.isEnabled = !open || takesInput }
        guard open != chromeOpen else { return }
        chromeOpen = open
        // Some menus never report closing, and a tap on the picture is the
        // way out of that, so the target comes back on its own once a menu
        // has been "open" for `chromeInputGrace`.
        if open {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(Self.chromeInputGrace))
                guard let self, self.chromeOpen, !self.pictureLent,
                      CACurrentMediaTime() - self.lastChromeTransition >= Self.chromeInputGrace - 0.05 else { return }
                self.videoEntity?.components[InputTargetComponent.self]?.isEnabled = true
            }
        }
        let now = CACurrentMediaTime()
        // Engaged with a menu already open (3D picked from the More
        // popover): start flat and dimmed, the way the picture looks under
        // an open menu, rather than easing out of a 3D first frame.
        guard videoEntity != nil else {
            chromeFadeTask?.cancel()
            chromeBlend = open ? 1 : 0
            lastChromeTransition = now
            return
        }
        chromeFadeDuration = now - lastChromeTransition < Self.chromeFadeRepeatWindow
            ? min(chromeFadeDuration * 2, Self.chromeFadeMaxDuration)
            : Self.chromeFadeBaseDuration
        lastChromeTransition = now
        startChromeFade()
    }

    /// Eases `chromeBlend` toward the chrome state from wherever it is, so a
    /// reversal mid-fade turns around rather than jumping.
    private func startChromeFade() {
        chromeFadeTask?.cancel()
        let start = chromeBlend
        let target: Float = chromeOpen ? 1 : 0
        let duration = chromeFadeDuration * Double(abs(target - start))
        chromeFadeTask = Task { @MainActor [weak self] in
            let began = CACurrentMediaTime()
            while !Task.isCancelled, let self {
                let progress = duration > 0 ? Float(min(1, (CACurrentMediaTime() - began) / duration)) : 1
                let eased = progress * progress * (3 - 2 * progress)
                self.chromeBlend = start + (target - start) * eased
                self.applyChromeOpacity()
                self.pump?.updateConfig(self.makePumpConfig())
                if progress >= 1 { return }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    /// Caller-driven plane opacity (slideshow crossfade). Composes with the
    /// chrome dim rather than replacing it.
    public func setContentOpacity(_ opacity: Double) {
        let clamped = Float(max(0, min(1, opacity)))
        guard abs(contentOpacity - clamped) > 0.001 else { return }
        contentOpacity = clamped
        applyChromeOpacity()
    }

    /// A Dolby Vision profile 5 picture, which only the system's renderer
    /// shows right: back to the flat player, saying why.
    private func unshowablePictureForwarder() -> @Sendable () -> Void {
        { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.failure = .needsSystemRenderer
                self.onPlaybackError?()
            }
        }
    }

    private func performanceForwarder() -> @Sendable (StereoPerformance) -> Void {
        { [weak self] sample in
            Task { @MainActor in self?.onPerformance?(sample) }
        }
    }

    /// Reflect `chromeOpen` on the entity. Called from setChromeOpen AND after
    /// the entity is (re)fit, so the state is consistent even when the entity is
    /// created after the first setChromeOpen (which otherwise left it desynced —
    /// the first menu wouldn't fade, later ones would).
    private func applyChromeOpacity() {
        // A lent plane's host says how it shows (a window's menu doesn't cover it).
        guard !pictureLent else { return }
        let opacity = contentOpacity * (1 - chromeBlend * (1 - chromeDimOpacity))
        videoEntity?.components.set(OpacityComponent(opacity: opacity))
    }

    /// Plane width (meters) above which `depthStrength` is attenuated. The warp
    /// bakes disparity as a fraction of frame width, so the physical separation
    /// it demands of the eyes grows with the window — a Medium that fuses fine
    /// on a small window exceeds the ~1° vergence comfort zone on a large one.
    /// Attenuation-ONLY (min(1, ref/width)): a preset means at most its UV value,
    /// capped to a constant physical disparity once the plane exceeds the
    /// reference. Never amplify on small windows — an earlier symmetric version
    /// scaled small-window strength up into the 0.04 ceiling, which collapsed
    /// Medium and Strong into the same (excessive) disparity and re-amplified
    /// silhouette stairstepping.
    private static let referencePlaneWidthMeters: Float = 1.0

    private func makePumpConfig() -> StereoPump.Config {
        // Fixed at the (Subtle) default — persisted settings may carry a legacy
        // user-tuned strength, which is deliberately ignored (values above the
        // default don't fuse comfortably; see Pseudo3DSettings.depthStrength).
        var strength = Float(Pseudo3DSettings.default.depthStrength)
        if let planeWidth = planeWidthMeters, planeWidth > 0.05 {
            strength *= min(1, Self.referencePlaneWidthMeters / planeWidth)
        }
        // The user's Depth setting, within the range the slider offers.
        let range = Pseudo3DSettings.depthAmountRange
        strength *= Float(min(max(settings.depthAmount, range.lowerBound), range.upperBound))
        strength *= max(0, Self.strengthScale)
        Self.lastConfigured = (planeWidthMeters, strength, Float(settings.convergence))
        return StereoPump.Config(
            brightness: Float(adjustments.brightness),
            contrast: Float(adjustments.contrast),
            saturation: Float(adjustments.saturation),
            depthStrength: strength,
            convergence: Float(settings.convergence),
            mirror: isFlipped,
            depthScale: 1 - chromeBlend,
            viewerOffset: viewerOffset ?? 0,
            viewerReach: viewerOffset == nil ? 0 : Self.viewerOffsetReach,
            packedDepthShift: Float(settings.packedDepthShift)
        )
    }

    // MARK: Load / transport

    public var currentTime: Double { player?.currentTime().seconds ?? 0 }

    /// Switch depth mode; reloads the current video when it actually changes
    /// (the pump's depth source and tick rate are fixed at load time).
    public func setDepthMode(_ mode: Pseudo3DDepthMode) {
        guard depthMode != mode else { return }
        depthMode = mode
        reloadDepthPipeline()
    }

    /// Rebuild the pump — and with it the depth provider / cache reader — for
    /// the currently loaded video, preserving position and pause state. Used
    /// when the preferred depth model changes so a switch applies to the video
    /// being watched, not just the next one opened.
    public func reloadDepthPipeline() {
        guard let url = loadedURL else { return }
        let resumeTime = currentTime
        // While the model loads or the pump holds the player, it is paused by
        // the engine, not the user: reading that as the user's pause left a
        // picture that never started after Smooth Motion was toggled during
        // the load (device, 2026-11-02). The intent is the truth then.
        let wasPaused = isAnalysisHeld ? !intendsToPlay : player?.timeControlStatus == .paused
        let wasMuted = player?.listenerIsMuted ?? startMuted
        if let player { startVolume = player.volume }
        let savedLoopA = loopA
        let savedLoopB = loopB
        loadedURL = nil
        load(url: url, roomActive: isRoomActive, packedStereo: packedLayout)
        setLoopBounds(a: savedLoopA, b: savedLoopB)
        if resumeTime > 0 { seek(to: resumeTime) }
        if wasPaused { pause() }
        setMuted(wasMuted)
    }

    /// - Parameter httpHeaderFields: sent with every request for `url`. Needed
    ///   for a source whose server authenticates by header rather than by
    ///   something carried in the URL; without them such a source 401s and the
    ///   engine reports a playback failure indistinguishable from an
    ///   undecodable file. Retained across `reloadDepthPipeline`, which reloads
    ///   the same URL and would otherwise drop them.
    /// - Parameter packedStereo: the video is already stereo, packed this way.
    ///   It plays as real 3D, cropped per eye, and needs no depth model;
    ///   `depthMode` is ignored. Nil is the fake-3D warp of a mono video.
    public func load(url: URL, roomActive: Bool, depthMode requestedMode: Pseudo3DDepthMode? = nil, startAt: Double? = nil, startPaused: Bool = false, httpHeaderFields: [String: String]? = nil, packedStereo: PackedStereoLayout? = nil, spatialAudioSceneIdentifier: String? = nil) {
        updateSpatialAudioSceneIdentifier(spatialAudioSceneIdentifier)
        if let requestedMode { depthMode = requestedMode }
        if let httpHeaderFields { self.httpHeaderFields = httpHeaderFields }
        guard loadedURL != url || packedLayout != packedStereo else { return }
        failure = nil

        // Cached mode plays back baked depth and needs no model; resolve its
        // entry up front (a missing/deleted cache falls back to realtime). A
        // still-converting entry is accepted too — progressive playback; the
        // reader follows the growing file.
        var cacheEntry: DepthCacheStore.Entry?
        if packedStereo == nil, case .cached(let videoIdentity) = depthMode {
            cacheEntry = DepthCacheStore.entry(videoIdentity: videoIdentity)
            // A running conversion supersedes an older completed entry (e.g.
            // re-converting with a newly selected pre-process model): follow
            // the growing file so playback shows the depth just asked for.
            if DepthConversionManager.shared.isProcessing(videoIdentity: videoIdentity),
               let growing = DepthCacheStore.inProgressEntry(videoIdentity: videoIdentity) {
                cacheEntry = growing
            }
            if cacheEntry == nil {
                RAVEMediaLog.pipeline.warning("Depth cache entry missing for \(videoIdentity, privacy: .private); falling back to realtime")
            }
        }

        // Fake-3D requires real depth — there is no heuristic fallback. Without
        // a cache entry or a model (e.g. a restored window whose model was since
        // deleted), fall back to the flat player rather than warping heuristically.
        guard Pseudo3DDiagnostics.useStaticTestPattern || packedStereo != nil || cacheEntry != nil
                || CoreMLDepthProvider.hasAvailableModel(role: .realtime) else {
            Task { @MainActor in self.onPlaybackError?() }
            return
        }

        cleanupPlayer()
        loadedURL = url
        packedLayout = packedStereo
        isRoomActive = roomActive
        knownVideoSize = nil
        refitBurstTask?.cancel()

        // Diagnostic: prove the windowed-stereo plumbing in isolation, no
        // AVPlayer / decode / warp. See Pseudo3DDiagnostics.
        if Pseudo3DDiagnostics.useStaticTestPattern {
            if !didStartSynchronizer {
                didStartSynchronizer = true
                synchronizer.setRate(1, time: .zero)
            }
            onVideoSizeKnown?(CGSize(width: 1280, height: 720))
            let pump = StereoTestPatternPump(videoRenderer: videoRenderer)
            pump.start()
            testPump = pump
            return
        }

        // No Metal / no shader library means no warp at all — report the same
        // failure the caller already handles by dropping to the flat player,
        // rather than opening a player whose frames can never be presented.
        guard let warp = StereoWarpResources.shared else {
            Task { @MainActor in self.onPlaybackError?() }
            return
        }

        // The Swift overlay no longer exposes `AVURLAssetHTTPHeaderFieldsKey`
        // as a symbol — absent from every SDK's AVFoundation swiftinterface,
        // present only in the linker's export list — so the literal is the
        // documented value and the only way to reach the still-functional key.
        // `self.` is load-bearing: the parameter of the same name shadows the
        // stored one here, and it is the stored one that survives a reload.
        let asset = self.httpHeaderFields.isEmpty
            ? AVURLAsset(url: url)
            : AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": self.httpHeaderFields])
        let item = AVPlayerItem(asset: asset)
        item.applySpatialAudioPolicy(sceneIdentifier: self.spatialAudioSceneIdentifier)
        let output = Self.makeVideoOutput()

        let player: AVPlayer
        let usesLooper = loops && url.pathExtension.lowercased() != "m3u8"
        if usesLooper {
            // The looper makes its copies once the asset has loaded;
            // `prepareLoopCopies` dresses each as it appears. The template
            // never plays: its output only stands in until the first copy.
            let queue = AVQueuePlayer()
            looper = AVPlayerLooper(player: queue, templateItem: item)
            player = queue
        } else {
            item.add(output)
            player = AVPlayer(playerItem: item)
        }
        player.applySpatialAudioPolicy(for: asset, sceneIdentifier: self.spatialAudioSceneIdentifier)
        player.isMuted = startMuted
        player.volume = startVolume
        if !usesLooper {
            // The equalizer, now the item has its player: an HLS item's sound is played in its place.
            item.attachAudioEQ(player: player) { [weak self, weak item] result in
                guard let self, let item, self.player?.currentItem === item else { return }
                self.onAudioEQResult?(result)
            }
        }
        // `play()` starts at the default rate, so every resume keeps the speed.
        player.defaultRate = startRate
        player.automaticallyWaitsToMinimizeStalling = true

        self.player = player
        self.playerItem = item
        self.videoOutput = output
        onAnalysisPlayerChanged?(player)

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: usesLooper ? nil : item, queue: .main
        ) { [weak self] note in
            guard let ended = (note.object as? AVPlayerItem).map(ObjectIdentifier.init) else { return }
            MainActor.assumeIsolated {
                guard let self, self.isOwnItem(ended) else { return }
                // Non-looping (slideshow clip longer than the dwell interval):
                // park on the last frame and let the caller time the advance.
                guard self.loops else {
                    self.reportPlaybackState()
                    return
                }
                // The looper starts the next copy itself; only HLS seeks back.
                guard self.looper == nil else { return }
                self.seek(to: 0)
                if self.isRoomActive { self.play() }
            }
        }
        // Any copy of a looping item can fail mid-play.
        failureObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: usesLooper ? nil : item, queue: .main
        ) { [weak self] note in
            guard let failed = (note.object as? AVPlayerItem).map(ObjectIdentifier.init) else { return }
            MainActor.assumeIsolated {
                guard let self, self.isOwnItem(failed) else { return }
                self.onPlaybackError?()
            }
        }
        if let looper {
            loopObservations.append(looper.observe(\.loopingPlayerItems, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.prepareLoopCopies() }
            })
            // Each pass is the next copy: follow it.
            loopObservations.append(player.observe(\.currentItem, options: [.new]) { [weak self] observed, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.player === observed else { return }
                    self.followCurrentLoopCopy()
                }
            })
        }
        // Load failures (bad URL/auth/TLS/container) set item.status = .failed
        // without ever firing FailedToPlayToEndTime — observe it so the caller's
        // fallback (flat player / 2D) engages instead of a silent black plane.
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            guard observedItem.status == .failed else { return }
            let message = observedItem.error?.localizedDescription ?? "unknown error"
            Task { @MainActor [weak self] in
                guard let self, self.playerItem === observedItem else { return }
                RAVEMediaLog.pipeline.error("Pseudo-3D player item failed for \(self.loadedURL?.redactedForLogging ?? "?", privacy: .public): \(message, privacy: .public)")
                self.onPlaybackError?()
            }
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 30), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated { self?.handleTimeUpdate(time.seconds) }
        }
        // The periodic observer only fires while time advances, so it can't
        // report a pause; this also catches the involuntary one.
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observed, _ in
            let status = observed.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self, self.player === observed else { return }
                self.reportPlaybackState()
                if status == .playing {
                    self.involuntaryResumeCount = 0
                } else if status == .paused, self.intendsToPlay, self.isRoomActive, self.resumesAfterInterruptions {
                    self.resumeAfterInvoluntaryPause()
                } else if status == .paused, !self.resumesAfterInterruptions, !self.isAnalysisHeld,
                          observed.timeControlStatus == .paused {
                    // Still paused, and not by a hold: the viewer's pause (or
                    // the system's). A hold that came and went before this
                    // ran paused the player too, and has played it again by
                    // now; taking that for the viewer's pause left the next
                    // hold's end with nothing to resume (device, 2026-11-16).
                    self.intendsToPlay = false
                }
            }
        }

        // Frames are tagged relative to the renderer timeline's zero.
        let startHostTime = restartRendererTimeline()

        // Hand the pump everything it needs; it runs entirely off the main thread.
        let sizeCallback: @Sendable (CGSize) -> Void = { [weak self] size in
            Task { @MainActor in
                self?.knownVideoSize = size
                self?.onVideoSizeKnown?(size)
                self?.scheduleRefitBurst()
                self?.pushSubtitles()
                self?.updatePreparation()
            }
        }
        // Cached depth: 60fps warp of pre-computed PTS-matched depth, no ANE.
        // Realtime: also 60fps video — RealtimeDepthSource infers at ~30Hz on
        // its own queue while the pump draws, and the in-between frame reuses
        // the map before it (≤1 frame of depth age, never across a cut); a
        // frame whose map isn't ready waits, so a slow model shows fewer
        // frames, never older depth. Faster than 1× it shows no more frames a
        // second than the video has at 1×, so the inference does the same
        // work at any speed (StereoPump's frame cap).
        // An HDR picture switches the output to half float at its first frame,
        // so its eyes are drawn and handed over in 10 bits, not 8.
        let playerSource: any LookaheadFrameSource
        if looper != nil {
            let loop = LoopCopyFrameSource(AVPlayerFrameSource(output: output, item: item))
            loopSource = loop
            playerSource = loop
            // The copies may have been made already.
            followCurrentLoopCopy()
        } else {
            let source = AVPlayerFrameSource(output: output, item: item, upgradesForHDR: true)
            source.limitsPicture = isLimited
            playerSource = source
        }
        let frameSource = interpolating(playerSource, packedStereo: packedStereo)
        showsDoubledFrames = frameSource is InterpolatingFrameSource
        doublingLimit = (frameSource as? InterpolatingFrameSource)?.highestSourceFrameRate
        doublesFastSource = false
        frameFormat = nil
        updateDisplayCriteria(item: item)
        let startPump: (PumpDepthSource?) -> Void = { [weak self] depthSource in
            guard let self else { return }
            guard let pump = StereoPump(
                videoRenderer: self.videoRenderer,
                frameSource: frameSource,
                warp: warp,
                startHostTime: startHostTime,
                depthSource: depthSource,
                frameInterval: pumpFrameInterval,
                packedLayout: packedStereo,
                onVideoSizeKnown: sizeCallback
            ) else {
                Task { @MainActor in self.onPlaybackError?() }
                return
            }
            self.install(pump)
        }
        updatePreparation()
        if packedStereo != nil {
            startPump(nil)
        } else if let cacheEntry {
            startPump(CachedDepthSource(entry: cacheEntry, device: warp.device))
        } else {
            // Off the main actor: loading the model takes ~60 ms warm, but
            // seconds the first time a model is compiled or the Neural Engine
            // hasn't seen it, and the window froze for all of it. The player
            // is made and held meanwhile, so seeks and pauses still apply.
            loadRealtimeDepth(device: warp.device) { [weak self] source in
                guard let self else { return }
                guard let source = self.withDepthTrack(source, device: warp.device) else {
                    self.onPlaybackError?()
                    return
                }
                startPump(source)
            }
        }

        // Resume where the previous (2D) player left off when the caller says
        // so — engaging fake-3D mid-watch shouldn't restart the video.
        if let startAt, startAt > 1 { seek(to: startAt) }
        // startPaused: seek alone (paused player) still delivers the target
        // frame to the video output, so the pump warps and enqueues that one
        // frame — the video shows as a 3D still without a sustained decode
        // session. Also clear the room-resume intent (defaults true) so a room
        // activation doesn't auto-play the still we deliberately left paused;
        // a manual play() still works normally.
        if startPaused {
            wasPlayingBeforeRoomExit = false
        } else if isRoomActive {
            play()
        }
    }

    /// Update the scene anchor after SwiftUI has connected its owning window.
    /// Scene delegates can publish the identifier just after the first render.
    public func updateSpatialAudioSceneIdentifier(_ identifier: String?) {
        guard spatialAudioSceneIdentifier != identifier else { return }
        spatialAudioSceneIdentifier = identifier
        guard let player, let item = player.currentItem,
              let asset = item.asset as? AVURLAsset else { return }
        item.applySpatialAudioPolicy(sceneIdentifier: identifier)
        for copy in looper?.loopingPlayerItems ?? [] where copy !== item {
            copy.applySpatialAudioPolicy(sceneIdentifier: identifier)
        }
        player.applySpatialAudioPolicy(for: asset, sceneIdentifier: identifier)
    }

    /// `realtime` behind the worker's depth track when there is one (which
    /// also plays without the device's model, warping only what it holds).
    private func withDepthTrack(_ realtime: PumpDepthSource?, device: MTLDevice) -> PumpDepthSource? {
        guard let depthTrack else { return realtime }
        RAVEMediaLog.pipeline.notice("AI 3D: depth from an analysis track first, the device's model for the rest")
        return depthTrack.source(device: device, fallback: realtime)
    }

    /// Loads the real-time depth source on a background thread, then calls
    /// `completion` on the main actor, unless another load or a teardown came
    /// first. The player stays held while it runs (`modelLoading`).
    private func loadRealtimeDepth(device: MTLDevice, completion: @escaping @MainActor (PumpDepthSource?) -> Void) {
        let generation = loadGeneration
        let model = CoreMLDepthProvider.resolvedModelName(role: .realtime)
        let expected = Self.expectedModelLoadSeconds(model)
        modelLoading = true
        applyAnalysisHold()
        preparation = .loadingModel(progress: 0)
        modelProgressTask?.cancel()
        modelProgressTask = Task { @MainActor [weak self] in
            let began = CACurrentMediaTime()
            while !Task.isCancelled, let self, self.modelLoading {
                // Eases toward 0.95 over the expected time and keeps creeping
                // past it, so a slower load still moves without reaching 1.
                let ratio = (CACurrentMediaTime() - began) / max(expected, 0.1)
                self.preparation = .loadingModel(progress: 0.95 * (1 - exp(-2.5 * ratio)))
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        let wrappedDevice = UncheckedSendableBox(device)
        Task.detached(priority: .userInitiated) { [weak self] in
            let began = CACurrentMediaTime()
            let source = RealtimeDepthSource(device: wrappedDevice.value)
            let seconds = CACurrentMediaTime() - began
            let box = UncheckedSendableBox(source)
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation else {
                    box.value?.invalidate()
                    return
                }
                RAVEMediaLog.pipeline.info("Real-time depth model ready in \(Int(seconds * 1000), privacy: .public) ms")
                if box.value != nil { Self.recordModelLoad(model, seconds: seconds) }
                self.modelProgressTask?.cancel()
                self.modelProgressTask = nil
                completion(box.value)
                self.modelLoading = false
                self.applyAnalysisHold()
                self.updatePreparation(pictureProgress: 0)
            }
        }
    }

    /// The picture states the rate it shows (doubled by Smooth Motion,
    /// times the speed) so the display can show it evenly. Every picture
    /// does, since 2026-11-08: left alone the window runs at 90 Hz, where a
    /// 60 fps video's frames alternate between two refreshes and one and pans
    /// judder (device, 60 fps YouTube in AI 3D).
    /// A 50-60 fps source being doubled also makes the pump tick at 120.
    private func updateDisplayCriteria(item: AVPlayerItem) {
        displayCriteriaTask?.cancel()
        displayCriteria = nil
        criteriaLackFormat = false
        let speed = Double(startRate)
        // The fields' own rate, when they say: HLS measures 23.976 as ~24.
        let hint = sharedFields?.frameRate
        let doublingLimit = doublingLimit
        displayCriteriaTask = Task { @MainActor [weak self, weak item] in
            // An HLS item says its rate (and maybe its format) only once it
            // plays, so ask for a while. A measured rate counts once three
            // readings in a row agree: just after a resume a 23.976 episode
            // measured 25 and the display was set to 50 Hz for 47.952 fps
            // (device, 2026-11-02).
            var agreeing: (rate: Double, count: Int)?
            for _ in 0 ..< 30 {
                guard let item, !Task.isCancelled else { return }
                if let (criteria, hertz, source, measured, plain) = await Self.criteria(
                    for: item, rateHint: hint, doublingLimit: doublingLimit, speed: speed,
                    frameFormat: self?.frameFormat, rateLimit: self?.isLimited == true ? AI3DLimits.maximumFrameRate : nil) {
                    if measured {
                        agreeing = agreeing?.rate == hertz ? (hertz, agreeing!.count + 1) : (hertz, 1)
                        guard agreeing!.count >= 3 else {
                            try? await Task.sleep(for: .milliseconds(500))
                            continue
                        }
                    }
                    guard !Task.isCancelled, let self else { return }
                    self.displayCriteria = criteria
                    self.criteriaLackFormat = plain
                    let doubles = doublingLimit.map { source < $0 } ?? false
                    let fast = doubles && source > InterpolatingFrameSource.maxSourceFrameRate
                    if fast != self.doublesFastSource {
                        self.doublesFastSource = fast
                        self.pump?.setFrameInterval(self.pumpFrameInterval)
                    }
                    RAVEMediaLog.pipeline.notice(
                        "\(doubles ? "Smooth Motion" : speed != 1 ? "Speed" : "Frame rate", privacy: .public): display at \(hertz, format: .fixed(precision: 3), privacy: .public) Hz")
                    return
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// The criteria, the rate shown, the source's (snapped) rate, and
    /// whether that was measured rather than stated.
    private static func criteria(for item: AVPlayerItem, rateHint: Double?, doublingLimit: Double?,
                                 speed: Double, frameFormat: CMVideoFormatDescription?, rateLimit: Double? = nil
    ) async -> (AVDisplayCriteria, Double, Double, measured: Bool, plain: Bool)? {
        guard let track = item.tracks.first(where: { $0.assetTrack?.mediaType == .video }) else { return nil }
        var rate = 0.0
        var format: CMFormatDescription?
        if let assetTrack = track.assetTrack {
            format = try? await assetTrack.load(.formatDescriptions).first
            if let nominal = try? await assetTrack.load(.nominalFrameRate), nominal > 0 { rate = Double(nominal) }
        }
        // What the player measures (all HLS has) is the rate shown, which
        // the speed multiplies.
        var measured = false
        if rate <= 0, item.timebase.map({ CMTimebaseGetRate($0) }) ?? 0 > 0 {
            rate = Double(track.currentVideoFrameRate) / (item.timebase.map { CMTimebaseGetRate($0) } ?? 1)
            measured = true
        }
        guard rate > 0 else { return nil }
        // A hint close to the measure wins: 24 and 23.976 are too close for
        // a measured rate to tell apart.
        if let rateHint, abs(rateHint - rate) < 0.5 {
            rate = rateHint
            measured = false
        }
        let snapped = PlaybackFrameRate.snapped(rate)
        guard abs(snapped - rate) < 0.5 else { return nil }
        // A source too fast to double passes through as it came.
        let doubles = doublingLimit.map { snapped < $0 } ?? false
        let shown = min(PlaybackFrameRate.shown(source: snapped, doubled: doubles, speed: speed), rateLimit ?? .infinity)
        var plain = false
        if format == nil { format = frameFormat }
        if format == nil {
            // HLS describes no format for its tracks, and no frame has said
            // yet: a plain one of the picture's size (the rate is what this
            // states), restated once the frames' format is known.
            plain = true
            let size = item.presentationSize
            guard size.width > 0, size.height > 0 else { return nil }
            var plain: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_H264,
                                           width: Int32(size.width), height: Int32(size.height),
                                           extensions: nil, formatDescriptionOut: &plain)
            format = plain
        }
        guard let format else { return nil }
        return (AVDisplayCriteria(refreshRate: Float(shown), formatDescription: format), shown, snapped, measured, plain)
    }

    /// Wires a new pump's callbacks to this engine and starts it.
    /// `source` with Smooth Motion when it applies: a mono source through
    /// the GPU interpolator, a packed pair only through fields computed
    /// ahead (`sharedFields`), otherwise as it is.
    private func interpolating(_ source: LookaheadFrameSource, packedStereo: PackedStereoLayout?) -> LookaheadFrameSource {
        guard interpolatesFrames else { return source }
        guard let packedStereo else {
            // A 2D picture's fields made ahead (`smooth-motion-2d`) go first, the device's own
            // interpolator takes the pairs they don't cover yet.
            // The GPU interpolator at every rate up to 60 fps (2026-11-08, the
            // user's call after trying it): it leaves the Neural Engine to the
            // depth model, which VideoToolbox's shares, and its frames carry
            // their motion, which the pump moves each in-between frame's
            // depth along (`MidFrameDepth`).
            let wrapped = InterpolatingFrameSource.wrappingIfSupported(
                source, engine: .gpu, providesMotion: true, sharedFields: sharedFields)
            // Under the 1080p60 limit only what doubles to at most 60 fps.
            if isLimited, let doubling = wrapped as? InterpolatingFrameSource {
                doubling.sourceFrameRateLimit = AI3DLimits.maximumFrameRate / 2 + 1
            }
            return wrapped
        }
        // Half-width or half-height eyes work as they are: fields are scaled
        // to each eye's stored size, and the track is made from those eyes.
        guard let sharedFields, !packedStereo.eyesReversed,
              let interpolator = SharedFieldInterpolator(
                  provider: sharedFields,
                  packing: packedStereo.arrangement == .overUnder ? .topAndBottom : .sideBySide) else {
            return source
        }
        RAVEMediaLog.pipeline.notice("Smooth Motion: packed pair interpolated from fields computed ahead")
        // No depth model: the pump takes frames only 40-80 ms ahead, so the
        // depth pump's 200 ms reserve paused a pass that took 4 ms of 42
        // (device, 2026-11-01). The flat player's thresholds fit.
        return InterpolatingFrameSource(wrapping: source, interpolator: interpolator, thresholds: .flat)
    }

    /// Changes how a packed stereo video's frames are cropped (arrangement,
    /// half or full, eye order) while it plays: the next frame shows it, with
    /// no reload. A video that isn't playing as packed stereo is left alone.
    public func setPackedStereo(_ layout: PackedStereoLayout) {
        guard packedLayout != nil, packedLayout != layout else { return }
        packedLayout = layout
        pump?.setPackedLayout(layout)
    }

    private func install(_ pump: StereoPump) {
        pump.gainGrids = gainGrids
        pump.onPerformance = performanceForwarder()
        pump.onFrameSignal = { [weak self] signal in
            Task { @MainActor in self?.onFrameSignal?(signal) }
        }
        pump.onFrameFormat = { [weak self] format in
            Task { @MainActor in
                guard let self else { return }
                self.frameFormat = format
                // Criteria already stated without a format said nothing of
                // HDR; state them again with the frames' own.
                if self.criteriaLackFormat, let item = self.player?.currentItem {
                    self.updateDisplayCriteria(item: item)
                }
            }
        }
        pump.onUnshowablePicture = unshowablePictureForwarder()
        pump.onProcessingBuffering = { [weak self, weak pump] held in
            Task { @MainActor in
                guard let self, let pump, self.pump === pump else { return }
                self.setDepthBuffering(held)
            }
        }
        pump.onProcessingProgress = { [weak self, weak pump] progress in
            Task { @MainActor in
                guard let self, let pump, self.pump === pump else { return }
                self.updatePreparation(pictureProgress: progress)
            }
        }
        pump.updateConfig(makePumpConfig())
        pump.start()
        self.pump = pump
        pushSubtitles()
    }

    /// Mount an externally-driven frame source instead of opening a player.
    ///
    /// The browser case: the page's own `<video>` stays the decoder, the clock
    /// and the audio source, and only pixels are diverted here. No `AVPlayer`
    /// is created, which has a consequence worth stating rather than
    /// discovering — this engine then publishes **no** transport and no
    /// `RAVEPlaybackState`. `play()`/`pause()`/`seek(to:)` become no-ops
    /// (they act on a nil player) and `currentTime` reads 0. A caller that
    /// wants a scrubber drives the page and reports its own state; the engine
    /// is a display, and here it is only a display.
    ///
    /// Realtime-only by design: cached depth needs a stable per-video identity
    /// and a conversion pass up front, and arbitrary browsing has neither.
    ///
    /// - Parameter packedStereo: the frames already hold both eyes (see
    ///   `load(url:…)`); no depth model is needed.
    /// - Returns: false when there is no depth model or no Metal warp — the
    ///   same "no fake-3D" answer `load(url:…)` gives, which callers already
    ///   handle by staying on the flat page.
    @discardableResult
    public func attach(frameSource: PumpFrameSource, packedStereo: PackedStereoLayout? = nil) -> Bool {
        failure = nil
        // Fake-3D requires real depth; there is no heuristic fallback. Checked
        // before teardown so a failed attach leaves any current playback alone.
        guard Pseudo3DDiagnostics.useStaticTestPattern || packedStereo != nil
                || CoreMLDepthProvider.hasAvailableModel(role: .realtime),
              let warp = StereoWarpResources.shared else {
            Task { @MainActor in self.onPlaybackError?() }
            return false
        }

        cleanupPlayer()
        depthMode = .realtime
        packedLayout = packedStereo
        isRoomActive = true
        knownVideoSize = nil
        refitBurstTask?.cancel()

        let startHostTime = restartRendererTimeline()
        (frameSource as? PictureLimitingFrameSource)?.limitsPicture = isLimited

        let sizeCallback: @Sendable (CGSize) -> Void = { [weak self] size in
            Task { @MainActor in
                self?.knownVideoSize = size
                self?.onVideoSizeKnown?(size)
                self?.scheduleRefitBurst()
                self?.pushSubtitles()
                self?.updatePreparation()
            }
        }

        var frameSource = frameSource
        if let lookahead = frameSource as? LookaheadFrameSource {
            frameSource = interpolating(lookahead, packedStereo: packedStereo)
        }
        guard let pump = StereoPump(
            videoRenderer: videoRenderer,
            frameSource: frameSource,
            warp: warp,
            startHostTime: startHostTime,
            depthSource: packedStereo == nil ? withDepthTrack(RealtimeDepthSource(device: warp.device), device: warp.device) : nil,
            frameInterval: pumpFrameInterval,
            packedLayout: packedStereo,
            onVideoSizeKnown: sizeCallback
        ) else {
            Task { @MainActor in self.onPlaybackError?() }
            return false
        }
        install(pump)
        return true
    }

    public func play() {
        isRoomActive = true
        intendsToPlay = true
        if !isAnalysisHeld { player?.play() }
    }

    public func pause() {
        intendsToPlay = false
        player?.pause()
    }

    /// See `intendsToPlay`. Leaves a finished, non-looping item parked on its
    /// last frame.
    private func resumeAfterInvoluntaryPause() {
        guard !isAnalysisHeld, let player, let item = player.currentItem else { return }
        let duration = item.duration.seconds
        if duration.isFinite, duration > 0, player.currentTime().seconds >= duration - 0.25 { return }
        guard involuntaryResumeCount < Self.maxInvoluntaryResumes else {
            RAVEMediaLog.pipeline.error("Pseudo-3D player kept pausing after \(Self.maxInvoluntaryResumes, privacy: .public) resumes; giving up")
            return
        }
        involuntaryResumeCount += 1
        RAVEMediaLog.pipeline.info("Pseudo-3D involuntary pause; resuming (attempt \(self.involuntaryResumeCount, privacy: .public))")
        player.play()
    }

    public func seek(to seconds: Double) {
        if looper != nil, player?.currentItem == nil {
            pendingLoopSeek = seconds
            return
        }
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                     toleranceBefore: .zero, toleranceAfter: .zero)
    }

    public func setMuted(_ muted: Bool) {
        player?.isMuted = muted
        reportPlaybackState()
    }

    public func setVolume(_ volume: Float) {
        startVolume = volume
        player?.volume = volume
    }

    /// Plays at `rate` (1 is normal speed), now if playing and from every
    /// later `play()`. The pitch is kept (the item's default time-pitch).
    /// Speed changes the frame rate: a 60 fps video at 2× shows all 120 of
    /// its frames a second, so the pump ticks faster and the display is asked
    /// for the rate shown (`PlaybackFrameRate`).
    public func setRate(_ rate: Float) {
        let changed = startRate != rate
        startRate = rate
        if changed {
            pump?.setFrameInterval(pumpFrameInterval)
            if let item = player?.currentItem { updateDisplayCriteria(item: item) }
        }
        guard let player else { return }
        player.defaultRate = rate
        if player.rate != 0 { player.rate = rate }
    }

    /// How often the pump ticks at the speed playing: 60 a second at normal
    /// speed or slower, that many times more faster, up to 120. 120 while
    /// a 50-60 fps source is doubled (`doublesFastSource`).
    private var pumpFrameInterval: Double {
        let base = doublesFastSource ? PlaybackFrameRate.maximum : PlaybackFrameRate.normalDrawRate
        let rate = PlaybackFrameRate.drawRate(base: base, speed: Double(startRate))
        return 1 / (isLimited ? min(rate, AI3DLimits.maximumFrameRate) : rate)
    }

    public func setLoopBounds(a: Double?, b: Double?) { loopA = a; loopB = b }

    public func setRoomActive(_ active: Bool) {
        guard isRoomActive != active else { return }
        isRoomActive = active
        if active {
            // Restore the state from room exit — a manual pause sticks across
            // focus/room flaps; a playing (e.g. wall-snapped) window resumes.
            if resumesAfterInterruptions, wasPlayingBeforeRoomExit { play() }
        } else {
            // `!= .paused`: a still-buffering player (.waitingToPlay…) counts
            // as playing, so the transient inactive flap at window open
            // doesn't capture it as "paused" and kill autoplay.
            wasPlayingBeforeRoomExit = isAnalysisHeld ? intendsToPlay : player?.timeControlStatus != .paused
            pause()
        }
    }

    private func handleTimeUpdate(_ seconds: Double) {
        if let loopA, let loopB, seconds >= loopB - (1.0 / 60.0) { seek(to: loopA) }
        reportPlaybackState(currentTime: seconds)
    }

    private func reportPlaybackState(currentTime: Double? = nil) {
        guard let player else { return }
        let duration = player.currentItem?.duration.seconds ?? 0
        let ranges = player.currentItem?.loadedTimeRanges ?? []
        let buffered = ranges
            .map(\.timeRangeValue)
            .map { $0.start.seconds + $0.duration.seconds }
            .filter { $0.isFinite }
            .max() ?? 0
        if !didReportDuration, duration.isFinite, duration > 0 {
            didReportDuration = true
            onDurationKnown?(duration)
        }
        onPlaybackUpdate?(
            .init(
                currentTime: currentTime ?? player.currentTime().seconds,
                duration: duration.isFinite ? duration : 0,
                paused: isAnalysisHeld ? !intendsToPlay : player.timeControlStatus != .playing,
                muted: player.listenerIsMuted,
                buffered: buffered,
                waiting: !isAnalysisHeld && player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            )
        )
    }

    // MARK: Cleanup

    public func cleanup() {
        displayCriteriaTask?.cancel()
        displayCriteria = nil
        frameFormat = nil
        criteriaLackFormat = false
        sizeSubscription?.cancel()
        sizeSubscription = nil
        refitBurstTask?.cancel()
        refitBurstTask = nil
        chromeFadeTask?.cancel()
        chromeFadeTask = nil
        videoEntity = nil
        lastViewBounds = nil
        tapTargetInstalled = false
        testPump?.stop()
        testPump = nil
        pump?.stop()
        pump = nil
        cleanupPlayer()
        videoRenderer.flush()
        onVideoSizeKnown = nil
        onFrameSignal = nil
        onPlaybackError = nil
        onDurationKnown = nil
        onPlaybackUpdate = nil
    }

    /// Restarts the renderer's timeline at zero for a new pump, which tags
    /// its frames from the host time returned. It used to start once per
    /// engine while each pump counted from its own start, so a second load
    /// (a reload, a stream reopened after the background) sent frames a
    /// minute off the timeline, and the picture sat frozen for that minute
    /// while the pump reported full speed (device, 2026-10-07). The flush
    /// drops the old pump's frames, which are stamped on the old timeline.
    private func restartRendererTimeline() -> CFTimeInterval {
        didStartSynchronizer = true
        videoRenderer.flush()
        synchronizer.setRate(1, time: .zero)
        return CACurrentMediaTime()
    }

    // MARK: Looping through copies

    private static func makeVideoOutput() -> AVPlayerItemVideoOutput {
        AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ])
    }

    /// The loaded item, or one of the looper's copies of it.
    private func isOwnItem(_ id: ObjectIdentifier) -> Bool {
        id == playerItem.map(ObjectIdentifier.init) || loopCopySources[id] != nil
    }

    /// Gives each copy the looper has made the spatial-audio policy, the
    /// picture cap, the equalizer, a failure watch and its own frame output
    /// and source, before it plays. An HDR picture's source moves its copy
    /// to half float at the copy's first frame, so a copy's first pass may
    /// start with a few 8-bit frames; copies are reused, so only once.
    private func prepareLoopCopies() {
        guard let looper, let player else { return }
        if looper.status == .failed {
            let code = looper.error.map { "\(($0 as NSError).domain) \(($0 as NSError).code)" } ?? "-"
            RAVEMediaLog.pipeline.error("Pseudo-3D looper failed [\(code, privacy: .public)]")
            onPlaybackError?()
            return
        }
        for copy in looper.loopingPlayerItems where loopCopySources[ObjectIdentifier(copy)] == nil {
            copy.applySpatialAudioPolicy(sceneIdentifier: spatialAudioSceneIdentifier)
            copy.preferredMaximumResolution = appliedMaximumResolution
            copy.attachAudioEQ(player: player) { [weak self, weak copy] result in
                guard let self, let copy, self.player?.currentItem === copy else { return }
                self.onAudioEQResult?(result)
            }
            loopObservations.append(copy.observe(\.status, options: [.new]) { [weak self] observed, _ in
                guard observed.status == .failed else { return }
                let message = observed.error?.localizedDescription ?? "unknown error"
                let id = ObjectIdentifier(observed)
                Task { @MainActor [weak self] in
                    guard let self, self.loopCopySources[id] != nil else { return }
                    RAVEMediaLog.pipeline.error("Pseudo-3D loop item failed for \(self.loadedURL?.redactedForLogging ?? "?", privacy: .public): \(message, privacy: .public)")
                    self.onPlaybackError?()
                }
            })
            let output = Self.makeVideoOutput()
            copy.add(output)
            let source = AVPlayerFrameSource(output: output, item: copy, upgradesForHDR: true)
            source.limitsPicture = isLimited
            loopCopySources[ObjectIdentifier(copy)] = source
        }
        followCurrentLoopCopy()
    }

    /// The item, its output and the pump's source follow the copy playing
    /// now. The pump and interpolator stay; they take the new pass as they
    /// take a seek (a new `sequence`).
    private func followCurrentLoopCopy() {
        guard looper != nil, let current = player?.currentItem,
              let source = loopCopySources[ObjectIdentifier(current)] else { return }
        if current !== playerItem {
            playerItem = current
            videoOutput = source.videoOutput
            loopSource?.follow(source)
            reportPlaybackState()
        }
        if let pending = pendingLoopSeek {
            pendingLoopSeek = nil
            seek(to: pending)
        }
    }

    private func cleanupPlayer() {
        testPump?.stop()
        testPump = nil
        pump?.stop()
        pump = nil
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        statusObservation?.invalidate()
        statusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        intendsToPlay = false
        loadGeneration += 1
        modelLoading = false
        modelProgressTask?.cancel()
        modelProgressTask = nil
        hasShownPicture = false
        preparation = nil
        setDepthBuffering(false)
        involuntaryResumeCount = 0
        player?.pause()
        looper?.disableLooping()
        for copy in looper?.loopingPlayerItems ?? [] {
            if let source = loopCopySources[ObjectIdentifier(copy)], copy.outputs.contains(source.videoOutput) {
                copy.remove(source.videoOutput)
            }
        }
        looper = nil
        loopObservations.forEach { $0.invalidate() }
        loopObservations = []
        loopCopySources = [:]
        loopSource = nil
        pendingLoopSeek = nil
        if let videoOutput, let playerItem, playerItem.outputs.contains(videoOutput) { playerItem.remove(videoOutput) }
        timeObserver = nil
        endObserver = nil
        failureObserver = nil
        onAnalysisPlayerChanged?(nil)
        player = nil
        playerItem = nil
        videoOutput = nil
        loadedURL = nil
        loopA = nil
        loopB = nil
        didReportDuration = false
    }
}

/// Carries a value the compiler can't prove `Sendable` across one hop; the
/// value is only used on the side it lands on.
private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

#endif
