#if os(visionOS)
import RealityKit
import SwiftUI
import UIKit

/// One live viewer tree, mounted either in its window or in the head-following
/// space. Moving the hosting view preserves @State and player instances.
@MainActor @Observable
public final class RAVEViewerHUDPortal {
    public static let spaceID = "rave-viewer-hud"
    public private(set) var isInHUD = false
    public private(set) var isChangingPresentation = false
    public fileprivate(set) var error: String?
    public var width: Float = 1
    public var offset = SIMD3<Float>(0, 0, -1.3)
    /// The owner's own control for the HUD's bar, in place of its size
    /// slider: what the viewer is changed by most while it covers the view
    /// (a picture's opacity). Nil keeps the size slider.
    public var barControl: AnyView?
    /// The white handle above the viewer that drags the HUD. Styled like a
    /// window's bar, it reads as stray system chrome over a picture that
    /// fills the HUD (Hypnos's photo HUD turns it off for Immersive
    /// RealityKit 3D, user 2026-11-14); Recenter still moves the HUD.
    public var showsMoveHandle = true
    /// How much the HUD lags the head, 0 ... 1. 0 (the default) locks it
    /// rigidly to the head; more lets it ease after the head's turns and
    /// steps, by at most what the picture leaves free of the view, which
    /// takes out the shake of walking. Needs head tracking; without it the
    /// HUD stays locked.
    public var stabilization: Float = 0
    /// The bar under the viewer shows only while the owner's controls do
    /// (`raveViewerControls(visible:)`), so it hides with them. Faded, not
    /// removed, so the HUD's layout doesn't move; it takes no input while hidden.
    public var chromeFollowsControls = false
    /// Popovers from the owner's controls while they are in the HUD. The HUD
    /// is an immersive space, where visionOS presents no popover ("not
    /// currently supported in Immersive contexts"), so a control using
    /// `ravePlayerPopover` hands its content here and the space draws it
    /// beside the viewer, clear of its picture. A tap on the picture, or the
    /// HUD closing, dismisses it.
    public let presentation = RAVEImmersivePlayerPresentation()
    /// How large the panel's points are, as the angle one subtends from the
    /// head (radians). The HUD's own scale shrank a popover's controls below
    /// what gaze and pinch can hit (device, 2026-11-14); 1 mrad is about a
    /// window's point at its usual distance.
    public var presentationPointAngle: Float = 0.001
    /// RealityKit content that draws only in a window or directly in an
    /// immersive space, never inside a SwiftUI attachment: an
    /// `ImagePresentationComponent`'s spatial modes show nothing in the HUD's
    /// attachment (device, 2026-11-14). While the viewer is in the HUD, the
    /// space shows this entity over the viewer's area and calls
    /// `fitSpatialContent` with that area's size. Setting it to nil, or the
    /// HUD closing, takes it out of the space; the owner re-adopts it.
    public var spatialContent: Entity?
    /// Scales `spatialContent` into a box of the given size, in metres (x by
    /// y), centred on its origin. Called from the space's RealityView update,
    /// so observable entity state it reads keeps it current.
    @ObservationIgnored public var fitSpatialContent: (@MainActor (Entity, SIMD2<Float>) -> Void)?
    /// A tap on the viewer's area while `spatialContent` is shown. A clear
    /// SwiftUI view there takes no taps on visionOS, so the space puts a tap
    /// plane 5 mm behind the attachment, in front of the content: place the
    /// content further back than that (`fitSpatialContent` sets its position).
    @ObservationIgnored public var onSpatialContentTap: (@MainActor () -> Void)?
    /// The HUD's space opened: `root` is the owner's, in the space's own
    /// coordinates (the floor, not the head), for content it places and steps
    /// itself, such as a remote worn on the forearm. Its scene may arrive a
    /// frame or so later. The space hides the upper limbs throughout.
    @ObservationIgnored public var spaceDidOpen: (@MainActor (Entity) -> Void)?
    /// The HUD's space is closing; `root` and everything under it go with it.
    @ObservationIgnored public var spaceDidClose: (@MainActor () -> Void)?
    public fileprivate(set) var openSpace: OpenImmersiveSpaceAction?
    public fileprivate(set) var dismissSpace: DismissImmersiveSpaceAction?
    /// The window still owns scene actions and geometry while its view is lent.
    public var windowScene: UIWindowScene? { home?.window?.windowScene }
    fileprivate var returnGeneration = 0
    fileprivate var controls: HUDControlsValue?
    fileprivate var hudPhase: ScenePhase = .active
    fileprivate var size = CGSize(width: 1200, height: 900)
    weak var controller: UIViewController?
    weak var source: UIView?
    weak var home: UIView?
    fileprivate static var active: RAVEViewerHUDPortal?

