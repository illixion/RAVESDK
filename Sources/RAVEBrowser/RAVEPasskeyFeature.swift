/*
 RAVEBrowser — Raven's built-in passkeys, as a page feature.

 The page script (`RAVEPasskeyScript`) forwards a site's `create`/`get`; this
 decides and answers. In order, for every request:

 1. **Where it came from**, from `WKScriptMessage.frameInfo.securityOrigin`, never
    from the page. A frame whose origin differs from the top document's is
    refused (WebAuthn's cross-origin iframe rules need permissions-policy
    plumbing this does not have).
 2. **Which rpId**, by `RAVEPasskeyRelyingParty`: the host or a registrable parent.
 3. **Whether Raven takes it.** A `get` for which Raven holds no matching
    passkey is answered `unhandled`, and the page falls through to WebKit's own
    WebAuthn (a security key, if a future entitlement makes that work), so a
    site's other methods are never blocked.
 4. **The person approves**, through the Secure Enclave key's own Touch ID /
    Optic ID gate (`RAVEPasskeyKeyring`), with a reason naming the site and the
    account. An agent driving the tab gets the same prompt: the person at the
    Mac approves every passkey sign-in, and no key or signature ever passes
    through a tool reply.

 Several passkeys for one site: `chooser` picks (the app's picker); without
 one, the most recently used, whose account the approval prompt names.
 */

#if canImport(WebKit)
import Foundation
import WebKit

@MainActor
public final class RAVEPasskeyFeature: RAVEPageFeature {
    public typealias Chooser = @MainActor (_ rpId: String, _ candidates: [RAVEPasskeyRecord]) async -> RAVEPasskeyRecord?

    public let store: RAVEPasskeyStore
    public let keyring: any RAVEPasskeyKeyring
    public var chooser: Chooser?
    /// After every ceremony that changed the store or signed in.
    public var onCeremony: ((_ kind: String, _ rpId: String) -> Void)?

    private let name: String
    private let handler = Handler()
    private weak var controller: WKUserContentController?
    private weak var webView: WKWebView?
    private var tasks: [String: Task<Void, Never>] = [:]

    public init(store: RAVEPasskeyStore = .shared, keyring: any RAVEPasskeyKeyring,
                messageHandler: String = RAVEPasskeyScript.messageHandler) {
        self.store = store
        self.keyring = keyring
        name = messageHandler
    }

    #if canImport(LocalAuthentication)
    /// The app's feature: Secure Enclave keys in the shared store. `nil` where
    /// there is no enclave (a simulator, an Intel Mac without a T2), so the
    /// app installs nothing and the page sees WebKit's WebAuthn as before.
    public static func secureEnclave(store: RAVEPasskeyStore = .shared) -> RAVEPasskeyFeature? {
        let keyring = RAVESecureEnclaveKeyring()
        return keyring.isAvailable ? RAVEPasskeyFeature(store: store, keyring: keyring) : nil
    }
    #endif

    public func install(on controller: WKUserContentController) {
        self.controller = controller
        controller.addUserScript(RAVEPasskeyScript.userScript(handler: name))
        handler.onMessage = { [weak self] message, reply in
            MainActor.assumeIsolated {
                guard let self else { return reply(["error": "NotAllowedError", "message": "Passkeys are unavailable."]) }
                self.receive(message, reply: reply)
            }
        }
        controller.addScriptMessageHandler(handler, contentWorld: .page, name: name)
    }

    public func attach(to webView: WKWebView?) { self.webView = webView }

