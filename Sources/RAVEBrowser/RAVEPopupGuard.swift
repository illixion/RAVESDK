//
//  RAVEPopupGuard.swift
//  RAVEBrowser
//
//  Safari's pop-up rule for a WKWebView: a page may open a window with
//  `window.open` only while the person's click or key press is still fresh
//  (`navigator.userActivation.isActive`). Anything else — an ad script firing
//  on load, a timer, a pop-under — is refused, remembered, and offered back
//  to the person (an icon in the address bar) or the agent (a tool and an
//  event), who can open it on purpose.
//
//  Done in the page, because WebKit tells the delegate nothing about whether
//  a `window.open` came from a gesture: on macOS `createWebViewWith` sees a
//  script-opened window and a clicked one the same way.
//
//  A `target="_blank"` link is not `window.open` and is not touched: it takes
//  a click to follow, and a page that clicks its own link from script is the
//  rare case this leaves alone.
//

#if canImport(WebKit)
import Foundation
import Observation
import WebKit

@MainActor
@Observable
public final class RAVEPopupGuard: RAVEPageFeature {
    /// A window the page tried to open without a gesture.
    public struct Popup: Identifiable, Sendable, Equatable {
        public let id: Int
        /// Where it would have gone. Nil for a blank window the page meant to
        /// fill in afterwards, which there is nothing to open.
        public let url: URL?
        /// The document that asked.
        public let source: String
        public let time: Date
    }

    /// What this document tried to open, oldest first. Cleared by the next
    /// navigation, as Safari does.
    public private(set) var blocked: [Popup] = []

    /// Opens an allowed pop-up. The app puts it somewhere (a tab beside the
    /// opener). Without it, `open` does nothing.
    @ObservationIgnored public var openURL: ((URL) -> Void)?
    /// A pop-up was just blocked: the agent hears it as an event.
    @ObservationIgnored public var onBlocked: ((Popup) -> Void)?

    /// Counts every blocked attempt this document, including ones past
    /// `limit` that are not listed, so a page that fires in a loop is shown
    /// as what it is.
    public private(set) var attempts = 0
    @ObservationIgnored private var nextID = 1
    @ObservationIgnored private let limit = 20
    @ObservationIgnored private let handler = Handler()
    @ObservationIgnored private weak var controller: WKUserContentController?

    public static let messageHandler = "ravePopup"

    public init() {}

    // MARK: - Acting on what was blocked

    /// Opens one blocked pop-up and takes it off the list. False when `id` is
    /// not on it, or it has no address.
    @discardableResult
    public func open(id: Int) -> Bool {
        guard let index = blocked.firstIndex(where: { $0.id == id }),
              let url = blocked[index].url else { return false }
        blocked.remove(at: index)
        openURL?(url)
        return true
    }

    /// Opens every blocked pop-up that has an address; returns how many.
    @discardableResult
    public func openAll() -> Int {
        let urls = blocked.compactMap(\.url)
        blocked = []
        for url in urls { openURL?(url) }
        return urls.count
    }

    public func dismiss() {
        blocked = []
    }

    // MARK: - RAVEPageFeature

    public func install(on controller: WKUserContentController) {
        self.controller = controller
        controller.addUserScript(WKUserScript(source: Self.script, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false, in: .page))
        handler.onMessage = { [weak self] body in
            MainActor.assumeIsolated { self?.receive(body) }
        }
        controller.add(handler, contentWorld: .page, name: Self.messageHandler)
    }

    public func pageWillNavigate() {
        blocked = []
        attempts = 0
    }

    public func close() {
        controller?.removeScriptMessageHandler(forName: Self.messageHandler, contentWorld: .page)
        handler.onMessage = nil
    }

    // MARK: - From the page

    private func receive(_ body: [String: Any]) {
        attempts += 1
        guard blocked.count < limit else { return }
        let address = (body["url"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
        // Only web addresses are worth offering: `javascript:` and `data:`
        // pop-ups are what this exists to refuse, and a blank window has
        // nowhere to go.
        let openable = address.flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
        let popup = Popup(id: nextID, url: openable,
                          source: URL(string: body["frame"] as? String ?? "")?.host ?? "the page",
                          time: Date())
        nextID += 1
        if openable != nil { blocked.append(popup) }
        onBlocked?(popup)
    }

    final class Handler: NSObject, WKScriptMessageHandler {
        var onMessage: (([String: Any]) -> Void)?

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            onMessage?(body)
        }
    }

    /// In the page's world, every frame, at document start, so an ad script
    /// cannot capture the real `window.open` first. Returns null for a
    /// refused call, which is what a pop-up blocker returns and what sites
    /// already handle ("allow pop-ups to continue").
    static let script = #"""
        (() => {
            if (window.__ravePopupGuard) return;
            window.__ravePopupGuard = true;
            const handlers = window.webkit && window.webkit.messageHandlers;
            const handler = handlers && handlers.ravePopup;
            const original = window.open;
            if (!handler || typeof original !== 'function') return;
            let reports = 0;
            const guarded = function open(url, target, features) {
                const active = navigator.userActivation ? navigator.userActivation.isActive : true;
                if (active) return original.apply(this, arguments);
                if (++reports <= 50) {
                    let address = '';
                    try { address = url ? new URL(String(url), document.baseURI).href : ''; } catch (e) {}
                    try { handler.postMessage({ url: address, frame: location.href }); } catch (e) {}
                }
                return null;
            };
            try {
                Object.defineProperty(guarded, 'toString', {
                    value: () => 'function open() { [native code] }'
                });
                Object.defineProperty(window, 'open', { value: guarded, writable: true, configurable: true });
            } catch (e) {
                window.open = guarded;
            }
        })();
        """#
}
#endif