    fileprivate func present(open: OpenImmersiveSpaceAction) async {
        guard !isChangingPresentation else { return }
        guard Self.active == nil else {
            error = "Another viewer is already in HUD. Return it to its window first."
            return
        }
        isChangingPresentation = true
        error = nil
        Self.active = self
        switch await open(id: Self.spaceID) {
        case .opened:
            if home == nil, let dismissSpace {
                await dismissSpace()
                restore()
            }
        case .userCancelled:
            restore()
        case .error:
            error = "HUD could not open. Close the other immersive presentation and try again."
            restore()
        @unknown default:
            restore()
        }
        isChangingPresentation = false
    }

    /// Ends the HUD from the owner's own controls (a remote on the forearm).
    public func returnToWindow() async {
        guard let dismissSpace else { return }
        await returnToWindow(dismiss: dismissSpace)
    }

    fileprivate func returnToWindow(dismiss: DismissImmersiveSpaceAction) async {
        guard !isChangingPresentation else { return }
        isChangingPresentation = true
        await dismiss()
        restore()
        isChangingPresentation = false
    }

    func mount(in container: UIView) {
        guard let source else { return }
        isInHUD = true
        moveSource(to: container)
    }

    private func moveSource(to container: UIView) {
        guard let source else { return }
        var responder: UIResponder? = container
        while let current = responder, !(current is UIViewController) { responder = current.next }
        let parent = responder as? UIViewController
        let changingParent = controller != nil && controller?.parent !== parent
        if changingParent {
            controller?.willMove(toParent: nil)
            source.removeFromSuperview()
            controller?.removeFromParent()
            if let controller, let parent { parent.addChild(controller) }
        }
        if source.superview !== container {
            source.removeFromSuperview()
            container.addSubview(source)
        }
        source.frame = container.bounds
        source.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        if changingParent { controller?.didMove(toParent: parent) }
    }

    func restore() {
        let wasInHUD = isInHUD
        if let home { moveSource(to: home) }
        isInHUD = false
        if wasInHUD { returnGeneration += 1 }
        if Self.active === self { Self.active = nil }
    }
}

private struct ViewerHUDPortalKey: EnvironmentKey {
    static let defaultValue: RAVEViewerHUDPortal? = nil
}

extension EnvironmentValues {
    public var raveViewerHUD: RAVEViewerHUDPortal? {
        get { self[ViewerHUDPortalKey.self] }
        set { self[ViewerHUDPortalKey.self] = newValue }
    }
}

/// Install once around a viewer scene's root, after the app's environment.
public struct RAVEViewerHUDWindow<Content: View>: View {
    private let content: Content
    @State private var portal = RAVEViewerHUDPortal()
    @Environment(\.dismissImmersiveSpace) private var dismissSpace

    public init(@ViewBuilder content: () -> Content) { self.content = content() }

    public var body: some View {
        ZStack {
            ViewerWindowMount(portal: portal, content: content)
            if portal.isInHUD {
                VStack(spacing: 16) {
                    Label("Showing in HUD", systemImage: "vision.pro")
                    Button("Return to Window") {
                        Task { await portal.returnToWindow(dismiss: dismissSpace) }
                    }
                    .keyboardShortcut(.escape, modifiers: [])
                    .accessibilityIdentifier("rave.hud.window.return")
                    .disabled(portal.isChangingPresentation)
                }
                .padding(32)
                .glassBackgroundEffect()
            }
        }
        .ornament(visibility: portal.controls?.visible == true && !portal.isInHUD ? .visible : .hidden,
                  attachmentAnchor: .scene(.bottomFront), contentAlignment: .top) {
            if let controls = portal.controls {
                controls.view.environment(\.raveViewerHUD, portal)
            }
        }
        .onDisappear {
            portal.controls = nil
            guard RAVEViewerHUDPortal.active === portal else { return }
            Task { await portal.returnToWindow(dismiss: dismissSpace) }
        }
    }
}