    public func pageWillNavigate() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
    }

    public func close() {
        pageWillNavigate()
        controller?.removeScriptMessageHandler(forName: name, contentWorld: .page)
        handler.onMessage = nil
    }

    // MARK: - Requests

    typealias Reply = @MainActor ([String: Any]) -> Void

    private func receive(_ message: WKScriptMessage, reply: @escaping Reply) {
        guard let body = message.body as? [String: Any], let op = body["op"] as? String,
              let id = body["id"] as? String else {
            return reply(Self.error("TypeError", "malformed request"))
        }
        if op == "cancel" {
            tasks.removeValue(forKey: id)?.cancel()
            return reply([:])
        }
        let origin: RAVEPasskeyOrigin
        let rpId: String
        do {
            origin = try requestOrigin(message.frameInfo)
            let requested = op == "create" ? (body["rp"] as? [String: Any])?["id"] as? String : body["rpId"] as? String
            rpId = try RAVEPasskeyRelyingParty.relyingParty(for: origin, requested: requested)
        } catch {
            RAVEBrowserLog.passkeys.notice("refused \(op, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return reply(Self.error("SecurityError", error.localizedDescription))
        }

        let task = Task { [weak self] in
            guard let self else { return }
            let answer: [String: Any]
            do {
                switch op {
                case "create": answer = try await self.create(body, rpId: rpId, origin: origin)
                case "get": answer = try await self.get(body, rpId: rpId, origin: origin)
                default: answer = Self.error("NotSupportedError", "unknown operation")
                }
            } catch let error as Refusal {
                answer = Self.error(error.name, error.message)
            } catch {
                answer = Self.error("NotAllowedError", "The operation either timed out or was not allowed.")
            }
            self.tasks.removeValue(forKey: id)
            RAVEBrowserLog.passkeys.notice("""
            \(op, privacy: .public) rp=\(rpId, privacy: .private(mask: .hash)) → \
            \(answer["error"] as? String ?? (answer["unhandled"] != nil ? "unhandled" : "ok"), privacy: .public)
            """)
            reply(Task.isCancelled ? Self.error("AbortError", "The operation was aborted.") : answer)
        }
        tasks[id] = task
    }

    struct Refusal: Error {
        var name: String
        var message: String
    }

    private func create(_ body: [String: Any], rpId: String, origin: RAVEPasskeyOrigin) async throws -> [String: Any] {
        guard let user = body["user"] as? [String: Any],
              let userID = (user["id"] as? String).flatMap(Data.init(base64URL:)), (1...64).contains(userID.count),
              let challenge = (body["challenge"] as? String).flatMap(Data.init(base64URL:)), challenge.count >= 16
        else { throw Refusal(name: "TypeError", message: "invalid creation options") }
        let algorithms = (body["algorithms"] as? [NSNumber])?.map(\.intValue) ?? []
        // An empty list means the defaults, ES256 among them.
        guard algorithms.isEmpty || algorithms.contains(RAVEPasskeyAuthenticator.es256) else {
            throw Refusal(name: "NotSupportedError", message: "the site accepts no algorithm this passkey provider signs with")
        }
        let userName = (user["name"] as? String).map { String($0.prefix(200)) } ?? ""
        let displayName = (user["displayName"] as? String).map { String($0.prefix(200)) } ?? ""
        let shown = userName.isEmpty ? displayName : userName

        try await confirm("save a passkey for \(shown.isEmpty ? "your account" : shown) on \(rpId)")
        let excluded = Set(body["exclude"] as? [String] ?? [])
        if store.records(for: rpId).contains(where: { excluded.contains($0.id) }) {
            throw Refusal(name: "InvalidStateError", message: "a passkey for this account is already saved")
        }

        let key = try keyring.makeKey()
        var idBytes = Data(count: 16)
        _ = idBytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        let registration = RAVEPasskeyAuthenticator.register(rpId: rpId, origin: origin, challenge: challenge,
                                                             credentialID: idBytes, publicKey: key.publicKey)
        store.add(RAVEPasskeyRecord(id: idBytes.base64URL, rpId: rpId, userHandle: userID.base64URL,
                                    userName: userName, displayName: displayName,
                                    keyHandle: key.handle, created: Date(), lastUsed: nil))
        onCeremony?("create", rpId)
        var answer: [String: Any] = [
            "id": idBytes.base64URL, "rawId": idBytes.base64URL,
            "clientDataJSON": registration.clientDataJSON.base64URL,
            "authenticatorData": registration.authenticatorData.base64URL,
            "attestationObject": registration.attestationObject.base64URL,
            "publicKey": registration.publicKeyDER.base64URL,
            "publicKeyAlgorithm": RAVEPasskeyAuthenticator.es256,
            "transports": ["internal"],
        ]
        if body["credProps"] as? Bool == true { answer["extensions"] = ["credProps": ["rk": true]] }
        return answer
    }

    private func get(_ body: [String: Any], rpId: String, origin: RAVEPasskeyOrigin) async throws -> [String: Any] {
        guard let challenge = (body["challenge"] as? String).flatMap(Data.init(base64URL:)), challenge.count >= 16 else {
            throw Refusal(name: "TypeError", message: "invalid request options")
        }
        let allowed = Set(body["allow"] as? [String] ?? [])
        var candidates = store.records(for: rpId)
        if !allowed.isEmpty { candidates = candidates.filter { allowed.contains($0.id) } }
        guard !candidates.isEmpty else { return ["unhandled": true] }

        let record: RAVEPasskeyRecord
        if candidates.count == 1 {
            record = candidates[0]
        } else if let chooser {
            guard let chosen = await chooser(rpId, candidates) else { throw Refusal(name: "NotAllowedError", message: "cancelled") }
            record = chosen
        } else {
            record = candidates[0]
        }
        let assertion = RAVEPasskeyAuthenticator.assertion(rpId: rpId, origin: origin, challenge: challenge)
        let shown = record.userName.isEmpty ? record.displayName : record.userName
        let signature = try await keyring.sign(assertion.signedData, handle: record.keyHandle,
                                               reason: "sign in to \(rpId) as \(shown.isEmpty ? "your account" : shown)")
        store.markUsed(record.id)
        onCeremony?("get", rpId)
        return [
            "id": record.id, "rawId": record.id,
            "clientDataJSON": assertion.clientDataJSON.base64URL,
            "authenticatorData": assertion.authenticatorData.base64URL,
            "signature": signature.base64URL,
            "userHandle": record.userHandle,
        ]
    }

    private func confirm(_ reason: String) async throws {
        do { try await keyring.confirm(reason: reason) } catch {
            throw Refusal(name: "NotAllowedError", message: "The operation either timed out or was not allowed.")
        }
    }

    /// The frame's origin, from WebKit; only same-origin with the top document.
    private func requestOrigin(_ frame: WKFrameInfo) throws -> RAVEPasskeyOrigin {
        let security = frame.securityOrigin
        let origin = RAVEPasskeyOrigin(scheme: security.protocol, host: security.host,
                                       port: security.port == 0 ? Self.defaultPort(security.protocol) : security.port)
        if !frame.isMainFrame {
            guard let top = webView?.url, let scheme = top.scheme, let host = top.host(percentEncoded: false),
                  RAVEPasskeyOrigin(scheme: scheme, host: host, port: top.port ?? Self.defaultPort(scheme)) == origin
            else { throw RAVEPasskeyRelyingParty.Refusal.relyingPartyNotForThisSite }
        }
        return origin
    }

    private static func defaultPort(_ scheme: String) -> Int {
        switch scheme.lowercased() {
        case "https": 443
        case "http": 80
        default: 0
        }
    }

    private static func error(_ name: String, _ message: String) -> [String: Any] {
        ["error": name, "message": message]
    }

    final class Handler: NSObject, WKScriptMessageHandlerWithReply {
        var onMessage: ((WKScriptMessage, @escaping @MainActor ([String: Any]) -> Void) -> Void)?

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
            guard let onMessage else { return replyHandler(nil, "Passkeys are unavailable.") }
            onMessage(message) { answer in replyHandler(answer, nil) }
        }
    }
}
#endif
