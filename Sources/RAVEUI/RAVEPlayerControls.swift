import SwiftUI

/// Playback values from the host's clock. The controls never own a decoder or
/// audio session: a browser, AVPlayer and Atmos transport supply the same UI.
public struct RAVEPlayerControlState: Equatable, Sendable {
    public var currentTime: Double
    public var duration: Double
    public var bufferedUntil: Double
    public var isPlaying: Bool
    public var isMuted: Bool
    /// 0…1, or nil for a host with no volume of its own (mute only).
    public var volume: Double?
    public var markers: [Double]
    /// What is playing, in a few words ("1920×1080 · 23.976 fps"). The strip
    /// shows it beside the transport and at the top of its More popover.
    public var details: String?
    /// Stretches of the timeline marked under the scrubber: an intro, the
    /// credits, a sponsor segment.
    public var markedRanges: [ClosedRange<Double>]
    /// The colour of each marked range, by index. A range without one (the list
    /// is shorter, or empty) is drawn yellow.
    public var markedRangeColors: [Color]

    public init(currentTime: Double, duration: Double, bufferedUntil: Double = 0,
                isPlaying: Bool, isMuted: Bool, volume: Double? = nil, markers: [Double] = [],
                details: String? = nil, markedRanges: [ClosedRange<Double>] = [],
                markedRangeColors: [Color] = []) {
        self.currentTime = currentTime
        self.duration = duration
        self.bufferedUntil = bufferedUntil
        self.isPlaying = isPlaying
        self.isMuted = isMuted
        self.volume = volume
        self.markers = markers
        self.details = details
        self.markedRanges = markedRanges
        self.markedRangeColors = markedRangeColors
    }

    /// The colour the range at `index` is drawn in.
    func markedRangeColor(at index: Int) -> Color {
        index < markedRangeColors.count ? markedRangeColors[index] : .yellow
    }

    public var isSeekable: Bool { duration.isFinite && duration > 0 }
    /// An endless stream. A finite duration of 0 is a length not known yet,
    /// which every player reports for a moment while it loads.
    public var isLive: Bool { duration.isInfinite }

    public func clampedTime(_ time: Double) -> Double {
        guard time.isFinite else { return 0 }
        return min(max(time, 0), isSeekable ? duration : 0)
    }

