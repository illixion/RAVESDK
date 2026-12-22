/*
 RAVEBrowser — one tab: a WKWebView with the quirk handling every app that
 shows web pages runs into, and a seam for what the app does to its pages.

 Raven's `BrowserTab`, split 2026-10-17 into this generic core and Raven's own
 features (`RAVEPageFeature`). The rationale below is Raven's, measured there.

 **A tab owns its WKWebView for its whole life.** That is the single most
 important thing in this file, and it is the pattern Spatial Stash's
 `WebPageWindowModel` established for a different reason: a WebView whose
 lifetime is tied to SwiftUI view identity gets torn down and rebuilt whenever
 the view tree churns, losing scroll position, form state, logins and any
 in-page JS. In a pinned-page app that meant a dashboard reloading when you
 looked away. In a browser it would mean **switching tabs reloads the page**,
 which is not a browser. Show it with `RAVEWebViewHost`, which creates nothing
 and only re-parents whichever web view is current.

 What is deliberately *not* copied from that prior art: the interaction gate.
 Spatial Stash blocks input on a pinned page because visionOS paints gaze-hover
 highlights inside web content and that is distracting on a page used as
 decoration. A browser is the opposite — it is the thing the user is looking
 at, and the highlights are how they know what they are about to click.

 **A tab owns its WKWebView for its whole life — but not necessarily the same
 one.** The sentence above is about view-tree churn, and it still holds: nothing
 SwiftUI does can cost a tab its page. What a tab *does* give up, deliberately,
 is a web view nobody has looked at for half an hour, or one the system is
 under pressure to reclaim (`RAVETabHibernation`). Hibernating archives
 `interactionState`, drops the `WKWebView` — which is what ends its content
 process, the only part of a tab that costs hundreds of megabytes — and builds
 a fresh one on selection, restoring the back/forward list and scroll position
 while the page itself refetches. To the user that is a tab that reloads when
 they come back to it, which is what Safari does and what Raven's jetsam
 report from 2026-09-21 says it should have been doing.

 Three things make that cheap rather than a rebuild of the world:

 - **The `WKUserContentController` is the tab's, not the web view's.** Every
   user script and every feature's message handler is registered on it once,
   at birth, and each new web view is configured with that same controller. So
   hibernation is not a re-injection.
 - **The features outlive the web view.** Each holds it weakly and is handed
   the new one through `attach(to:)`, so they stay the same objects and
   nothing in the app's UI has to know this happened.
 - **A hibernated tab still answers for itself.** `url` and `title` are the
   tab's own state, so a tab chip reads normally and an address bar is right
   before a single byte is fetched — which is also what makes restoring a
   window's tabs lazily possible: a restored tab is simply born hibernated.

 **A same-document navigation fires no navigation-delegate callback** — no
 provisional start, no commit, no finish — so a tab that syncs only from the
 delegate shows the address the document was first loaded with forever. On an
 SPA that is most of the addresses the user ever wants: every YouTube video
 after the first is a `pushState`, and Raven's bar sat on `youtube.com` with no
 way to copy the real link. Hence the KVO on `url`, `title`, `canGoBack`,
 `canGoForward` and `estimatedProgress`; the delegate stays for what KVO
 cannot see (load start and finish, errors, process deaths).
 */

#if canImport(WebKit)
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import Foundation
import Observation
import RAVECamera
import Security
import WebKit

@MainActor
@Observable
public final class RAVEBrowserTab: Identifiable {
    public let id: UUID

    /// Which browser a tab says it is, and the layout it asks sites for.
    public enum Identity: Sendable {
        /// Desktop Safari everywhere: what an app that drives or decorates
        /// with a page wants, and what a headset wants.
        case desktop
        /// What Safari on this device does: the phone's mobile site on an
        /// iPhone, the desktop one elsewhere, and `prefersDesktopSite` to
        /// switch a phone tab over. Also turns on element fullscreen, which a
        /// web view has off.
        case platform
    }

    /// What a tab restored from a previous launch knows before it has a page.
    public struct Snapshot: Equatable, Sendable {
        public var url: URL?
        public var title: String

        public init(url: URL?, title: String = "") {
            self.url = url
            self.title = title
        }
    }

    // MARK: - Observable page state

    public private(set) var title: String = ""
    public private(set) var url: URL?
    public private(set) var isLoading = false
    public private(set) var canGoBack = false
    public private(set) var canGoForward = false
    /// 0...1 while loading. WebKit's estimate is coarse but monotonic, which is
    /// all a progress bar needs.
    public private(set) var progress: Double = 0
    /// Set when a navigation fails, cleared when the next one starts.
    public private(set) var loadError: String?
    /// WebKit's own account of whether this page holds a camera or a
    /// microphone — the only signal that sees a capture WebKit muted without
    /// telling the page. `.none` while there is no page.
    public private(set) var cameraCaptureState: WKMediaCaptureState = .none
    public private(set) var microphoneCaptureState: WKMediaCaptureState = .none

    /// What an address bar shows for this tab while it is not being edited.
    public var displayURL: String { url.map(RAVEAddressInput.displayText) ?? "" }

    /// A tab with no page yet — a freshly opened one, before its first load.
    public var isBlank: Bool { url == nil && !isLoading }

    /// The page, or nil while this tab is hibernated (and before the first
    /// wake of a tab restored from a previous launch).
    ///
    /// Observed: a tab that wakes builds a *different* `WKWebView`, and the
    /// view showing it has to hear about that. Read it in a view's body and
    /// hand it to `RAVEWebViewHost`, so the swap is an ordinary SwiftUI update.
    public private(set) var webView: WKWebView?

    /// Every user script and every feature's message handler lives here, added
    /// once at birth and shared by each `WKWebView` this tab builds — see the
    /// header. Also where an app's compiled content rule lists belong, so
    /// they too survive a hibernation.
    @ObservationIgnored public let controller: WKUserContentController

    /// Fixed at creation: a `WKWebView` cannot change its data store, so
    /// neither can a tab. Kept because every web view this tab builds needs it.
    @ObservationIgnored public let dataStore: WKWebsiteDataStore

    /// The app's features, in the order their scripts were installed.
    @ObservationIgnored public let features: [any RAVEPageFeature]

    /// The page's iframes, for `RAVEPageDriver`: installed on every tab ahead
    /// of the app's features. It runs only in the driver's own content world,
    /// which no page can see, so it perturbs nothing a site could notice.
    @ObservationIgnored public let frames = RAVEPageFrames()

    // MARK: - Hooks for the app

