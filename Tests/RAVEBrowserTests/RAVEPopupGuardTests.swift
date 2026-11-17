#if canImport(WebKit) && os(macOS)
import Foundation
@testable import RAVEBrowser
import Testing
import WebKit

@MainActor
@Suite(.serialized) struct RAVEPopupGuardTests {
    private final class Loader: NSObject, WKNavigationDelegate {
        var continuation: CheckedContinuation<Void, Never>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { continuation?.resume(); continuation = nil }
    }

    private func page(script: String) async -> (WKWebView, RAVEPopupGuard, Loader) {
        let guardian = RAVEPopupGuard()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        guardian.install(on: configuration.userContentController)
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        let loader = Loader()
        view.navigationDelegate = loader
        await withCheckedContinuation { continuation in
            loader.continuation = continuation
            view.loadHTMLString("<!doctype html><title>t</title><script>\(script)</script>", baseURL: URL(string: "https://news.example/a/"))
        }
        return (view, guardian, loader)
    }

    private func settle(_ guardian: RAVEPopupGuard, count: Int) async {
        for _ in 0..<80 where guardian.attempts < count { try? await Task.sleep(for: .milliseconds(25)) }
    }

    @Test func refusesWindowOpenWithoutAGesture() async throws {
        // A page's own load script has no user activation behind it. (An
        // `evaluateJavaScript` call would: WebKit treats the API as a gesture.)
        let (_, guardian, _) = await page(script: "window.__r = window.open('/ad?x=1', '_blank')")
        await settle(guardian, count: 1)
        #expect(guardian.blocked.map(\.url) == [URL(string: "https://news.example/ad?x=1")])
        #expect(guardian.blocked.first?.source == "news.example")

        var opened: [URL] = []
        guardian.openURL = { opened.append($0) }
        #expect(guardian.open(id: guardian.blocked[0].id))
        #expect(opened == [URL(string: "https://news.example/ad?x=1")])
        #expect(guardian.blocked.isEmpty)
    }

    @Test func letsAFreshGestureThrough() async throws {
        let (_, guardian, _) = await page(script: """
            Object.defineProperty(navigator, 'userActivation', { value: { isActive: true }, configurable: true });
            window.open('/wanted');
            """)
        try await Task.sleep(for: .milliseconds(200))
        #expect(guardian.attempts == 0)
        #expect(guardian.blocked.isEmpty)
    }

    @Test func listsOnlyWebAddressesAndClearsOnNavigation() async throws {
        let (_, guardian, _) = await page(script: "window.open('javascript:alert(1)'); window.open(''); window.open('https://a.example/')")
        await settle(guardian, count: 3)
        #expect(guardian.attempts == 3)
        #expect(guardian.blocked.map(\.url) == [URL(string: "https://a.example/")])
        guardian.pageWillNavigate()
        #expect(guardian.blocked.isEmpty)
    }
}
#endif