    public static func timecode(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

/// Where playback is, read only by the timeline that draws it.
///
/// A host that passes the playhead in `RAVEPlayerControlState` renders the
/// whole bar again with each report, and the strip then measures every way
/// of filling its row again (`ViewThatFits`, six candidates). A video
/// window's 30 reports a second held the Vision Pro's main thread at 98 %
/// while the bar showed in the HUD (2026-11-14), and starved everything else
/// drawn from it, the forearm remote included. Given a clock, the bar ignores
/// `currentTime` and `bufferedUntil` and only the timeline reads the clock:
/// as it changes for an `@Observable` clock, every `refresh` otherwise.
public struct RAVEPlayerClock {
    public var read: @MainActor () -> (time: Double, buffered: Double)
    /// How often to read a clock SwiftUI can't observe (a CoreMedia
    /// timebase); nil for one read from `@Observable` state.
    public var refresh: Duration?

    public init(refresh: Duration? = nil, read: @escaping @MainActor () -> (time: Double, buffered: Double)) {
        self.read = read
        self.refresh = refresh
    }
}

/// Previous and next beside the transport, for a host playing through a
/// list. A nil action shows its button disabled (the first or last item).
public struct RAVEPlayerNavigation {
    public var previous: (() -> Void)?
    public var next: (() -> Void)?
    public var previousTitle: String
    public var nextTitle: String

    public init(previous: (() -> Void)?, next: (() -> Void)?,
                previousTitle: String = "Previous", nextTitle: String = "Next") {
        self.previous = previous
        self.next = next
        self.previousTitle = previousTitle
        self.nextTitle = nextTitle
    }
}

/// How the bar is laid out.
public enum RAVEPlayerControlsLayout: Sendable {
    /// Timeline, transport and the accessory row stacked in three rows.
    case stacked
    /// Two rows for a bar hung under (or laid over the foot of) a window: the
    /// timeline across the whole width, then previous/next around the
    /// transport, volume (a popover), the picture's details and the host's
    /// accessories, with a More popover at the end.
    ///
    /// Accessories carry a priority from 0 (kept longest) to 3; the strip
    /// keeps the ones its width has room for and moves the rest into More,
    /// the least needed first (read `ravePlayerAccessoryRoom`). Anything
    /// above 3 is only ever in More. On a bar that has no More (`stacked`)
    /// every accessory is on the bar.
    case strip
}

/// Native SwiftUI timeline and transport, with host-supplied feature buttons.
/// On visionOS mount this in an ornament for a RealityKit picture: an overlay
/// inside that picture's depth region floats away from the window's glass.
/// Scrubbing holds a local preview and seeks once on release. Each interaction
/// and the scrub lifecycle reach the host so auto-hide cannot remove a control
/// from under a hand. App features belong on the accessory row, which scrolls
/// independently on compact windows instead of squeezing out the timeline.
///
/// The control sizes itself; hosts need no width. A visionOS ornament proposes
/// no size and takes the content's ideal, which a bare `Slider` and scroller
/// put at a couple of hundred points: the whole bar collapsed, mute landed on
/// the skip button and every accessory scrolled out of sight. See
/// `PlayerControlsWidth` for how the ideal is resolved per platform. A host
/// that wants the strip as wide as its window frames it to that width.
public struct RAVEPlayerControls<Accessories: View>: View {
    private let state: RAVEPlayerControlState
    /// The playhead, when the host keeps it out of `state` (`RAVEPlayerClock`).
    private let clock: RAVEPlayerClock?
    private let layout: RAVEPlayerControlsLayout
    private let onMenuChanged: (Bool) -> Void
    private let togglePlayback: () -> Void
    private let seek: (Double) -> Void
    private let toggleMute: () -> Void
    private let setVolume: ((Double) -> Void)?
    private let menuDismissal: Int
    private let onInteraction: () -> Void
    private let onScrubbingChanged: (Bool) -> Void
    private let navigation: RAVEPlayerNavigation?
    private let accessories: Accessories
    /// Always on the bar, beside More, whatever else moves into it.
    private let pinned: AnyView?
    /// Under the volume slider in its popover (a host's sound option).
    private let volumeAccessory: AnyView?
    /// Frames shown above the scrubber while it is dragged (`RAVEScrubPreviewLoader`).
    private let scrubPreview: RAVEScrubPreviewLoader?
    /// What the volume popover shows, kept here rather than read from `state`:
    /// the popover's content is handed over once, as a value, and in an
    /// immersive host it is drawn in another attachment that nothing redraws
    /// when this bar's state changes. A view that reads this model redraws on
    /// its own, so the slider and the speaker follow a drag as it happens. It
    /// also holds the value under the finger when the host's volume comes back
    /// a render late (or not at all while a host holds its state still).
    @State private var volumeModel = RAVEVolumeModel()
    /// The volume when a drag that began on the speaker button started.
    @State private var buttonDragStart: Double?
    /// A drag from the button just ended: the release is not a tap.
    @State private var buttonDragged = false
    @State private var scrubSeconds: Double?
    @State private var isScrubbing = false
    @State private var isAccessoryScrolling = false
    @State private var showsMore = false
    @State private var showsVolume = false

    /// - Parameter clock: the playhead, read only by the timeline; while it is
    ///   given, `state.currentTime` and `state.bufferedUntil` are ignored. Pass
    ///   one for a playhead that moves many times a second (`RAVEPlayerClock`).
    public init(state: RAVEPlayerControlState, clock: RAVEPlayerClock? = nil,
                togglePlayback: @escaping () -> Void,
                seek: @escaping (Double) -> Void, toggleMute: @escaping () -> Void,
                onInteraction: @escaping () -> Void = {},
                onScrubbingChanged: @escaping (Bool) -> Void = { _ in },
                layout: RAVEPlayerControlsLayout = .stacked,
                onMenuChanged: @escaping (Bool) -> Void = { _ in },
                setVolume: ((Double) -> Void)? = nil,
                menuDismissal: Int = 0,
                navigation: RAVEPlayerNavigation? = nil,
                pinned: AnyView? = nil,
                volumeAccessory: AnyView? = nil,
                scrubPreview: RAVEScrubPreviewLoader? = nil,
                @ViewBuilder accessories: () -> Accessories) {
        self.state = state
        self.clock = clock
        self.layout = layout
        self.onMenuChanged = onMenuChanged
        self.togglePlayback = togglePlayback
        self.seek = seek
        self.toggleMute = toggleMute
        self.setVolume = setVolume
        self.menuDismissal = menuDismissal
        self.onInteraction = onInteraction
        self.onScrubbingChanged = onScrubbingChanged
        self.navigation = navigation
        self.accessories = accessories()
        self.pinned = pinned
        self.volumeAccessory = volumeAccessory
        self.scrubPreview = scrubPreview
    }

    public var body: some View {
        Group {
            switch layout {
            case .stacked: stackedBar
            case .strip: strip
            }
        }
        .background {
            #if os(visionOS)
            RoundedRectangle(cornerRadius: layout == .strip ? 36 : 24).fill(.clear).glassBackgroundEffect()
            #else
            RoundedRectangle(cornerRadius: layout == .strip ? 24 : 20).fill(.regularMaterial)
            #endif
        }
        .environment(\.raveScrubPreview, scrubPreview)
        .onChange(of: showsMore || showsVolume) { _, shown in onMenuChanged(shown) }
        .onChange(of: state.volume, initial: true) { _, volume in
            if !volumeModel.isDragging { volumeModel.volume = volume ?? 1 }
        }
        .onChange(of: state.isMuted, initial: true) { _, muted in volumeModel.isMuted = muted }
        // A host bumps `menuDismissal` to close "More" (and the volume
        // popover) from outside, such as a tap on the picture behind it.
        .onChange(of: menuDismissal) { _, _ in
            showsMore = false
            showsVolume = false
        }
        .onDisappear {
            if showsMore || showsVolume { onMenuChanged(false) }
            showsMore = false
            showsVolume = false
            if isScrubbing || isAccessoryScrolling { onScrubbingChanged(false) }
            isScrubbing = false
            isAccessoryScrolling = false
            scrubSeconds = nil
        }
    }

    // MARK: Strip

    /// One way of filling the strip's second row: the accessories up to a
    /// priority, whether the details and previous/next are on it.
    private struct StripFit {
        var room: Int
        var details: Bool
        var navigation: Bool
    }

    /// Tried in order, most on the strip first. Narrowing, the accessories
    /// go first, the least needed of them first, then the details, then
    /// previous/next; the priority-0 accessories, the transport, volume, the
    /// pinned control and More always stay.
    private static var stripFits: [StripFit] {
        [
            StripFit(room: 3, details: true, navigation: true),
            StripFit(room: 2, details: true, navigation: true),
            StripFit(room: 1, details: true, navigation: true),
            StripFit(room: 1, details: false, navigation: true),
            StripFit(room: 0, details: false, navigation: true),
            StripFit(room: 0, details: false, navigation: false),
        ]
    }

    private var strip: some View {
        PlayerControlsWidth(maxWidth: PlayerControlsWidth.stripMaxWidth) {
            VStack(spacing: Self.stripRowSpacing) {
                timelineRow(showsRemaining: true)
                    .padding(.horizontal, Self.stripTimelineInset)
                // The first fit whose ideal width fits the strip. Written out
                // rather than a ForEach so each is a child of its own.
                let fits = Self.stripFits
                ViewThatFits(in: .horizontal) {
                    stripRow(fits[0])
                    stripRow(fits[1])
                    stripRow(fits[2])
                    stripRow(fits[3])
                    stripRow(fits[4])
                    stripRow(fits[5])
                }
            }
            .padding(.horizontal, Self.stripHorizontalPadding)
            .padding(.top, Self.stripTopPadding)
            .padding(.bottom, Self.stripBottomPadding)
        }
    }

    private func stripRow(_ fit: StripFit) -> some View {
        HStack(spacing: Self.stripSpacing) {
            // Apart from each other, so the gaze settles on the intended one:
            // at 6 pt the 60 pt targets touched and a look between them
            // snapped to the neighbour.
            HStack(spacing: Self.transportSpacing) {
                if fit.navigation, let navigation {
                    navigationControl(navigation.previousTitle, "backward.end.fill", navigation.previous)
                }
                transport
                if fit.navigation, let navigation {
                    navigationControl(navigation.nextTitle, "forward.end.fill", navigation.next)
                }
            }
            .padding(.trailing, Self.transportSpacing - Self.stripSpacing)
            volumeButton
            if fit.details, let details = state.details {
                detailsText(details)
                    .padding(.leading, 8)
            }
            Spacer(minLength: 12)
            if Accessories.self != EmptyView.self {
                HStack(spacing: Self.stripSpacing) { accessories }
                    .environment(\.ravePlayerAccessoryRoom, fit.room)
                    .ravePlayerButtonStyle()
                    .fixedSize()
            }
            if let pinned {
                pinned
                    .ravePlayerButtonStyle()
                    .fixedSize()
            }
            if Accessories.self != EmptyView.self || (!fit.navigation && navigation != nil) {
                moreControl(fit)
            }
        }
    }

    private func detailsText(_ details: String) -> some View {
        Text(details)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
            .contentTransition(.numericText())
            .animation(.smooth(duration: 0.3), value: details)
            .accessibilityLabel("Now playing: \(details)")
    }

    @ViewBuilder private func moreControl(_ fit: StripFit) -> some View {
        #if os(tvOS)
        Menu {
            moreContent(fit)
                .onAppear { onMenuChanged(true) }
                .onDisappear { onMenuChanged(false) }
        } label: {
            moreLabel
        }
        .ravePlayerButtonStyle()
        .help("More")
        #else
        // A popover, not a Menu: a Menu holding submenus keeps its content
        // alive after it closes, so its appear/disappear reported the first
        // opening and nothing after (device, 2026-10-07). The popover's
        // binding is exact.
        Button {
            onInteraction()
            showsMore.toggle()
        } label: { moreLabel }
            .ravePlayerButtonStyle()
            .help("More")
            .ravePlayerPopover(isPresented: $showsMore, arrowEdge: .bottom) {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 4) { moreContent(fit) }
                }
                .frame(maxHeight: 560)
                .buttonStyle(.borderless)
                // Rows read as a menu's, not as accent-coloured links (iOS).
                .tint(.primary)
                .padding(16)
                // Without it the popover swallows every tap in the
                // window, so one on the picture couldn't close it
                // (device, 2026-10-07).
                .presentationBackgroundInteraction(.enabled)
                // A popover on iPhone too, not a sheet over the picture.
                .presentationCompactAdaptation(.popover)
            }
        #endif
    }

