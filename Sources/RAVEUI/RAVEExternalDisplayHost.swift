#if os(iOS)
import SwiftUI
import UIKit

/// Attach to the phone interface that supplements a connected display. Build
/// the display content from observable session state so it can update in its
/// own window. The host uses the content supplied when SwiftUI mounts it.
@available(iOS 17.0, *)
public struct RAVEExternalDisplayHost<Content: View>: UIViewControllerRepresentable {
    private let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public func makeUIViewController(context: Context) -> UIViewController {
        ExternalDisplayHostController(content: AnyView(content))
    }

    public func updateUIViewController(_ controller: UIViewController, context: Context) {}

    public static func dismantleUIViewController(_ controller: UIViewController, coordinator: ()) {
        (controller as? ExternalDisplayHostController)?.stop()
    }
}

/// Forward connecting sessions here from the app delegate on iOS 26 and
/// earlier. iOS 27 gets its scene delegate from the accessory registration.
@MainActor
public enum RAVEExternalDisplay {
    public static func configure(_ configuration: UISceneConfiguration) {
        if #unavailable(iOS 27.0), configuration.role == .windowExternalDisplayNonInteractive {
            configuration.delegateClass = ExternalDisplaySceneDelegate.self
        }
    }
}

@MainActor
private final class ExternalDisplaySource {
    let content: AnyView

    init(content: AnyView) {
        self.content = content
    }
}

private final class ExternalDisplayHostController: UIViewController {
    private let source: ExternalDisplaySource
    private var registration: AnyObject?

    init(content: AnyView) {
        source = ExternalDisplaySource(content: content)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidLoad() {
        super.viewDidLoad()
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            let configuration = UISceneConfiguration()
            configuration.delegateClass = ExternalDisplaySceneDelegate.self
            registration = registerSceneAccessory(.externalNonInteractive(
                sceneConfiguration: configuration, userInfo: source
            ))
        }
        #endif
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if #unavailable(iOS 27.0) {
            ExternalDisplaySceneDelegate.showLegacyContent(source)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if #unavailable(iOS 27.0) {
            ExternalDisplaySceneDelegate.hideLegacyContent(source)
        }
    }

    func stop() {
        #if compiler(>=6.4)
        if #available(iOS 27.0, *), let registration = registration as? UISceneAccessoryRegistration {
            unregisterSceneAccessory(registration)
            self.registration = nil
        }
        #endif
        if #unavailable(iOS 27.0) {
            ExternalDisplaySceneDelegate.hideLegacyContent(source)
        }
    }
}

@MainActor
private final class ExternalDisplaySceneDelegate: NSObject, UIWindowSceneDelegate {
    private static let legacyScenes = NSHashTable<ExternalDisplaySceneDelegate>.weakObjects()
    private static weak var legacySource: ExternalDisplaySource?

    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        window = UIWindow(windowScene: scene)
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            show(options.sceneAccessoryUserInfo as? ExternalDisplaySource)
            return
        }
        #endif
        Self.legacyScenes.add(self)
        show(Self.legacySource)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        Self.legacyScenes.remove(self)
        show(nil)
        window = nil
    }

    static func showLegacyContent(_ source: ExternalDisplaySource) {
        guard legacySource !== source else { return }
        legacySource = source
        for scene in legacyScenes.allObjects {
            scene.show(source)
        }
    }

    static func hideLegacyContent(_ source: ExternalDisplaySource) {
        guard legacySource === source else { return }
        legacySource = nil
        for scene in legacyScenes.allObjects {
            scene.show(nil)
        }
    }

    private func show(_ source: ExternalDisplaySource?) {
        guard let window else { return }
        if let source {
            window.rootViewController = UIHostingController(rootView: source.content)
            window.isHidden = false
        } else {
            window.isHidden = true
            window.rootViewController = nil
        }
    }
}
#endif