private struct HostedViewer<Content: View>: View {
    let content: Content
    let portal: RAVEViewerHUDPortal
    let shell: RAVEWindowShell
    let phase: ScenePhase
    let push: RAVEPushWindowAction
    let detach: RAVEDetachFromStackAction
    let dismiss: RAVEDismissWindowAction?
    let pushed: Bool
    let away: Bool
    let scope: RAVEWindowScope
    let token: UUID?

    init(content: Content, portal: RAVEViewerHUDPortal, values: EnvironmentValues) {
        self.content = content
        self.portal = portal
        shell = values.raveWindowShell ?? RAVEWindowShell(values)
        phase = values.scenePhase
        push = values.ravePushWindow
        detach = values.raveDetachFromStack
        dismiss = values.raveDismissWindow
        pushed = values.raveIsPushedWindow
        away = values.raveIsPushedAway
        scope = values.raveWindowScope
        token = values.raveWindowToken
    }

    var body: some View {
        content
            .environment(\.raveWindowShell, shell)
            .environment(\.scenePhase, portal.isInHUD ? portal.hudPhase : phase)
            .environment(\.ravePushWindow, push)
            .environment(\.raveDetachFromStack, detach)
            .environment(\.raveDismissWindow, dismiss)
            .environment(\.raveIsPushedWindow, pushed)
            .environment(\.raveIsPushedAway, away)
            .environment(\.raveWindowScope, scope)
            .environment(\.raveWindowToken, token)
            .environment(\.raveViewerHUD, portal)
            .onPreferenceChange(HUDControlsKey.self) { value in
                // Detaching a hosting view temporarily clears preferences.
                // Keep the last controls until the source scene closes.
                if let value { portal.controls = value }
            }
    }
}

private struct SourceSceneState: Equatable {
    let phase: ScenePhase
    let pushed: Bool
    let away: Bool
    let scope: RAVEWindowScope
    let token: UUID?
    init(_ values: EnvironmentValues) {
        phase = values.scenePhase
        pushed = values.raveIsPushedWindow
        away = values.raveIsPushedAway
        scope = values.raveWindowScope
        token = values.raveWindowToken
    }
}

/// The content controller stays a child of this container across handoffs.
/// Suppress temporary appearance forwarding: a reparent is not a viewer close.
final class RAVEViewerHUDContainerController: UIViewController {
    let host: UIViewController
    private var appeared = false
    override var shouldAutomaticallyForwardAppearanceMethods: Bool { false }
    init(host: UIViewController) {
        self.host = host
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
    func start() {
        guard !appeared else { return }
        appeared = true
        host.beginAppearanceTransition(true, animated: false)
        host.endAppearanceTransition()
    }
    func finish() {
        guard appeared else { return }
        appeared = false
        host.beginAppearanceTransition(false, animated: false)
        host.endAppearanceTransition()
    }
}

private struct ViewerWindowMount<Content: View>: UIViewRepresentable {
    let portal: RAVEViewerHUDPortal
    let content: Content