    /// The details, previous/next when the strip had no room for them, then
    /// whatever accessories it had no room for (the host reads the room and
    /// `ravePlayerControlsInMenu`).
    @ViewBuilder private func moreContent(_ fit: StripFit) -> some View {
        Group {
            if let details = state.details {
                Text(details)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)
            }
            if !fit.navigation, let navigation {
                navigationRow(navigation.previousTitle, "backward.end.fill", navigation.previous)
                navigationRow(navigation.nextTitle, "forward.end.fill", navigation.next)
            }
            accessories
        }
        .environment(\.ravePlayerControlsInMenu, true)
        .environment(\.ravePlayerAccessoryRoom, fit.room)
    }

    private func navigationControl(_ title: String, _ symbol: String, _ action: (() -> Void)?) -> some View {
        control(title, symbol) { action?() }
            .disabled(action == nil)
    }

    private func navigationRow(_ title: String, _ symbol: String, _ action: (() -> Void)?) -> some View {
        Button {
            onInteraction()
            action?()
        } label: {
            Label(title, systemImage: symbol)
        }
        .disabled(action == nil)
    }

    private var transport: some View {
        Group {
            control("Back 10 seconds", "gobackward.10") { skip(-10) }
                .disabled(!state.isSeekable)
            control(state.isPlaying ? "Pause" : "Play", state.isPlaying ? "pause.fill" : "play.fill", action: togglePlayback)
            control("Forward 10 seconds", "goforward.10") { skip(10) }
                .disabled(!state.isSeekable)
        }
    }

    /// One speaker button where a slider would take 140 points of the row:
    /// it opens a popover holding mute and the slider. Reported to the host
    /// like "More", so the chrome stays up while it is open. Without a host
    /// volume (and on tvOS) it is the mute button itself.
    ///
    /// Pressing the button and dragging sideways, without letting go, opens
    /// the popover and sets the volume from the drag at once (the slider's own
    /// scale: its length is a full sweep), so no second aim at a slider is
    /// needed from a distance.
    @ViewBuilder private var volumeButton: some View {
        #if os(tvOS)
        muteControl
        #else
        if state.volume != nil, setVolume != nil {
            Button {
                // The end of a drag is not a tap: it would close what it opened.
                if buttonDragged { buttonDragged = false; return }
                onInteraction()
                showsVolume.toggle()
            } label: {
                Label("Volume", systemImage: Self.speakerSymbol(muted: state.isMuted, volume: state.volume))
                    .labelStyle(.iconOnly).ravePlayerControlLabel()
                    .font(.title2)
                    .contentTransition(.symbolEffect(.replace))
            }
            .ravePlayerButtonStyle()
            .help("Volume")
            .accessibilityLabel("Volume")
            .simultaneousGesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { drag in
                        if buttonDragStart == nil {
                            buttonDragStart = volumeModel.volume
                            volumeModel.isDragging = true
                            buttonDragged = true
                            showsVolume = true
                        }
                        applyVolume((buttonDragStart ?? 0) + Double(drag.translation.width / Self.volumeSliderWidth))
                    }
                    .onEnded { _ in
                        buttonDragStart = nil
                        volumeModel.isDragging = false
                        // The release may arrive as a tap; a later, real tap still toggles.
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(300))
                            buttonDragged = false
                        }
                    }
            )
            .ravePlayerPopover(isPresented: $showsVolume, arrowEdge: .bottom) {
                RAVEVolumePopover(
                    model: volumeModel, sliderWidth: Self.volumeSliderWidth,
                    setVolume: { applyVolume($0) },
                    toggleMute: { onInteraction(); toggleMute() },
                    accessory: volumeAccessory
                )
                // A tap on the picture must still reach it (see "More").
                .presentationBackgroundInteraction(.enabled)
                .presentationCompactAdaptation(.popover)
            }
        } else {
            muteControl
        }
        #endif
    }

    /// One step of the volume, from the slider or a drag on the button.
    /// Dragging while muted unmutes, the way a system volume control does.
    private func applyVolume(_ value: Double) {
        guard let setVolume else { return }
        onInteraction()
        let value = min(max(value, 0), 1)
        // Once: the host's mute can read stale meanwhile, and toggling on
        // each step flickers.
        if volumeModel.isMuted, value > 0 {
            volumeModel.isMuted = false
            toggleMute()
        }
        volumeModel.volume = value
        setVolume(value)
    }

    private var muteControl: some View {
        control(state.isMuted ? "Unmute" : "Mute", Self.speakerSymbol(muted: state.isMuted, volume: state.volume),
                action: toggleMute)
    }

    static func speakerSymbol(muted: Bool, volume: Double?) -> String {
        guard !muted else { return "speaker.slash.fill" }
        guard let volume else { return "speaker.wave.2.fill" }
        switch volume {
        case ..<0.01: return "speaker.fill"
        case ..<0.34: return "speaker.wave.1.fill"
        case ..<0.67: return "speaker.wave.2.fill"
        default: return "speaker.wave.3.fill"
        }
    }

    #if os(visionOS)
    /// 1.5 times the other platforms': it is used from across a room.
    private static var volumeSliderWidth: CGFloat { 210 }
    #else
    private static var volumeSliderWidth: CGFloat { 100 }
    #endif

    private var moreLabel: some View {
        Label("More", systemImage: "ellipsis.circle").labelStyle(.iconOnly).ravePlayerControlLabel()
            .font(.title2)
    }

    #if os(visionOS)
    private static var transportSpacing: CGFloat { 16 }
    private static var stripSpacing: CGFloat { 6 }
    private static var stripRowSpacing: CGFloat { 2 }
    private static var stripHorizontalPadding: CGFloat { 16 }
    private static var stripTimelineInset: CGFloat { 10 }
    private static var stripTopPadding: CGFloat { 14 }
    private static var stripBottomPadding: CGFloat { 8 }
    #else
    private static var transportSpacing: CGFloat { 8 }
    private static var stripSpacing: CGFloat { 4 }
    private static var stripRowSpacing: CGFloat { 2 }
    private static var stripHorizontalPadding: CGFloat { 10 }
    private static var stripTimelineInset: CGFloat { 8 }
    private static var stripTopPadding: CGFloat { 10 }
    private static var stripBottomPadding: CGFloat { 4 }
    #endif

    // MARK: Stacked

    private var stackedBar: some View {
        PlayerControlsWidth {
            VStack(spacing: 8) {
                timeline
                // Mute has a slot of its own, balanced by an empty one, so the
                // transport stays centred and the two can never overlap however
                // narrow the bar gets.
                HStack(spacing: 12) {
                    Color.clear.frame(width: Self.controlSide, height: 1)
                    Spacer(minLength: 0)
                    HStack(spacing: 12) {
                        if let navigation {
                            navigationControl(navigation.previousTitle, "backward.end.fill", navigation.previous)
                        }
                        transport
                        if let navigation {
                            navigationControl(navigation.nextTitle, "forward.end.fill", navigation.next)
                        }
                    }
                    Spacer(minLength: 0)
                    muteControl
                }
                if Accessories.self != EmptyView.self {
                    // The row at its natural width when it fits, which is also what
                    // gives the bar a measurable ideal width; a scroller only when
                    // it does not, so a long row never squeezes out the timeline.
                    ViewThatFits(in: .horizontal) {
                        accessoryRow
                        ScrollView(.horizontal) { accessoryRow }
                            .scrollIndicators(.hidden)
                            .modifier(PlayerAccessoryScrollInteraction { active in
                                isAccessoryScrolling = active
                                onInteraction()
                                onScrubbingChanged(isScrubbing || active)
                            })
                    }
                    #if os(visionOS) || os(tvOS)
                    .frame(height: 60)
                    #else
                    .frame(height: 44)
                    #endif
                    // No drag gesture here: it would claim touches before the
                    // accessory scroller and make its off-screen buttons unreachable.
                }
            }
            .padding(12)
        }
    }

    private var accessoryRow: some View {
        HStack(spacing: 12) {
            pinned
            accessories
        }
            .ravePlayerButtonStyle()
            .fixedSize(horizontal: true, vertical: false)
    }

    #if os(visionOS) || os(tvOS)
    private static var controlSide: CGFloat { 60 }
    #else
    private static var controlSide: CGFloat { 44 }
    #endif

    private var timeline: some View {
        timelineRow(showsRemaining: false).padding(.horizontal, 12)
    }

    /// Position, scrubber, and the duration, or on the strip the time left:
    /// its own view, so the playhead re-renders only it (`RAVEPlayerClock`).
    private func timelineRow(showsRemaining: Bool) -> some View {
        PlayerTimelineRow(state: state, clock: clock, showsRemaining: showsRemaining,
                          scrubSeconds: $scrubSeconds, isScrubbing: $isScrubbing,
                          isAccessoryScrolling: isAccessoryScrolling, seek: seek,
                          onInteraction: onInteraction, onScrubbingChanged: onScrubbingChanged)
    }

    private func skip(_ seconds: Double) {
        seek(state.clampedTime((clock?.read().time ?? state.currentTime) + seconds))
    }

    private func control(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            onInteraction()
            action()
        } label: {
            Label(title, systemImage: symbol).labelStyle(.iconOnly).ravePlayerControlLabel()
                .font(.title2)
                .contentTransition(.symbolEffect(.replace))
        }
        .ravePlayerButtonStyle()
        .help(title)
        .accessibilityLabel(title)
    }
}