    /// The page asked for a new tab (`target="_blank"`, `window.open`). Whoever
    /// owns the tab list decides; with no hook the link opens in place, since a
    /// web view that returns no new view silently drops it.
    @ObservationIgnored public var onOpenInNewTab: ((URL) -> Void)?
    /// `url` changed — link clicks and same-document navigations included,
    /// which no navigation-delegate callback sees. `sameDocument` is true for a
    /// `pushState`-style change with no load in flight. Nothing may assume it
    /// is rare: an SPA rewrites its address continuously.
    @ObservationIgnored public var onURLChanged: ((_ sameDocument: Bool) -> Void)?
    /// A navigation started, after the features heard `pageWillNavigate()`.
    @ObservationIgnored public var onLoadStarted: (() -> Void)?
    /// A navigation finished (Raven records history here).
    @ObservationIgnored public var onLoadFinished: (() -> Void)?
    /// The content process died, before the tab reloads or owes the reload.
    @ObservationIgnored public var onContentProcessTerminated: (() -> Void)?
    /// `cameraCaptureState` or `microphoneCaptureState` changed.
    @ObservationIgnored public var onCaptureStateChanged: (() -> Void)?
    /// A page asked for the camera or the microphone. Nil answers `.prompt`:
    /// WebKit's own permission UI, which is what a browser should do, since
    /// the site asking is whatever the user navigated to and deciding on their
    /// behalf would hand any page the camera silently.
    @ObservationIgnored public var mediaCapturePermission: ((
        _ origin: WKSecurityOrigin, _ type: WKMediaCaptureType
    ) -> WKPermissionDecision)?

    /// Certificates this tab accepts although the system does not trust them
    /// (see `RAVECertificateTrust.swift`). Nil, the default, accepts none: a
    /// self-signed host fails to load, as in every browser.
    @ObservationIgnored public var certificateExceptions: RAVECertificateExceptions?
    /// The newest untrusted certificate seen per `host:port`, kept so a load
    /// that failed on one can say which and offer it for an exception.
    @ObservationIgnored private var certificateProblems: [String: RAVECertificateProblem] = [:]
    /// The address the last failed navigation was for.
    public private(set) var failedURL: URL?

    /// Why the last navigation failed, if it failed on a certificate the
    /// system does not trust. Nil for any other failure, and for a
    /// certificate problem on something other than the page itself (an ad
    /// host's subresource): only a load that failed *on this host* counts.
    public var untrustedCertificate: RAVECertificateProblem? {
        guard loadError != nil, let host = failedURL?.host?.lowercased() else { return nil }
        let port = failedURL?.port ?? (failedURL?.scheme?.lowercased() == "http" ? 80 : 443)
        return certificateProblems[RAVECertificateExceptions.address(host: host, port: port)]
    }

    /// A reason the app is holding this tab awake (Raven: its assistant is
    /// driving the page), or nil.
    public var hibernationHold: String?

    /// Where a download is saved when no feature decides it, or nil for no
    /// downloads at all — what a web view does on its own, where a response
    /// it cannot show simply fails to load. Raven for Mac sets `~/Downloads`.
    @ObservationIgnored public var downloadDirectory: URL?
    /// A download ended, saved at `file` or failed with a message — after the
    /// features heard it. For the app's own downloads list.
    @ObservationIgnored public var onDownloadEnded: ((_ download: RAVEPageDownload, _ file: URL?, _ error: String?) -> Void)?

    // MARK: - A browser's hooks

    /// A link or redirect to a scheme a web view cannot show (`tel:`,
    /// `mailto:`, `maps:`, an app's own). Nil leaves it to WebKit, which
    /// fails to load it.
    @ObservationIgnored public var externalURLHandler: ((URL) -> Void)?

    /// A server asked for a name and password (HTTP Basic, Digest, NTLM).
    /// Nil, or a nil answer, shows the server's refusal page.
    @ObservationIgnored public var credentialPrompt: ((
        _ space: URLProtectionSpace, _ previousFailures: Int
    ) async -> URLCredential?)?

    /// The page called `window.open` or a link targets a new window. Build a
    /// tab with `adopting:` this configuration and return its web view, and
    /// the two pages stay connected (`window.opener`, `postMessage`), which
    /// sign-in pop-ups need. Nil, or a nil answer, falls back to
    /// `onOpenInNewTab` with only the address.
    @ObservationIgnored public var onOpenPopup: ((WKWebViewConfiguration, URL?) -> WKWebView?)?

    /// The page called `window.close()` on a window it may close.
    @ObservationIgnored public var onCloseRequested: (() -> Void)?

    #if os(iOS)
    /// The menu for a long press on a link. Nil (the default) leaves WebKit's
    /// own menu in place.
    @ObservationIgnored public var linkContextMenu: ((URL) -> UIContextMenuConfiguration?)? {
        didSet {
            delegate.linkContextMenu = linkContextMenu
            // WebKit asks what its delegate implements once, when it is set.
            webView?.uiDelegate = nil
            webView?.uiDelegate = delegate
        }
    }
    #endif

    /// A `.platform` tab asking for the desktop site. Reloads the page.
    public var prefersDesktopSite = false {
        didSet {
            guard prefersDesktopSite != oldValue, identity == .platform else { return }
            delegate.wantsDesktopSite = prefersDesktopSite
            webView?.customUserAgent = prefersDesktopSite ? Self.desktopUserAgent : nil
            reload()
        }
    }

    // MARK: - Lifecycle state

    /// No web view and no content process — see the header.
    public private(set) var isHibernated: Bool

    /// Whether this tab is on screen, as its app reports it (`setVisible`). A
    /// visible tab is never hibernated, and becoming visible is what wakes one.
    public private(set) var isVisible = false

    /// When this tab was last on screen — the clock hibernation runs on. A tab
    /// is born hidden (an app makes it visible a moment later if it is the one
    /// being opened), so this starts set rather than nil.
    @ObservationIgnored public private(set) var hiddenSince: Date? = Date()

    @ObservationIgnored private let delegate = Delegate()
    @ObservationIgnored private let userAgentTail: String?
    @ObservationIgnored private let identity: Identity
    /// The configuration WebKit handed over for a pop-up, used for the first
    /// web view only.
    @ObservationIgnored private var adoptedConfiguration: WKWebViewConfiguration?
    @ObservationIgnored private let isInspectable: Bool
    /// KVO on the web view's own properties — see the header for why it is not
    /// merely a convenience over the navigation delegate.
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    /// `WKWebView.interactionState` as of the last hibernation: the
    /// back/forward list and scroll position, handed back to the web view
    /// built on wake. Held in memory only — persisting an opaque blob of
    /// unbounded size that WebKit may stop accepting across OS versions is a
    /// different bargain from minutes of it under one OS build.
    @ObservationIgnored private var archivedInteractionState: Any?
    /// The content process died while this tab was not on screen, so the
    /// reload is owed rather than done — see `contentProcessTerminated`.
    @ObservationIgnored private var needsReload = false
    /// Set by `close()`, so a torn-down tab still held briefly by something
    /// (the hibernator's weak list, an animation) is never revived.
    @ObservationIgnored private var isClosed = false