    final class Coordinator {
        var controller: UIHostingController<HostedViewer<Content>>?
        var containerController: RAVEViewerHUDContainerController?
        var root: HostedViewer<Content>?
        var sceneState: SourceSceneState?
        var returnGeneration = 0
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        portal.openSpace = context.environment.openImmersiveSpace
        portal.dismissSpace = context.environment.dismissImmersiveSpace
        container.backgroundColor = .clear
        let coordinator = context.coordinator
        coordinator.root = HostedViewer(content: content, portal: portal, values: context.environment)
        portal.home = container
        // A new hosting root must be created outside the source SwiftUI graph's
        // update transaction; otherwise its state belongs to that source graph.
        DispatchQueue.main.async { [weak container, weak coordinator] in
            guard let container, let coordinator, let root = coordinator.root else { return }
            let controller = UIHostingController(rootView: root)
            controller.view.backgroundColor = .clear
            let bridge = RAVEViewerHUDContainerController(host: controller)
            bridge.view.frame = container.bounds
            bridge.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            var responder: UIResponder? = container
            while let current = responder, !(current is UIViewController) { responder = current.next }
            if let parent = responder as? UIViewController { parent.addChild(bridge) }
            container.addSubview(bridge.view)
            bridge.didMove(toParent: bridge.parent)
            bridge.start()
            coordinator.controller = controller
            coordinator.containerController = bridge
            portal.controller = bridge
            portal.source = bridge.view
            if container.bounds.width > 0 { portal.size = container.bounds.size }
        }
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        portal.openSpace = context.environment.openImmersiveSpace
        portal.dismissSpace = context.environment.dismissImmersiveSpace
        let root = HostedViewer(content: content, portal: portal, values: context.environment)
        context.coordinator.root = root
        // Chrome preferences cross back to the source scene. Updating the
        // hosting root for that notification would feed the preference back
        // indefinitely, and would rebind media during a handoff.
        let state = SourceSceneState(context.environment)
        if context.coordinator.sceneState != state || context.coordinator.returnGeneration != portal.returnGeneration {
            context.coordinator.sceneState = state
            context.coordinator.returnGeneration = portal.returnGeneration
            context.coordinator.controller?.rootView = root
        }
        if !portal.isInHUD, container.bounds.width > 0, container.bounds.height > 0 {
            portal.size = container.bounds.size
        }
    }