/// The timeline row: the only part of the bar that reads the playhead, so a
/// moving one re-renders it alone (`RAVEPlayerClock`).
///
/// And only as often as it can show a change: it reads the clock as often as
/// the clock moves, but draws the playhead rounded to `step(for:)`, through
/// an equatable view that stops there while the step is the same. Drawn on
/// every one of a video window's 30 reports a second, the row still had
/// SwiftUI lay the whole strip out again each time, about 20 ms a pass on the
/// Vision Pro (2026-11-14), for a label that changes once a second and a
/// scrubber that moves a point every second or so.
private struct PlayerTimelineRow: View {
    let state: RAVEPlayerControlState
    let clock: RAVEPlayerClock?
    let showsRemaining: Bool
    @Binding var scrubSeconds: Double?
    @Binding var isScrubbing: Bool
    let isAccessoryScrolling: Bool
    let seek: (Double) -> Void
    let onInteraction: () -> Void
    let onScrubbingChanged: (Bool) -> Void

    var body: some View {
        if clock == nil {
            content(state)
        } else {
            // A layout firewall. The strip lays out around a still copy of
            // the row (the bar's state without the playhead, hidden), and the
            // moving row is drawn over it: an overlay never changes its
            // parent's size, so a new playhead lays out this row alone. In
            // the layout it re-ran the strip's whole layout, and with it the
            // six rows `ViewThatFits` measures, 35-50 ms on the Vision Pro
            // for each step of the playhead: in the HUD, a stall a second
            // that the forearm remote and the follow showed (2026-11-15).
            content(state, scrubSeconds: .constant(nil), isScrubbing: .constant(false))
                .hidden()
                .accessibilityHidden(true)
                .overlay { moving }
        }
    }