    /// Appended to WKWebView's default user agent to complete it into Safari's.
    ///
    /// The default ends `… AppleWebKit/605.1.15 (KHTML, like Gecko)`; Safari's
    /// continues `Version/<major>.0 Safari/605.1.15`, and that tail is the whole
    /// difference. Without it the UA names no browser at all, which is how
    /// Google Meet arrives at "your browser doesn't support Meet" for an engine
    /// that is literally Safari's — its capability report shows nothing
    /// functionally missing. `605.1.15` is WebKit's own build number, static
    /// across every Apple platform and not a version to keep current.
    ///
    /// The Safari version is taken from the OS major version because Apple
    /// aligned them at 26, so this tracks OS updates instead of rotting into an
    /// implausibly old claim. If that alignment ever breaks the number goes
    /// slightly wrong in the harmless direction: sniffers threshold on a
    /// minimum, and the name is what they actually key on.
    ///
    /// This is claiming an identity, not just quieting a gate: sites hand the
    /// tab their Safari code paths, which is the intent, because it runs the
    /// engine those paths were written for.
    nonisolated public static var safariUserAgentTail: String {
        "Version/\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion).0 Safari/605.1.15"
    }

    /// Safari on this device: `safariUserAgentTail`, except on a phone, where
    /// the tail also carries the `Mobile` token sites key their layout on.
    public static var deviceSafariUserAgentTail: String {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone {
            return "Version/\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion).0 Mobile/15E148 Safari/604.1"
        }
        #endif
        return safariUserAgentTail
    }