    static func dismantleUIView(_ container: UIView, coordinator: Coordinator) {
        coordinator.containerController?.finish()
        coordinator.containerController?.willMove(toParent: nil)
        coordinator.containerController?.view.removeFromSuperview()
        coordinator.containerController?.removeFromParent()
        coordinator.containerController = nil
        coordinator.controller = nil
    }
}

private struct ViewerHUDMount: UIViewRepresentable {
    let portal: RAVEViewerHUDPortal
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.frame.size = portal.size
        DispatchQueue.main.async { [weak view] in
            guard let view, RAVEViewerHUDPortal.active === portal else { return }
            portal.mount(in: view)
        }
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {}
}

/// Declare this alongside the app's other immersive spaces. A system dismissal
/// returns the live view to its source window as well. Coexisting with the
/// system environment needs visionOS 26.
@available(visionOS 26.0, *)
public struct RAVEViewerHUDScene: SwiftUI.Scene {
    public init() {}
    public var body: some SwiftUI.Scene {
        ImmersiveSpace(id: RAVEViewerHUDPortal.spaceID) {
            ViewerHUDSpace()
        }
        .immersionStyle(selection: .constant(.mixed), in: .mixed)
        .upperLimbVisibility(.hidden)
        .immersiveEnvironmentBehavior(.coexist)
    }
}

private struct ViewerHUDSpace: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var dragOrigin: SIMD3<Float>?
    /// The viewer's frame and the attachment's size, in its points: where
    /// lent spatial content goes.
    @State private var mountFrame: CGRect = .zero
    @State private var contentSize: CGSize = .zero
    @State private var follow = RAVEViewerHUDFollow()
    private static let screenName = "rave.hud.screen"
    private static let spatialName = "rave.hud.spatial"
    private static let tapName = "rave.hud.spatial.tap"
    private static let ownerName = "rave.hud.owner"
    private static let anchorName = "rave.hud.anchor"
    private static let contentSpace = "rave.hud.content"
    private static let presentationName = "rave.hud.presentation"
    /// The panel's width in points: fixed, so it can be placed before it has
    /// been laid out (only its height is left to its content).
    fileprivate static let presentationWidth: CGFloat = 400
    @Environment(\.dismissImmersiveSpace) private var dismissSpace
    var body: some View {
        Group {
            if let portal = RAVEViewerHUDPortal.active {
                RealityView { content, attachments in
                    let head = AnchorEntity(.head)
                    head.name = Self.anchorName
                    head.anchoring.trackingMode = .continuous
                    guard let screen = attachments.entity(for: "viewer") else { return }
                    screen.name = Self.screenName
                    screen.position = portal.offset
                    head.addChild(screen)
                    // A sibling of the screen, not a child: the screen's visual
                    // bounds set its scale, and lent content would count in them.
                    let spatial = Entity()
                    spatial.name = Self.spatialName
                    head.addChild(spatial)
                    let tap = Entity()
                    tap.name = Self.tapName
                    tap.components.set(InputTargetComponent())
                    tap.isEnabled = false
                    head.addChild(tap)
                    content.add(head)
                    content.add(follow.head)
                    let owner = Entity()
                    owner.name = Self.ownerName
                    content.add(owner)
                    portal.spaceDidOpen?(owner)
                } update: { content, attachments in
                    guard let anchor = content.entities.first(where: { $0.name == Self.anchorName }) else { return }
                    let head = hudParent(portal, anchor: anchor)
                    guard let screen = head.children.first(where: { $0.name == Self.screenName }),
                          let spatial = head.children.first(where: { $0.name == Self.spatialName }),
                          let tap = head.children.first(where: { $0.name == Self.tapName }) else { return }
                    screen.position = portal.offset
                    // Attachments use points at a fixed physical scale. Use their
                    // measured bounds so the chosen width is independent of DPI.
                    let bounds = screen.visualBounds(relativeTo: screen)
                    if bounds.extents.x > 0 { screen.scale = SIMD3(repeating: portal.width / bounds.extents.x) }
                    placeSpatialContent(portal, in: spatial, tap: tap, screen: screen, bounds: bounds)
                    if let panel = attachments.entity(for: Self.presentationName) {
                        placePresentation(panel, portal, head: head, screen: screen, bounds: bounds)
                    }
                } attachments: {
                    Attachment(id: "viewer") {
                        hudContent(portal)
                    }
                    Attachment(id: Self.presentationName) {
                        HUDPresentationPanel(presentation: portal.presentation)
                    }
                }
                .gesture(TapGesture().targetedToAnyEntity().onEnded { value in
                    guard value.entity.name == Self.tapName else { return }
                    // A tap on the picture closes an open panel first, as one
                    // closes a popover in a window.
                    if portal.presentation.isPresented { portal.presentation.dismiss() }
                    else { portal.onSpatialContentTap?() }
                })
                .onChange(of: scenePhase, initial: true) { _, phase in portal.hudPhase = phase }
                .onDisappear {
                    follow.stop()
                    portal.presentation.dismiss()
                    portal.spaceDidClose?()
                    // Hand lent content back before the viewer returns.
                    if let lent = portal.spatialContent, lent.parent?.name == Self.spatialName {
                        lent.removeFromParent()
                    }
                    portal.restore()
                }
            }
        }
    }
    /// What the HUD's parts hang from: the head anchor (rigid), or, with
    /// stabilization on and head tracking running, the smoothed follow. The
    /// parts keep their head-relative positions, so moving them is a reparent.
    @MainActor
    private func hudParent(_ portal: RAVEViewerHUDPortal, anchor: Entity) -> Entity {
        guard portal.stabilization > 0 else {
            follow.stop()
            return move(from: follow.head, to: anchor)
        }
        follow.start()
        if let scene = follow.head.scene {
            follow.subscribe(to: scene) {
                let portal = RAVEViewerHUDPortal.active
                return RAVEViewerHUDFollow.lagLimits(
                    offset: portal?.offset ?? SIMD3(0, 0, -1.3), width: portal?.width ?? 1,
                    aspect: Float((portal?.size.width ?? 1) / max(portal?.size.height ?? 1, 1)),
                    stabilization: portal?.stabilization ?? 0)
            }
        }
        return follow.hasPose ? move(from: anchor, to: follow.head) : anchor
    }

    /// Reparents the HUD's parts when the one they hang from changes.
    @MainActor
    private func move(from old: Entity, to new: Entity) -> Entity {
        for child in Array(old.children) where child.name.hasPrefix("rave.hud.") {
            new.addChild(child)
        }
        return new
    }