    @ViewBuilder private var moving: some View {
        if let refresh = clock?.refresh {
            // A timebase SwiftUI can't observe: read on a schedule.
            TimelineView(.periodic(from: .now, by: refresh / .seconds(1))) { _ in content(shown) }
        } else {
            content(shown)
        }
    }

    /// The row for `state`; the still copy passes bindings that never
    /// change, so a drag doesn't reach the strip's layout either.
    private func content(_ state: RAVEPlayerControlState, scrubSeconds: Binding<Double?>? = nil,
                         isScrubbing: Binding<Bool>? = nil) -> some View {
        PlayerTimelineContent(state: state, showsRemaining: showsRemaining, scrubSeconds: scrubSeconds ?? $scrubSeconds,
                              isScrubbing: isScrubbing ?? $isScrubbing,
                              scrubPosition: (scrubSeconds ?? $scrubSeconds).wrappedValue,
                              scrubActive: (isScrubbing ?? $isScrubbing).wrappedValue,
                              isAccessoryScrolling: isAccessoryScrolling, seek: seek,
                              onInteraction: onInteraction, onScrubbingChanged: onScrubbingChanged)
            .equatable()
    }

    /// `state` with the clock's reading, rounded down to the step the row
    /// shows; read here so that only this view depends on the clock.
    private var shown: RAVEPlayerControlState {
        guard let clock else { return state }
        var state = state
        let now = clock.read()
        let step = Self.step(for: state.duration)
        state.currentTime = (now.time / step).rounded(.down) * step
        state.bufferedUntil = (now.buffered / step).rounded(.down) * step
        return state
    }