    nonisolated static var desktopUserAgent: String {
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) " + safariUserAgentTail
    }

    deinit { RAVELiveObjects.release("RAVEBrowserTab") }

    /// - Parameters:
    ///   - dataStore: a profile's store (`RAVEBrowserProfile.dataStore`), or
    ///     `.nonPersistent()` for a page that keeps nothing. Shared across
    ///     every tab of a profile, so a login in one tab is a login in all.
    ///   - features: installed in this order, which is the script order — see
    ///     `RAVEPageFeature`. Build them first and keep the references you need.
    ///   - restoring: a tab coming back from a previous launch. It is born
    ///     hibernated — knowing its address and title but holding no web view
    ///     and no content process — and loads the first time it is shown.
    ///     Restoring fifteen tabs must not mean launching fifteen content
    ///     processes, which is exactly what it used to mean in Raven.
    ///   - hibernation: the sweeper that may take this tab's page while it is
    ///     hidden (`.shared`), or nil for a tab that is never hibernated by
    ///     anyone but its app. Only for an app that reports `setVisible`.
    ///   - identity: see `Identity`.
    ///   - adopting: the configuration from `onOpenPopup`, for the pop-up's tab.
    ///   - userAgentTail: appended to WebKit's user agent; nil leaves it alone.
    ///     A `.platform` tab left at the default sends this device's Safari.
    ///   - isInspectable: from a paired Mac's Safari (Develop menu). The
    ///     instrument that cracked Meet's join-page stall in Raven — a live
    ///     console into the real page beats a build-log-rejoin loop by an order
    ///     of magnitude — so it defaults on, in Release too.
    public init(
        id: UUID = UUID(),
        dataStore: WKWebsiteDataStore,
        features: [any RAVEPageFeature] = [],
        restoring: Snapshot? = nil,
        hibernation: RAVETabHibernation? = nil,
        identity: Identity = .desktop,
        adopting configuration: WKWebViewConfiguration? = nil,
        userAgentTail: String? = RAVEBrowserTab.safariUserAgentTail,
        isInspectable: Bool = true
    ) {
        RAVELiveObjects.retain("RAVEBrowserTab")
        self.id = id
        self.dataStore = dataStore
        self.features = features
        self.identity = identity
        self.adoptedConfiguration = configuration
        self.userAgentTail = identity == .platform && userAgentTail == Self.safariUserAgentTail
            ? Self.deviceSafariUserAgentTail : userAgentTail
        self.isInspectable = isInspectable
        self.isHibernated = restoring != nil
        self.url = restoring?.url
        self.title = restoring?.title ?? ""
        let controller = WKUserContentController()
        self.controller = controller

        // In the app's order, once. See `RAVEPageFeature` for why the order is
        // the app's to write down.
        frames.install(on: controller)
        for feature in features { feature.install(on: controller) }

        delegate.onNavigationStateChanged = { [weak self] in
            guard let self else { return }
            syncFromWebView()
            // A navigation that ended without finishing or failing.
            if isLoading, webView?.isLoading == false {
                isLoading = false
                progress = 0
            }
        }
        delegate.onLoadStarted = { [weak self] in self?.loadStarted() }
        delegate.onLoadFinished = { [weak self] in
            guard let self else { return }
            isLoading = false
            progress = 0
            syncFromWebView()
            onLoadFinished?()
        }
        delegate.onLoadFailed = { [weak self] message, url in
            guard let self else { return }
            isLoading = false
            progress = 0
            loadError = message
            failedURL = url
            syncFromWebView()
        }
        delegate.isCertificateTrusted = { [weak self] problem in
            self?.certificateExceptions?.isTrusted(problem) == true
        }
        delegate.onCertificateProblem = { [weak self] problem in
            self?.certificateProblems[problem.address] = problem
        }
        delegate.onOpenInNewTab = { [weak self] url in
            guard let self else { return }
            for handler in eventHandlers { handler.openedWindow(url) }
            if let onOpenInNewTab { onOpenInNewTab(url) } else { webView?.load(URLRequest(url: url)) }
        }
        delegate.onContentProcessTerminated = { [weak self] in self?.contentProcessTerminated() }
        delegate.openExternal = { [weak self] url in
            guard let handler = self?.externalURLHandler else { return false }
            handler(url)
            return true
        }
        delegate.credential = { [weak self] space, failures in
            await self?.credentialPrompt?(space, failures)
        }
        delegate.asksForCredentials = { [weak self] in self?.credentialPrompt != nil }
        delegate.openPopup = { [weak self] configuration, url in
            guard let self, let child = onOpenPopup?(configuration, url) else { return nil }
            for handler in eventHandlers { if let url { handler.openedWindow(url) } }
            return child
        }
        delegate.onCloseRequested = { [weak self] in self?.onCloseRequested?() }
        delegate.mediaCapturePermission = { [weak self] origin, type in
            self?.mediaCapturePermission?(origin, type) ?? .prompt
        }
        delegate.answerDialog = { [weak self] dialog, webView in
            await self?.answer(dialog, in: webView) ?? Self.defaultAnswer(dialog)
        }
        delegate.canDownload = { [weak self] in
            guard let self else { return false }
            return downloadDirectory != nil || !eventHandlers.isEmpty
        }
        delegate.onResponse = { [weak self] response in
            for handler in self?.eventHandlers ?? [] { handler.received(response) }
        }
        delegate.downloads.decide = { [weak self] download in
            self?.decision(for: download) ?? .cancel
        }
        delegate.downloads.ended = { [weak self] download, file, error in
            guard let self else { return }
            for handler in eventHandlers { handler.downloadEnded(download, file: file, error: error) }
            onDownloadEnded?(download, file, error)
        }
        #if os(macOS)
        delegate.chooseFiles = { [weak self] request, webView in
            await self?.choose(request, in: webView)
        }
        #endif

        // A restored tab has no page until it is shown; everything above this
        // line is what it *does* have, which is why a chip and an address bar
        // read correctly in the meantime.
        if restoring == nil { buildPage() }
        // Weakly held, so this is not a reason for a tab to stay alive.
        hibernation?.register(self)
    }

    /// Builds this tab's `WKWebView` and everything that hangs off one, and
    /// hands it to the features. Called at birth for an ordinary tab, and again
    /// on every wake — the controller, the features and the delegate are the
    /// tab's, so this really is only the view and its wiring.
    private func buildPage() {
        // A pop-up's page has to be built on the configuration WebKit handed
        // over, which already names its opener's data store.
        let adopted = adoptedConfiguration
        adoptedConfiguration = nil
        let configuration = adopted ?? WKWebViewConfiguration()
        if adopted == nil { configuration.websiteDataStore = dataStore }
        // The one controller this tab ever has: its user scripts and every
        // feature's message handler are already on it.
        configuration.userContentController = controller
        #if !os(macOS)
        configuration.allowsInlineMediaPlayback = true
        #endif
        // Raven lifts frames out of a playing <video>; a gesture requirement
        // would mean that extraction could never start itself, and a call
        // page's remote tiles would wait for a tap.
        configuration.mediaTypesRequiringUserActionForPlayback = []
        // `.desktop` deliberately. It does *not* change the user agent on
        // visionOS — `.recommended` reports the same "Intel Mac OS X" string,
        // measured — so this is about layout hints, not UA sniffing.
        configuration.defaultWebpagePreferences.preferredContentMode = identity == .desktop ? .desktop : .recommended
        if identity == .platform { configuration.preferences.isElementFullscreenEnabled = true }
        // Appended rather than replacing the whole UA via `customUserAgent`, so
        // the platform and WebKit build stay whatever WebKit says they are and
        // keep tracking OS updates on their own.
        if let userAgentTail { configuration.applicationNameForUserAgent = userAgentTail }

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isInspectable = isInspectable
        if identity == .platform, prefersDesktopSite { webView.customUserAgent = Self.desktopUserAgent }
        webView.navigationDelegate = delegate
        webView.uiDelegate = delegate
        webView.allowsBackForwardNavigationGestures = true
        #if canImport(UIKit)
        // Let the page's own background show; a browser should look like the
        // site, not like the app.
        webView.isOpaque = true
        // The system find bar (`presentFind()` below) — its own UIKit chrome,
        // already gaze/pinch-tuned, so there is no SwiftUI overlay to build.
        webView.isFindInteractionEnabled = true
        #endif

        for feature in features { feature.attach(to: webView) }

        observations = [
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] webView, _ in
                MainActor.assumeIsolated { self?.progress = webView.estimatedProgress }
            },
            webView.observe(\.url, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.handleURLChanged() }
            },
            webView.observe(\.title, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.syncFromWebView() }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.syncFromWebView() }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.syncFromWebView() }
            },
            // Capture state is WebKit's own account of whether this page holds
            // a camera or a microphone, and it is the only signal that sees a
            // microphone WebKit muted without telling the page.
            webView.observe(\.microphoneCaptureState, options: [.new]) { [weak self] webView, _ in
                MainActor.assumeIsolated { self?.captureStateChanged(webView) }
            },
            webView.observe(\.cameraCaptureState, options: [.new]) { [weak self] webView, _ in
                MainActor.assumeIsolated { self?.captureStateChanged(webView) }
            },
        ]

        self.webView = webView
    }

    private func captureStateChanged(_ webView: WKWebView) {
        cameraCaptureState = webView.cameraCaptureState
        microphoneCaptureState = webView.microphoneCaptureState
        onCaptureStateChanged?()
    }

    /// Tear down eagerly rather than waiting for ARC: a live WKWebView keeps a
    /// content process alive, and a window closed with ten tabs open should
    /// give those back immediately.
    public func close() {
        // `unloading:` is what gives a live call its `pagehide` — and there
        // must be no `stopLoading()` after it. The full story is on
        // `releasePage(unloading:)`, which hibernation shares.
        isClosed = true
        releasePage(unloading: true)
        // The controller retains every feature's message handler, so each
        // has to be removed explicitly or the tab's teardown leaks the chain.
        frames.close()
        for feature in features { feature.close() }
        onOpenInNewTab = nil
        onURLChanged = nil
        onLoadStarted = nil
        onLoadFinished = nil
        onContentProcessTerminated = nil
        onCaptureStateChanged = nil
        externalURLHandler = nil
        credentialPrompt = nil
        onOpenPopup = nil
        onCloseRequested = nil
        #if os(iOS)
        delegate.linkContextMenu = nil
        #endif
    }

    // MARK: - Hibernation

    /// Drop this tab's web view — and with it the content process that is the
    /// only expensive thing about a tab nobody is looking at — keeping enough
    /// to put it back: the address, the title, and `interactionState` for the
    /// back/forward list and scroll position. `RAVETabHibernation` decides
    /// when; this decides whether, because the answer can change between the
    /// sweep and the call.
    ///
    /// Waking is `setVisible(true)`. Nothing wakes a tab to keep it warm —
    /// that would be the whole point, undone.
    @discardableResult
    public func hibernate(reason: String) -> Bool {
        guard !isHibernated, !isClosed, let webView else { return false }
        if let blocker = hibernationBlocker {
            RAVEBrowserLog.browser.info("""
            not hibernating \(self.host, privacy: .private(mask: .hash)): \(blocker, privacy: .public)
            """)
            return false
        }

        // Before anything navigates: this has to be the state of the page the
        // user left, not of the about:blank below.
        archivedInteractionState = webView.interactionState
        // Whatever the features know is about to stop being true — the frame
        // tokens they hold belong to a document that is going away, which is
        // exactly what this hook means everywhere else.
        frames.pageWillNavigate()
        for feature in features { feature.pageWillNavigate() }

        releasePage(unloading: true)
        isHibernated = true
        isLoading = false
        progress = 0
        canGoBack = false
        canGoForward = false
        needsReload = false
        RAVEBrowserLog.browser.info("""
        hibernated \(self.host, privacy: .private(mask: .hash)) (\(reason, privacy: .public))
        """)
        return true
    }

    /// Build a web view again and put the page back where it was. Cheap on
    /// paper and a full page load in practice — which is the trade hibernation
    /// makes, and why nothing but becoming visible triggers it.
    public func wake(reason: String) {
        resumePage(reason: reason, restoringHistory: true)
    }

    private func resumePage(reason: String, restoringHistory: Bool) {
        guard isHibernated, !isClosed, webView == nil else { return }
        isHibernated = false
        if !restoringHistory { archivedInteractionState = nil }
        buildPage()
        guard let webView else { return }

        if let state = archivedInteractionState {
            webView.interactionState = state
            archivedInteractionState = nil
        }
        RAVEBrowserLog.browser.info("""
        woke \(self.host, privacy: .private(mask: .hash)) (\(reason, privacy: .public))
        """)
        guard restoringHistory else { return }
        // Restoring an interaction state normally starts loading its current
        // item by itself. A restored tab has no state at all (only a URL), and
        // a state WebKit declines leaves nothing in the back/forward list — so
        // check rather than assume, or a woken tab sits blank forever.
        guard !webView.isLoading, webView.url == nil else { return }
        if webView.backForwardList.currentItem != nil {
            isLoading = true
            webView.reload()
        } else if let url {
            isLoading = true
            webView.load(URLRequest(url: url))
        }
    }

    /// Whether this tab is on screen. Hibernation runs off this, and so does
    /// the reload a dead content process left owed. Report a backgrounded
    /// scene as hidden, but an inactive one (a window still on screen) as
    /// visible: putting a page the wearer is reading on the hibernation clock
    /// is the one outcome this must never produce.
    public func setVisible(_ visible: Bool) {
        guard isVisible != visible else { return }
        isVisible = visible
        guard visible else {
            hiddenSince = Date()
            return
        }
        hiddenSince = nil
        if isHibernated {
            wake(reason: "shown")
        } else if needsReload {
            needsReload = false
            RAVEBrowserLog.browser.info("""
            reloading \(self.host, privacy: .private(mask: .hash)) after its content process died
            """)
            reload()
        }
    }

    /// Why this tab must not be hibernated right now, or nil if it may be.
    ///
    /// Everything here is something a hibernation would visibly break, and the
    /// list is the difference between a browser and a memory optimiser: a tab
    /// on a call, presenting, or playing audio is doing work whether or not
    /// anyone is looking at it. The features' reasons come in their order,
    /// after the app's own hold.
    public var hibernationBlocker: String? {
        if isClosed { return "closed" }
        if isVisible { return "visible" }
        if let hibernationHold { return hibernationHold }
        guard let webView else { return "no page" }
        // Nothing to restore and nothing to save: a blank tab has no content
        // process worth speaking of anyway.
        if url == nil { return "blank" }
        for feature in features {
            if let blocker = feature.hibernationBlocker { return blocker }
        }
        if webView.cameraCaptureState != .none { return "camera" }
        if webView.microphoneCaptureState != .none { return "microphone" }
        if Self.isPlayingAudio(webView) { return "playing audio" }
        return nil
    }

    /// A tab playing music in the background is the one case where "nobody is
    /// looking at it" is not the same as "nobody is using it", and WebKit has
    /// no public API for it — `_isPlayingAudio` is SPI, read by key with a
    /// `responds(to:)` guard. A WebKit that stops answering costs a music tab
    /// its page, not a crash.
    private static func isPlayingAudio(_ webView: WKWebView) -> Bool {
        let key = "_isPlayingAudio"
        guard webView.responds(to: NSSelectorFromString(key)) else { return false }
        return (webView.value(forKey: key) as? NSNumber)?.boolValue ?? false
    }

    /// Host only — a log line naming a tab should not carry its query string.
    public var host: String { url?.host() ?? url?.absoluteString ?? "blank tab" }

    /// Everything that belongs to one web view, undone. Shared by `close()`
    /// and `hibernate(reason:)`; what separates them is that the features and
    /// the controller survive a hibernation.
    ///
    /// - Parameter unloading: navigate to `about:blank` first. Deallocating a
    ///   WKWebView out from under a still-loaded document never fires
    ///   pagehide/unload, so a live WebRTC call (Meet, any getUserMedia page)
    ///   never gets the chance to run its own hangup logic and the far end
    ///   sees an abrupt ICE/DTLS timeout instead of a clean disconnect.
    ///   Navigating away first triggers that lifecycle for real, exactly as a
    ///   real browser closing a tab would.
    ///
    ///   There must be no `stopLoading()` anywhere after it. There was one, and
    ///   it canceled this exact navigation before WebKit's out-of-process
    ///   machinery necessarily got to run the old page's unload/pagehide
    ///   handlers — starting a new load already supersedes whatever was in
    ///   flight, so there was never anything left to stop. It went unnoticed
    ///   because the race usually resolved in our favor for the *active* tab
    ///   (its WebContent process is composited and prioritized); closing a
    ///   backgrounded tab — deprioritized, exactly as WebKit does to
    ///   non-visible content — lost that race far more often, which is what a
    ///   call staying live with a black frame until Meet's own timeout
    ///   actually was.
    private func releasePage(unloading: Bool) {
        guard let webView else { return }
        // Before the unload below, not after: `WKWebView.url` changes the
        // instant `load` is called, synchronously, so a live `url` observation
        // would see about:blank, write it into this tab's address and persist
        // it as the page to restore. Measured — it cost a test the URL it had
        // just loaded.
        for observation in observations { observation.invalidate() }
        observations = []
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        if unloading {
            webView.load(URLRequest(url: URL(string: "about:blank")!))
        }
        for feature in features { feature.attach(to: nil) }
        cameraCaptureState = .none
        microphoneCaptureState = .none
        // The last strong reference the tab holds: releasing it is what ends
        // the content process, which is the entire point of hibernating.
        self.webView = nil
    }

    // MARK: - Navigation

    public func load(_ url: URL) {
        loadError = nil
        self.url = url
        // A tab asked to go somewhere is a tab that needs a page — but not the
        // page it was hibernated on: restoring that history first would load a
        // document the user is navigating away from, for nothing.
        resumePage(reason: "navigating", restoringHistory: false)
        isLoading = true
        webView?.load(URLRequest(url: url))
    }

    /// Navigate to whatever the user typed — a URL if it parses as one, a
    /// search otherwise. See `RAVEAddressInput`, which is the security
    /// boundary for what an address bar may load.
    @discardableResult
    public func navigate(toTypedText text: String, searchTemplate: String) -> Bool {
        guard let url = RAVEAddressInput.resolve(text, searchTemplate: searchTemplate) else { return false }
        load(url)
        return true
    }

    public func goBack() { webView?.goBack() }
    public func goForward() { webView?.goForward() }

    public func stop() {
        webView?.stopLoading()
        isLoading = false
        progress = 0
    }

    public func reload() {
        loadError = nil
        // A hibernated tab has no page to reload; waking it *is* the reload,
        // history and all.
        if isHibernated {
            wake(reason: "reload")
            return
        }
        // A failed or never-started load leaves no history entry to reload;
        // re-request the last URL we know about instead of doing nothing.
        if webView?.url == nil, let url {
            load(url)
        } else {
            isLoading = true
            webView?.reload()
        }
    }

    #if canImport(UIKit)
    /// Presents the system find bar over the page — `UIFindInteraction`'s own
    /// UIKit chrome, not a SwiftUI overlay an app would otherwise have to build
    /// and keep gaze/pinch-tuned by hand.
    public func presentFind() {
        webView?.findInteraction?.presentFindNavigator(showingReplace: false)
    }
    #endif

    /// The page tools over this tab's current page, iframes included, or nil
    /// while it has no page. Make one per use: a hibernation builds a new web
    /// view, and a driver holds the one it was given.
    public func driver(scripting: RAVEScriptPolicy = .never) -> RAVEPageDriver? {
        webView.map { RAVEPageDriver(webView: $0, worldName: "RAVEBrowser", scripting: scripting, frames: frames) }
    }

    // MARK: - Dialogs, downloads, files

    /// The features that answer what WebKit asks (`RAVEPageEventHandler`), in
    /// their order.
    private var eventHandlers: [any RAVEPageEventHandler] {
        features.compactMap { $0 as? any RAVEPageEventHandler }
    }

    /// A feature's answer, else a browser's: on the Mac a sheet on the tab's
    /// window, elsewhere (and with no window) what WebKit does when nothing
    /// implements the dialog at all.
    private func answer(_ dialog: RAVEPageDialog, in webView: WKWebView) async -> RAVEPageDialogAnswer {
        for handler in eventHandlers {
            if let answer = await handler.answer(dialog) { return answer }
        }
        #if os(macOS)
        if let window = webView.window { return await Self.present(dialog, on: window) }
        #endif
        return Self.defaultAnswer(dialog)
    }

    /// OK for an alert, Cancel for the rest: a web view's own behaviour with no
    /// UI delegate method.
    nonisolated static func defaultAnswer(_ dialog: RAVEPageDialog) -> RAVEPageDialogAnswer {
        dialog.kind == .alert ? .accept(text: nil) : .dismiss
    }

    private func decision(for download: RAVEPageDownload) -> RAVEPageDownloadDecision {
        for handler in eventHandlers {
            if let decision = handler.decide(download) { return decision }
        }
        guard let downloadDirectory else { return .cancel }
        return .save(to: Self.unusedFile(in: downloadDirectory, named: download.suggestedFilename))
    }

    /// `name`, or `name (2)`, `name (3)`… — WebKit refuses a destination that
    /// already exists.
    public nonisolated static func unusedFile(in directory: URL, named name: String) -> URL {
        let safe = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        let base = (safe.isEmpty ? "download" : safe) as NSString
        var candidate = directory.appendingPathComponent(base as String)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let stem = base.deletingPathExtension, ext = base.pathExtension
            candidate = directory.appendingPathComponent("\(stem) (\(n))" + (ext.isEmpty ? "" : ".\(ext)"))
            n += 1
        }
        return candidate
    }

    #if os(macOS)
    private func choose(_ request: RAVEPageFileRequest, in webView: WKWebView) async -> [URL]? {
        for handler in eventHandlers {
            if let choice = await handler.choose(request) {
                if case .files(let urls) = choice { return urls }
                return nil
            }
        }
        guard let window = webView.window else { return nil }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = request.allowsMultiple
        panel.canChooseDirectories = request.allowsDirectories
        panel.canChooseFiles = true
        let response = await withCheckedContinuation { continuation in
            panel.beginSheetModal(for: window) { continuation.resume(returning: $0) }
        }
        return response == .OK ? panel.urls : nil
    }

    private static func present(_ dialog: RAVEPageDialog, on window: NSWindow) async -> RAVEPageDialogAnswer {
        let alert = NSAlert()
        alert.messageText = URL(string: dialog.url)?.host() ?? "This page"
        alert.informativeText = dialog.message
        alert.addButton(withTitle: "OK")
        if dialog.kind != .alert { alert.addButton(withTitle: "Cancel") }
        let field = NSTextField(string: dialog.defaultText ?? "")
        if dialog.kind == .prompt {
            field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
            alert.accessoryView = field
        }
        let response = await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
        }
        guard response == .alertFirstButtonReturn else { return .dismiss }
        return .accept(text: dialog.kind == .prompt ? field.stringValue : nil)
    }
    #endif

    // MARK: - Internals

    private func loadStarted() {
        isLoading = true
        loadError = nil
        failedURL = nil
        // The page being navigated away from owns everything the features
        // know about it.
        frames.pageWillNavigate()
        for feature in features { feature.pageWillNavigate() }
        onLoadStarted?()
        syncFromWebView()
    }

    /// The content process died. Reloading it here and now is wrong for a tab
    /// nobody is looking at: WebKit or jetsam just reclaimed a process
    /// precisely because memory was short, and re-spawning it immediately
    /// spends that memory again on a page with no viewer — the pressure that
    /// killed one tab then walks down the rest. Safari reloads a discarded tab
    /// when it comes back on screen, and so does this.
    private func contentProcessTerminated() {
        onContentProcessTerminated?()
        if isVisible {
            reload()
        } else {
            needsReload = true
            isLoading = false
            progress = 0
        }
    }

    /// The address changed. Computed before syncing: a change with a page and
    /// no load in flight is the SPA case, which an app handles differently —
    /// it re-asks the page rather than treating it as a new document.
    private func handleURLChanged() {
        let sameDocument = webView?.url != nil && !isLoading
        syncFromWebView()
        onURLChanged?(sameDocument)
    }

    private func syncFromWebView() {
        guard let webView else { return }
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        // Keep the last good title rather than blanking a tab strip during a
        // load — WebKit reports nil until the new document has a <title>.
        if let pageTitle = webView.title, !pageTitle.isEmpty { title = pageTitle }
        if let current = webView.url { url = current }
    }

    // MARK: - Delegate

    /// Navigation / UI delegate. A separate `NSObject` rather than the model
    /// itself, so `@Observable` never has to sit on an NSObject; it forwards
    /// everything through main-actor closures.
    ///
    /// **The closure attributes on the optional methods are load-bearing.** In
    /// Swift 6 mode the SDK types WebKit's completion handlers `@MainActor
    /// @Sendable`; implement one with a plain closure type and it becomes a
    /// *different* method that "nearly matches" the optional requirement — a
    /// warning buried in build output, no @objc exposure, never called,
    /// everything compiles and tests green. Three methods in Raven shipped that
    /// way (`decidePolicyFor navigationAction`, `navigationResponse`, and the
    /// capture-permission one). When adding any optional ObjC protocol method,
    /// copy the SDK's exact closure attributes and grep full xcodebuild output
    /// for "nearly matches"; a `responds(to:)` probe compiled with
    /// `-swift-version 6` settles any doubt (Swift 5 mode lies).
    final class Delegate: NSObject, WKNavigationDelegate, WKUIDelegate {
        var onNavigationStateChanged: (() -> Void)?
        var onLoadStarted: (() -> Void)?
        var onLoadFinished: (() -> Void)?
        /// The failure's message and the address it was for.
        var onLoadFailed: ((String, URL?) -> Void)?
        /// Whether this exact untrusted certificate was accepted for its address.
        var isCertificateTrusted: ((RAVECertificateProblem) -> Bool)?
        /// A server certificate the system rejected and nothing accepted.
        var onCertificateProblem: ((RAVECertificateProblem) -> Void)?
        var onOpenInNewTab: ((URL) -> Void)?
        var onContentProcessTerminated: (() -> Void)?
        var mediaCapturePermission: ((WKSecurityOrigin, WKMediaCaptureType) -> WKPermissionDecision)?
        var answerDialog: ((RAVEPageDialog, WKWebView) async -> RAVEPageDialogAnswer)?
        /// Whether anything would take a download; when not, a response the
        /// web view cannot show fails to load as it always did.
        var canDownload: (() -> Bool)?
        var openExternal: ((URL) -> Bool)?
        var asksForCredentials: (() -> Bool)?
        var credential: ((URLProtectionSpace, Int) async -> URLCredential?)?
        var openPopup: ((WKWebViewConfiguration, URL?) -> WKWebView?)?
        var onCloseRequested: (() -> Void)?
        var wantsDesktopSite = false
        #if os(iOS)
        var linkContextMenu: ((URL) -> UIContextMenuConfiguration?)?

        override func responds(to selector: Selector!) -> Bool {
            if selector == #selector(WKUIDelegate.webView(_:contextMenuConfigurationForElement:completionHandler:)) {
                return linkContextMenu != nil
            }
            return super.responds(to: selector)
        }

        func webView(
            _ webView: WKWebView, contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
            completionHandler: @escaping @MainActor @Sendable (UIContextMenuConfiguration?) -> Void
        ) {
            completionHandler(elementInfo.linkURL.flatMap { linkContextMenu?($0) })
        }
        #endif

        /// Schemes a web view loads or handles itself.
        static let webSchemes: Set<String> = ["http", "https", "about", "data", "blob", "file", "javascript"]
        var onResponse: ((RAVEPageResponse) -> Void)?
        #if os(macOS)
        var chooseFiles: ((RAVEPageFileRequest, WKWebView) async -> [URL]?)?
        #endif
        let downloads = Downloads()

        // MARK: Dialogs

        func webView(
            _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable () -> Void
        ) {
            let dialog = RAVEPageDialog(kind: .alert, message: message, url: frame.request.url?.absoluteString ?? "")
            Task { @MainActor in
                _ = await self.answerDialog?(dialog, webView)
                completionHandler()
            }
        }

        func webView(
            _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (Bool) -> Void
        ) {
            let dialog = RAVEPageDialog(kind: .confirm, message: message, url: frame.request.url?.absoluteString ?? "")
            Task { @MainActor in
                let answer = await self.answerDialog?(dialog, webView) ?? RAVEBrowserTab.defaultAnswer(dialog)
                if case .accept = answer { completionHandler(true) } else { completionHandler(false) }
            }
        }

        func webView(
            _ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
            initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (String?) -> Void
        ) {
            let dialog = RAVEPageDialog(kind: .prompt, message: prompt, defaultText: defaultText,
                                        url: frame.request.url?.absoluteString ?? "")
            Task { @MainActor in
                let answer = await self.answerDialog?(dialog, webView) ?? RAVEBrowserTab.defaultAnswer(dialog)
                if case .accept(let text) = answer { completionHandler(text ?? defaultText ?? "") } else { completionHandler(nil) }
            }
        }

        #if os(macOS)
        /// Mac only: on iOS and visionOS, WebKit shows its own document
        /// picker unless this is implemented, and that is the better default
        /// there.
        func webView(
            _ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
            initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void
        ) {
            let request = RAVEPageFileRequest(allowsMultiple: parameters.allowsMultipleSelection,
                                              allowsDirectories: parameters.allowsDirectories)
            Task { @MainActor in completionHandler(await self.chooseFiles?(request, webView) ?? nil) }
        }
        #endif

        // MARK: Downloads

        /// A `download` link becomes a download when something would take
        /// it; everything else navigates, as with no delegate method.
        func webView(
            _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
            preferences: WKWebpagePreferences,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
        ) {
            if wantsDesktopSite { preferences.preferredContentMode = .desktop }
            if let url = navigationAction.request.url, let scheme = url.scheme?.lowercased(),
               !Self.webSchemes.contains(scheme), openExternal?(url) == true {
                decisionHandler(.cancel, preferences)
                return
            }
            decisionHandler(navigationAction.shouldPerformDownload && canDownload?() == true ? .download : .allow,
                            preferences)
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            download.delegate = downloads
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            download.delegate = downloads
        }

        final class Downloads: NSObject, WKDownloadDelegate {
            var decide: ((RAVEPageDownload) -> RAVEPageDownloadDecision)?
            var ended: ((RAVEPageDownload, URL?, String?) -> Void)?
            private var active: [ObjectIdentifier: (download: RAVEPageDownload, file: URL)] = [:]

            func download(
                _ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                completionHandler: @escaping @MainActor @Sendable (URL?) -> Void
            ) {
                let request = RAVEPageDownload(url: response.url ?? download.originalRequest?.url,
                                               suggestedFilename: suggestedFilename, mimeType: response.mimeType)
                switch decide?(request) ?? .cancel {
                case .save(let file):
                    active[ObjectIdentifier(download)] = (request, file)
                    RAVEBrowserLog.browser.info("download started \(request.url?.absoluteString ?? "?", privacy: .private)")
                    completionHandler(file)
                case .cancel:
                    completionHandler(nil)
                }
            }

            func downloadDidFinish(_ download: WKDownload) {
                guard let entry = active.removeValue(forKey: ObjectIdentifier(download)) else { return }
                RAVEBrowserLog.browser.info("download finished \(entry.file.lastPathComponent, privacy: .private)")
                ended?(entry.download, entry.file, nil)
            }

            func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
                guard let entry = active.removeValue(forKey: ObjectIdentifier(download)) else { return }
                RAVEBrowserLog.browser.error("download failed: \(error.raveLogCode, privacy: .public)")
                ended?(entry.download, nil, error.localizedDescription)
            }
        }

        // MARK: Navigation

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            RAVEBrowserLog.browser.info("load started \(webView.url?.absoluteString ?? "?", privacy: .private)")
            onLoadStarted?()
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            onNavigationStateChanged?()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            RAVEBrowserLog.browser.info("load finished \(webView.url?.absoluteString ?? "?", privacy: .private)")
            onLoadFinished?()
        }

        /// A page whose *document* is a 404 or a 403 still loads, still fires
        /// `didFinish`, and still reports a title — so the status code is the
        /// only place that failure is visible. Subresources do not come through
        /// here; this is the document itself.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
        ) {
            let http = navigationResponse.response as? HTTPURLResponse
            if let http, http.statusCode >= 400 {
                RAVEBrowserLog.browser.error("""
                HTTP \(http.statusCode, privacy: .public) for \
                \(http.url?.absoluteString ?? "?", privacy: .private)
                """)
            }
            onResponse?(RAVEPageResponse(url: navigationResponse.response.url, status: http?.statusCode,
                                         mimeType: navigationResponse.response.mimeType,
                                         isMainFrame: navigationResponse.isForMainFrame))
            // What the web view cannot show, or the server says to save, is a
            // download — when something would take it.
            let attachment = http?.value(forHTTPHeaderField: "Content-Disposition")?
                .lowercased().hasPrefix("attachment") == true
            if canDownload?() == true, !navigationResponse.canShowMIMEType || attachment {
                decisionHandler(.download)
                return
            }
            decisionHandler(.allow)
        }

        /// The content process died — the page goes blank with no navigation
        /// error anywhere, which is indistinguishable from "the site rendered
        /// nothing" unless it is said out loud.
        ///
        /// This is also the only hard evidence of that process running out of
        /// memory: WebKit kills a WebContent process itself past its own limit,
        /// leaving no jetsam report and no crash log. Whether to reload is the
        /// tab's call, not this delegate's: doing it here unconditionally
        /// re-spawned a process the system had just reclaimed, for a page
        /// nobody was looking at.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            RAVEBrowserLog.browser.error("""
            content process terminated for \(webView.url?.absoluteString ?? "?", privacy: .private)
            """)
            onContentProcessTerminated?()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            reportFailure(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            reportFailure(error)
        }

        /// A page asked for the camera or the microphone. The tab's
        /// `mediaCapturePermission` decides; with none, `.prompt`.
        ///
        /// This method spent its first weeks in Raven as a Swift 6 near-miss
        /// (see above) — never called, its log line never printed — and camera
        /// prompts appeared anyway. So WebKit's real default is prompting, not
        /// denying. Kept because "the page asked" belongs in the record, and
        /// because a browser should state this policy rather than inherit it.
        func webView(
            _ webView: WKWebView,
            requestMediaCapturePermissionFor origin: WKSecurityOrigin,
            initiatedByFrame frame: WKFrameInfo,
            type: WKMediaCaptureType,
            decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
        ) {
            let decision = mediaCapturePermission?(origin, type) ?? .prompt
            RAVEBrowserLog.browser.info("""
            capture requested type=\(type.rawValue, privacy: .public) \
            by \(origin.protocol, privacy: .public)://\(origin.host, privacy: .private(mask: .hash)) \
            → \(decision.rawValue, privacy: .public)
            """)
            decisionHandler(decision)
        }

        /// `target="_blank"` and `window.open` — WebKit returns no view by
        /// default, which reads as a dead link. The tab hands the URL to the
        /// app, which has somewhere to put it.
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            guard navigationAction.targetFrame == nil else { return nil }
            let url = navigationAction.request.url
            if let child = openPopup?(configuration, url) { return child }
            if let url { onOpenInNewTab?(url) }
            return nil
        }

        func webViewDidClose(_ webView: WKWebView) {
            onCloseRequested?()
        }

        private func reportFailure(_ error: any Error) {
            let nsError = error as NSError
            // Cancelled navigations are routine — a redirect, or the user
            // clicking through before the previous load settled — and are not
            // worth showing anyone.
            guard !(nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled) else {
                return
            }
            // "Frame load interrupted": the response became a download, or the
            // navigation was handed elsewhere. Nothing failed, but it is over.
            guard !(nsError.domain == "WebKitErrorDomain" && nsError.code == 102) else {
                onNavigationStateChanged?()
                return
            }
            // Domain and code alongside the message: `localizedDescription` for
            // a TLS failure and for a refused connection read almost the same,
            // and the numbers are what distinguish them.
            RAVEBrowserLog.browser.error("""
            navigation failed \(nsError.domain, privacy: .public)/\(nsError.code, privacy: .public): \
            \(nsError.localizedDescription, privacy: .private) \
            url=\(nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String ?? "?", privacy: .private)
            """)
            onLoadFailed?(nsError.localizedDescription,
                          (nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
                              ?? (nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap(URL.init(string:)))
        }

        // MARK: Server trust

        /// A server certificate the system does not trust is accepted only
        /// when the tab's exceptions hold this exact certificate for this
        /// address. Everything else — including every other kind of
        /// challenge — takes WebKit's default handling, so a tab with no
        /// exceptions behaves as if this method did not exist.
        ///
        /// The closure attributes are the SDK's; see the note on this class.
        func webView(
            _ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            let space = challenge.protectionSpace
            let passwordMethods = [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest,
                                   NSURLAuthenticationMethodNTLM]
            if passwordMethods.contains(space.authenticationMethod), asksForCredentials?() == true {
                let failures = challenge.previousFailureCount
                Task { @MainActor in
                    if let credential = await self.credential?(space, failures) {
                        completionHandler(.useCredential, credential)
                    } else {
                        completionHandler(.performDefaultHandling, nil)
                    }
                }
                return
            }
            guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            var failure: CFError?
            if SecTrustEvaluateWithError(trust, &failure) {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            guard let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            let problem = RAVECertificateProblem(
                host: space.host, port: space.port,
                fingerprint: RAVECertificateProblem.fingerprint(of: SecCertificateCopyData(leaf) as Data),
                reason: (failure as Error?)?.localizedDescription ?? "the certificate is not trusted")
            if isCertificateTrusted?(problem) == true {
                RAVEBrowserLog.browser.notice("""
                accepted pinned certificate for \(problem.address, privacy: .private) \
                sha256=\(problem.fingerprint.prefix(16), privacy: .public)…
                """)
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
            onCertificateProblem?(problem)
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
#endif