    /// The viewer, and under it one row laid out like a visionOS window's bar
    /// and the cinema HUD's (Hypnos): the white grab bar in the middle, the
    /// owner's control (`barControl`, else the size) on its left, Recenter and
    /// Window as round buttons on its right. The grab bar used to sit above
    /// the viewer and the buttons in a glass bar of their own, unlike the
    /// video HUD (user, 2026-11-14).
    private func hudContent(_ portal: RAVEViewerHUDPortal) -> some View {
        let barShown = !portal.chromeFollowsControls || portal.controls?.visible != false
        return VStack(spacing: 12) {
            ViewerHUDMount(portal: portal)
                .frame(width: portal.size.width, height: portal.size.height)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.contentSpace)) } action: { mountFrame = $0 }
            HStack(spacing: 20) {
                Group {
                    if let control = portal.barControl {
                        control
                    } else {
                        Slider(value: Binding(get: { Double(portal.width) }, set: { portal.width = Float($0) }), in: 0.4...1.8)
                            .frame(width: 180)
                            .accessibilityLabel("HUD size")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .glassBackgroundEffect(in: Capsule())
                .frame(maxWidth: .infinity, alignment: .trailing)
                moveHandle(portal)
                HStack(spacing: 12) {
                    // Straight ahead at the distance it has, as the cinema HUD's Recenter.
                    Button("Recenter", systemImage: "scope") { portal.offset = SIMD3(0, 0, portal.offset.z) }
                    Button("Return to Window", systemImage: "macwindow") {
                        Task { await portal.returnToWindow(dismiss: dismissSpace) }
                    }
                    .keyboardShortcut(.escape, modifiers: [])
                    .accessibilityIdentifier("rave.hud.return")
                    .disabled(portal.isChangingPresentation)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: portal.size.width)
            .opacity(barShown ? 1 : 0)
            .allowsHitTesting(barShown)
            .animation(.easeInOut(duration: 0.25), value: barShown)
        }
        .coordinateSpace(.named(Self.contentSpace))
        .onGeometryChange(for: CGSize.self) { $0.size } action: { contentSize = $0 }
    }

    /// The grab bar: drags the HUD across the view and, as the cinema HUD's
    /// does, nearer or further (0.5 to 3 m). Hidden by `showsMoveHandle`
    /// without giving up its place, so the row doesn't shift.
    private func moveHandle(_ portal: RAVEViewerHUDPortal) -> some View {
        Capsule().fill(.white.opacity(0.8))
            .frame(width: 180, height: 14)
            .padding(.vertical, 16)
            .contentShape(.rect)
            .accessibilityLabel("Move HUD")
            .gesture(DragGesture().onChanged { value in
                if dragOrigin == nil { dragOrigin = portal.offset }
                guard let origin = dragOrigin else { return }
                let scale = portal.width / Float(max(portal.size.width, 1))
                let move = value.translation3D
                portal.offset.x = min(0.6, max(-0.6, origin.x + Float(move.x) * scale))
                portal.offset.y = min(0.5, max(-0.5, origin.y - Float(move.y) * scale))
                portal.offset.z = min(-0.5, max(-3, origin.z + Float(move.z) * scale))
            }.onEnded { _ in dragOrigin = nil })
            .opacity(portal.showsMoveHandle ? 1 : 0)
            .allowsHitTesting(portal.showsMoveHandle)
    }

    /// Hangs an open panel over the right of the viewer, 2 cm in front of it,
    /// its right edge on the screen's, sized by angle
    /// (`presentationPointAngle`), not by the screen's scale. The HUD follows
    /// the head, so only the eyes can reach it: beside the viewer it was too
    /// far to the right to look at (device, 2026-11-14). A sibling of the
    /// screen, whose own bounds set its scale.
    @MainActor
    private func placePresentation(_ panel: Entity, _ portal: RAVEViewerHUDPortal, head: Entity,
                                   screen: Entity, bounds: BoundingBox) {
        if panel.parent !== head {
            panel.removeFromParent()
            head.addChild(panel)
        }
        panel.isEnabled = portal.presentation.isPresented
        guard portal.presentation.isPresented, contentSize.width > 0, bounds.extents.x > 0 else { return }
        // An attachment's own metres per point, before any scale.
        let metresPerPoint = bounds.extents.x / Float(contentSize.width)
        let scale = screen.scale.x
        let distance = max(0.3, simd_length(screen.position))
        let panelScale = distance * portal.presentationPointAngle / metresPerPoint
        let halfWidth = Float(Self.presentationWidth) / 2 * metresPerPoint * panelScale
        panel.scale = SIMD3(repeating: panelScale)
        panel.position = screen.position + SIMD3<Float>(
            bounds.max.x * scale - halfWidth,
            bounds.center.y * scale,
            0.02)
    }

    /// Puts the portal's lent content over the viewer's area of the
    /// attachment, at the screen's scale, and lets its owner fit it there.
    @MainActor
    private func placeSpatialContent(_ portal: RAVEViewerHUDPortal, in spatial: Entity, tap: Entity, screen: Entity, bounds: BoundingBox) {
        let lent = portal.spatialContent
        for child in Array(spatial.children) where child !== lent { child.removeFromParent() }
        tap.isEnabled = false
        guard let lent, contentSize.width > 0, mountFrame.width > 0, bounds.extents.x > 0 else { return }
        if lent.parent !== spatial {
            lent.removeFromParent()
            spatial.addChild(lent)
        }
        // The attachment's local metres span its whole content, leading edge
        // at bounds.min.x and top at bounds.max.y.
        let metresPerPoint = bounds.extents.x / Float(contentSize.width)
        let centre = SIMD3<Float>(
            bounds.min.x + Float(mountFrame.midX) * metresPerPoint,
            bounds.max.y - Float(mountFrame.midY) * metresPerPoint,
            bounds.center.z
        )
        spatial.position = screen.position + screen.scale * centre
        spatial.scale = screen.scale
        let box = SIMD2(Float(mountFrame.width), Float(mountFrame.height)) * metresPerPoint
        portal.fitSpatialContent?(lent, box)
        tap.position = spatial.position - SIMD3(0, 0, 0.005)
        tap.components.set(CollisionComponent(shapes: [.generateBox(size: SIMD3(box.x * screen.scale.x, box.y * screen.scale.y, 0.001))]))
        tap.isEnabled = portal.onSpatialContentTap != nil
    }
}