    /// Seconds between drawn playheads: a second at most, for the label;
    /// otherwise about a point of a scrubber 2000 points long, and no less
    /// than a tenth of a second.
    static func step(for duration: Double) -> Double {
        guard duration.isFinite, duration > 0 else { return 1 }
        return min(1, max(duration / 2000, 0.1))
    }
}

/// The timeline row as drawn. Equal (and not drawn again) while the shown
/// state is: its closures and bindings come from a bar that rarely changes.
private struct PlayerTimelineContent: View, Equatable {
    let state: RAVEPlayerControlState
    let showsRemaining: Bool
    @Binding var scrubSeconds: Double?
    @Binding var isScrubbing: Bool
    let scrubPosition: Double?
    let scrubActive: Bool
    let isAccessoryScrolling: Bool
    let seek: (Double) -> Void
    let onInteraction: () -> Void
    let onScrubbingChanged: (Bool) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state == rhs.state && lhs.showsRemaining == rhs.showsRemaining
            && lhs.isAccessoryScrolling == rhs.isAccessoryScrolling
            && lhs.scrubPosition == rhs.scrubPosition
            && lhs.scrubActive == rhs.scrubActive
    }

    var body: some View { row(state) }

    /// Position, scrubber, and the duration, or on the strip the time left.
    /// Live only for an endless stream: while a player is still loading its
    /// duration reads 0, and that is shown as an inert scrubber rather than
    /// flashing "Live" until the length arrives.
    @ViewBuilder private func row(_ state: RAVEPlayerControlState) -> some View {
        if state.isLive {
            Label("Live", systemImage: "dot.radiowaves.left.and.right")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
        } else {
            let position = state.clampedTime(scrubSeconds ?? state.currentTime)
            HStack(spacing: 10) {
                Text(state.isSeekable ? RAVEPlayerControlState.timecode(position) : "–:––")
                #if os(visionOS)
                HoldToScrubSlider(
                    position: position, duration: state.isSeekable ? state.duration : 1,
                    isEnabled: state.isSeekable,
                    scrubSeconds: $scrubSeconds, isScrubbing: $isScrubbing,
                    onChange: { onInteraction() },
                    onEditingChanged: { editing in
                        onInteraction()
                        onScrubbingChanged(editing || isAccessoryScrolling)
                        if !editing, let target = scrubSeconds {
                            seek(state.clampedTime(target))
                            scrubSeconds = nil
                        }
                    }
                )
                .background { if state.isSeekable { marks(state) } }
                .overlay { if state.isSeekable { markedRangeTrack(state) } }
                .scrubPreview(seconds: isScrubbing ? scrubSeconds : nil, duration: state.duration)
                #elseif !os(tvOS)
                Slider(value: Binding(
                    get: { position },
                    set: { scrubSeconds = $0; onInteraction() }
                ), in: 0...(state.isSeekable ? state.duration : 1), onEditingChanged: { editing in
                    isScrubbing = editing
                    onInteraction()
                    onScrubbingChanged(editing || isAccessoryScrolling)
                    if !editing, let target = scrubSeconds {
                        seek(state.clampedTime(target))
                        scrubSeconds = nil
                    }
                })
                .disabled(!state.isSeekable)
                .accessibilityLabel("Playback position")
                .background { if state.isSeekable { marks(state) } }
                .scrubPreview(seconds: isScrubbing ? scrubSeconds : nil, duration: state.duration)
                #else
                ProgressView(value: position, total: state.isSeekable ? state.duration : 1)
                    .accessibilityLabel("Playback position")
                    .background { if state.isSeekable { marks(state) } }
                #endif
                Text(durationLabel(state, position: position))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private func durationLabel(_ state: RAVEPlayerControlState, position: Double) -> String {
        guard state.isSeekable else { return "–:––" }
        guard showsRemaining else { return RAVEPlayerControlState.timecode(state.duration) }
        return "−" + RAVEPlayerControlState.timecode(max(0, state.duration - position))
    }

    /// The buffered stretch and loop markers behind the track, and the marked
    /// ranges (skippable segments) just under it, where the track can't
    /// cover them.
    private func marks(_ state: RAVEPlayerControlState) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let x = { (time: Double) in width * state.clampedTime(time) / state.duration }
            ZStack(alignment: .leading) {
                Capsule().fill(.secondary.opacity(0.25))
                    .frame(width: x(state.bufferedUntil), height: 3)
                #if !os(visionOS)
                ForEach(Array(state.markedRanges.enumerated()), id: \.offset) { index, range in
                    Capsule()
                        .fill(state.markedRangeColor(at: index).opacity(0.75))
                        .frame(width: max(x(range.upperBound) - x(range.lowerBound), 3), height: 3)
                        .position(x: (x(range.lowerBound) + x(range.upperBound)) / 2,
                                  y: geometry.size.height / 2 + Self.markedRangeOffset)
                }
                #endif
                ForEach(Array(state.markers.enumerated()), id: \.offset) { index, time in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(index == 0 ? Color.green : Color.red)
                        .frame(width: 3, height: 14)
                        .position(x: x(time), y: geometry.size.height / 2)
                }
            }
            .frame(maxHeight: .infinity)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    #if os(visionOS)
    /// The marked ranges (skippable segments) on the visionOS slider, whose
    /// track is a pill as tall as the slider itself: a line inside it, near
    /// its bottom, cut by the pill's rounded ends where a segment runs to
    /// either end of the film.
    private func markedRangeTrack(_ state: RAVEPlayerControlState) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let x = { (time: Double) in width * state.clampedTime(time) / state.duration }
            ZStack(alignment: .bottomLeading) {
                ForEach(Array(state.markedRanges.enumerated()), id: \.offset) { index, range in
                    Rectangle()
                        .fill(state.markedRangeColor(at: index).opacity(0.85))
                        .frame(width: max(x(range.upperBound) - x(range.lowerBound), 3), height: 4)
                        .offset(x: x(range.lowerBound), y: -5)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .clipShape(Capsule())
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
    #else
    private static var markedRangeOffset: CGFloat { 9 }
    #endif
}

public extension View {
    /// Explicit hit targets: gaze uses 60 points; touch and pointer use 44.
    /// tvOS keeps the system's focusable button style.
    func ravePlayerButtonStyle() -> some View {
        #if os(tvOS)
        self.buttonStyle(.bordered)
        #elseif os(visionOS)
        self.buttonStyle(.borderless)
        #else
        self.raveChromeButtonStyle()
        #endif
    }
}

extension EnvironmentValues {
    /// True inside the strip's "More", where an accessory's label needs its
    /// title as well as its icon.
    @Entry public var ravePlayerControlsInMenu = false
    /// The highest accessory priority the strip has room for: an accessory
    /// of a higher one is in More instead. `Int.max` on a bar without More,
    /// where every accessory is on the bar.
    @Entry public var ravePlayerAccessoryRoom = Int.max
}

/// An accessory's label: icon only with the padded hit target on the bar,
/// title and icon inside the strip's "More".
private struct PlayerAccessoryLabel: ViewModifier {
    @Environment(\.ravePlayerControlsInMenu) private var inMenu

    func body(content: Content) -> some View {
        if inMenu {
            content.labelStyle(.titleAndIcon)
        } else {
            content.labelStyle(.iconOnly).ravePlayerControlLabel()
        }
    }
}

/// Reports a menu's content appearing and disappearing. Silent inside the
/// strip's "More" only on tvOS, where "More" is still a Menu: one nested in
/// it materialises its content when "More" opens and never reports it going,
/// which left phantom open menus (Hypnos, device 2026-10-07). Elsewhere
/// "More" is a popover and a menu in it opens like any other.
private struct PlayerMenuReporting: ViewModifier {
    @Environment(\.ravePlayerControlsInMenu) private var inMenu
    let onChange: (Bool) -> Void

    private var reports: Bool {
        #if os(tvOS)
        !inMenu
        #else
        true
        #endif
    }

    func body(content: Content) -> some View {
        content
            .onAppear { if reports { onChange(true) } }
            .onDisappear { if reports { onChange(false) } }
    }
}

public extension View {
    /// Apply to a menu's *content* to learn when an accessory menu opens and
    /// closes, the way the bar's own "More" reports through
    /// `onMenuChanged`. Silent inside tvOS's "More" menu.
    func ravePlayerMenuReporting(_ onChange: @escaping (Bool) -> Void) -> some View {
        modifier(PlayerMenuReporting(onChange: onChange))
    }

    /// For an accessory `Label`: replaces `.labelStyle(.iconOnly)
    /// .ravePlayerControlLabel()` so the label reads inside "More" too.
    func ravePlayerAccessoryLabel() -> some View {
        modifier(PlayerAccessoryLabel())
    }

    /// Apply to a Button's label so the entire padded area is hit-testable.
    func ravePlayerControlLabel() -> some View {
        #if os(visionOS) || os(tvOS)
        self.frame(minWidth: 60, minHeight: 60).contentShape(.rect)
        #else
        self.frame(minWidth: 44, minHeight: 44).contentShape(.rect)
        #endif
    }
}

/// Resolves the bar's width, capped at `maxWidth` (820 points; 1180 for the strip).
///
/// A real width proposal is honoured as is. A missing one is the host asking
/// for the ideal size, and the right answer differs by platform:
/// - visionOS: an ornament takes the ideal as its final size, so answer with
///   the content's natural width (every accessory on one row), but no
///   narrower than a comfortable scrubbing length.
/// - Elsewhere the bar sits in a real window. Hosts that ask for the ideal there
///   are measuring whether it fits before handing it the space they have
///   (`ViewThatFits`, Hypnos's iOS ornament shim). A natural width wider than a
///   phone would make them scroll the whole bar sideways, timeline included,
///   when the accessory row already scrolls itself. So answer compactly and
///   let the real proposal decide.
struct PlayerControlsWidth: Layout {
    static let maxWidth: CGFloat = 820
    /// The strip holds what three rows did, so it may run wider.
    static let stripMaxWidth: CGFloat = 1500
    var maxWidth: CGFloat = Self.maxWidth
    #if os(visionOS)
    static let preferredWidth: CGFloat = 600
    #else
    static let compactWidth: CGFloat = 320
    #endif

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let width = resolvedWidth(proposal.width, content: content)
        let height = content.sizeThatFits(ProposedViewSize(width: width, height: proposal.height)).height
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center,
                              proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }

    private func resolvedWidth(_ proposed: CGFloat?, content: LayoutSubview) -> CGFloat {
        if let proposed, proposed.isFinite { return min(proposed, maxWidth) }
        #if os(visionOS)
        let natural = content.sizeThatFits(.unspecified).width
        return min(max(natural, Self.preferredWidth), maxWidth)
        #else
        return Self.compactWidth
        #endif
    }
}

private struct PlayerAccessoryScrollInteraction: ViewModifier {
    let onActiveChanged: (Bool) -> Void

    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 15, iOS 18, tvOS 18, visionOS 2, *) {
            content.onScrollPhaseChange { _, phase in onActiveChanged(phase != .idle) }
        } else {
            content
        }
    }
}

/// The volume popover's state (see `RAVEPlayerControls.volumeModel`).
@MainActor @Observable
final class RAVEVolumeModel {
    var volume: Double = 1
    var isMuted = false
    /// A finger is on the slider or the speaker button: the host's volume
    /// does not overwrite the value under it.
    var isDragging = false
}

#if !os(tvOS)
/// Mute, the slider and the host's sound option. A view of its own, reading
/// the model in its body, so it redraws as the volume moves wherever it is
/// shown (a popover, or an attachment in an immersive space).
private struct RAVEVolumePopover: View {
    let model: RAVEVolumeModel
    let sliderWidth: CGFloat
    let setVolume: (Double) -> Void
    let toggleMute: () -> Void
    let accessory: AnyView?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                let title = model.isMuted ? "Unmute" : "Mute"
                Button {
                    toggleMute()
                } label: {
                    Label(title, systemImage: RAVEPlayerControls<EmptyView>.speakerSymbol(muted: model.isMuted, volume: model.volume))
                        .labelStyle(.iconOnly).ravePlayerControlLabel()
                        .font(.title2)
                        .contentTransition(.symbolEffect(.replace))
                }
                .ravePlayerButtonStyle()
                .help(title)
                .accessibilityLabel(title)
                Slider(value: Binding(get: { model.volume }, set: { setVolume($0) }),
                       in: 0 ... 1, onEditingChanged: { editing in
                    model.isDragging = editing
                })
                .frame(width: sliderWidth)
                .accessibilityLabel("Volume")
            }
            if let accessory {
                Divider()
                accessory
            }
        }
        .fixedSize()
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}
#endif


#if os(visionOS)
/// The scrubber on visionOS: a press has to be held for a moment before the
/// playhead follows it. The system slider took a pinch at once, so reaching for
/// Pause near it moved the playhead instead. A quick tap does nothing here.
private struct HoldToScrubSlider: View {
    let position: Double
    let duration: Double
    let isEnabled: Bool
    @Binding var scrubSeconds: Double?
    @Binding var isScrubbing: Bool
    let onChange: () -> Void
    let onEditingChanged: (Bool) -> Void

    /// How long the press is held before it grabs the playhead.
    static let holdDuration: Double = 0.4

    /// True while a press is down (gaze and pinch, or a touch), armed or not.
    @GestureState private var pressing = false
    /// The hold has completed: the knob follows the press until it lifts.
    @State private var armed = false
    @State private var armTask: Task<Void, Never>?
    /// Where the playhead was, and how far the press had travelled, when it armed.
    @State private var armBase = 0.0
    @State private var armTranslation = 0.0
    @State private var latestTranslation = 0.0

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let fraction = duration > 0 ? min(max(position / duration, 0), 1) : 0
            let grown = armed || isScrubbing
            ZStack(alignment: .leading) {
                Capsule().fill(.secondary.opacity(0.3)).frame(height: 8)
                Capsule().fill(.primary.opacity(0.8)).frame(width: max(8, width * fraction), height: 8)
                Circle()
                    .fill(.white)
                    .frame(width: grown ? 26 : 18, height: grown ? 26 : 18)
                    .shadow(radius: 2)
                    .offset(x: width * fraction - (grown ? 13 : 9))
                    .animation(.easeOut(duration: 0.15), value: grown)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .hoverEffect(.highlight)
            // A plain drag that arms itself after the hold: sequencing a long
            // press before a drag did not register with gaze and pinch.
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($pressing) { _, state, _ in state = true }
                    .onChanged { value in
                        latestTranslation = value.translation.width
                        if armed {
                            scrubSeconds = min(max(armBase + duration * (latestTranslation - armTranslation) / width, 0), duration)
                            onChange()
                        } else if armTask == nil {
                            armTask = Task { @MainActor in
                                try? await Task.sleep(for: .seconds(Self.holdDuration))
                                guard !Task.isCancelled else { return }
                                armed = true
                                armBase = position
                                armTranslation = latestTranslation
                                scrubSeconds = position
                                isScrubbing = true
                                onEditingChanged(true)
                            }
                        }
                    }
                    .onEnded { _ in release() }
            )
            .onChange(of: pressing) { _, down in if !down { release() } }
        }
        .frame(height: 32)
        .opacity(isEnabled ? 1 : 0.5)
        .allowsHitTesting(isEnabled)
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue(RAVEPlayerControlState.timecode(position))
        .accessibilityAdjustableAction { direction in
            let step = 10.0
            let target = position + (direction == .increment ? step : -step)
            scrubSeconds = min(max(target, 0), duration)
            onEditingChanged(false)
        }
    }

    /// The press lifted (or was taken away): a hold that never completed does nothing.
    private func release() {
        armTask?.cancel()
        armTask = nil
        guard armed else { return }
        armed = false
        finish()
    }

    private func finish() {
        guard isScrubbing else { return }
        isScrubbing = false
        onEditingChanged(false)
    }
}
#endif