public struct RAVEViewerHUDButton: View {
    @Environment(\.raveViewerHUD) private var portal
    @Environment(\.openImmersiveSpace) private var openSpace
    public init() {}
    public var body: some View {
        if let portal, !portal.isInHUD {
            Button {
                Task { await portal.present(open: portal.openSpace ?? openSpace) }
            } label: {
                Label("HUD", systemImage: "vision.pro")
            }
            .accessibilityIdentifier("rave.hud.enter")
            .disabled(portal.isChangingPresentation)
            .help("Show this viewer in a head-following HUD")
            .alert("HUD Unavailable", isPresented: Binding(get: { portal.error != nil }, set: { if !$0 { portal.error = nil } })) {
                Button("OK") { portal.error = nil }
            } message: { Text(portal.error ?? "") }
        }
    }
}

private struct HUDControlsValue: Equatable {
    let identity = UUID()
    let view: AnyView
    let visible: Bool
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }
}

/// What a control in the HUD presented, drawn in its own attachment.
private struct HUDPresentationPanel: View {
    let presentation: RAVEImmersivePlayerPresentation
    var body: some View {
        if let content = presentation.content {
            content
                .padding(16)
                .frame(width: ViewerHUDSpace.presentationWidth)
                .fixedSize(horizontal: false, vertical: true)
                .glassBackgroundEffect()
        }
    }
}

private struct HUDControlsKey: PreferenceKey {
    static var defaultValue: HUDControlsValue? { nil }
    static func reduce(value: inout HUDControlsValue?, nextValue: () -> HUDControlsValue?) {
        if let next = nextValue() { value = next }
    }
}

private struct ViewerControls<Controls: View>: ViewModifier {
    @Environment(\.raveViewerHUD) private var portal
    let visible: Bool
    let controls: Controls
    func body(content: Content) -> some View {
        content
            .preference(key: HUDControlsKey.self, value: HUDControlsValue(view: AnyView(controls), visible: visible))
            .overlay(alignment: .bottom) {
                if let portal, portal.isInHUD, visible {
                    controls
                        // Their popovers go to the HUD's own panel (`presentation`).
                        .environment(\.raveImmersivePlayerPresentation, portal.presentation)
                        .coordinateSpace(.named(RAVEImmersivePlayerPresentation.coordinateSpace))
                        .padding(.bottom, 12)
                }
            }
    }
}

extension View {
    /// The same controls float below a window and sit inside the HUD attachment.
    public func raveViewerHUDWindow() -> some View { RAVEViewerHUDWindow { self } }

    public func raveViewerControls<Controls: View>(visible: Bool, @ViewBuilder controls: () -> Controls) -> some View {
        modifier(ViewerControls(visible: visible, controls: controls()))
    }
}
#endif
