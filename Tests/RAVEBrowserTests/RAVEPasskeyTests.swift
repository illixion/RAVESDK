import CryptoKit
import Foundation
@testable import RAVEBrowser
import Testing

@Suite struct RAVEPasskeyRelyingPartyTests {
    private let https = RAVEPasskeyOrigin(scheme: "https", host: "login.example.com", port: 443)

    private func rp(_ origin: RAVEPasskeyOrigin, _ requested: String?) -> Result<String, RAVEPasskeyRelyingParty.Refusal> {
        Result { try RAVEPasskeyRelyingParty.relyingParty(for: origin, requested: requested) }
            .mapError { $0 as! RAVEPasskeyRelyingParty.Refusal }
    }

    @Test func hostOrARegistrableParent() {
        #expect(rp(https, nil) == .success("login.example.com"))
        #expect(rp(https, "login.example.com") == .success("login.example.com"))
        #expect(rp(https, "EXAMPLE.com") == .success("example.com"))
    }

    @Test func neverASiblingALookAlikeOrAPublicSuffix() {
        #expect(rp(https, "other.example.com") == .failure(.relyingPartyNotForThisSite))
        #expect(rp(https, "ample.com") == .failure(.relyingPartyNotForThisSite))
        #expect(rp(https, "com") == .failure(.publicSuffix))
        let pages = RAVEPasskeyOrigin(scheme: "https", host: "alice.github.io", port: 443)
        #expect(rp(pages, "github.io") == .failure(.publicSuffix))  // private section
        let uk = RAVEPasskeyOrigin(scheme: "https", host: "www.bbc.co.uk", port: 443)
        #expect(rp(uk, "co.uk") == .failure(.publicSuffix))
        #expect(rp(uk, "bbc.co.uk") == .success("bbc.co.uk"))
        #expect(rp(https, "example.com.") == .failure(.invalidRelyingParty))
    }

    @Test func secureContextsOnly() {
        #expect(rp(RAVEPasskeyOrigin(scheme: "http", host: "example.com", port: 80), nil) == .failure(.insecureOrigin))
        #expect(rp(RAVEPasskeyOrigin(scheme: "http", host: "localhost", port: 8080), nil) == .success("localhost"))
        let ip = RAVEPasskeyOrigin(scheme: "https", host: "10.0.0.5", port: 443)
        #expect(rp(ip, nil) == .success("10.0.0.5"))
        #expect(rp(ip, "0.0.5") == .failure(.relyingPartyNotForThisSite))
    }

    @Test func wildcardsExceptionsAndPunycode() {
        let list = RAVEPublicSuffixList.shared
        #expect(list.isPublicSuffix("anything.ck"))  // *.ck
        #expect(!list.isPublicSuffix("www.ck"))  // !www.ck
        #expect(RAVEPublicSuffixList.ascii("公司.cn") == "xn--55qx5d.cn")
        #expect(RAVEPublicSuffixList.ascii("bücher.de") == "xn--bcher-kva.de")
        #expect(list.isPublicSuffix("xn--55qx5d.cn"))
        #expect(!list.isPublicSuffix("example.xn--55qx5d.cn"))
    }

    @Test func serialisedOrigins() {
        #expect(https.serialized == "https://login.example.com")
        #expect(RAVEPasskeyOrigin(scheme: "https", host: "a.test", port: 8443).serialized == "https://a.test:8443")
    }
}

@Suite struct RAVEPasskeyAuthenticatorTests {
    @Test func registrationIsANoneAttestationWithAnES256Key() throws {
        let key = P256.Signing.PrivateKey()
        let id = Data((0..<16).map(UInt8.init))
        let origin = RAVEPasskeyOrigin(scheme: "https", host: "example.com", port: 443)
        let registration = RAVEPasskeyAuthenticator.register(rpId: "example.com", origin: origin,
                                                             challenge: Data(repeating: 7, count: 32),
                                                             credentialID: id, publicKey: key.publicKey)
        // {"fmt": "none", "attStmt": {}, "authData": …}
        var header = Data([0xa3, 0x63])
        header.append(Data("fmt".utf8))
        header.append(0x64)
        header.append(Data("none".utf8))
        header.append(contentsOf: [0x67, 0x61])
        #expect(registration.attestationObject.prefix(12) == header)
        let auth = registration.authenticatorData
        #expect(auth.prefix(32) == Data(SHA256.hash(data: Data("example.com".utf8))))
        #expect(auth[32] == 0x45)  // UP | UV | AT, never BE/BS
        #expect(auth[33..<37] == Data([0, 0, 0, 0]))
        #expect(auth[37..<53] == RAVEPasskeyAuthenticator.aaguid)
        #expect(auth[53..<55] == Data([0, 16]))
        #expect(auth[55..<71] == id)
        let cose = auth.suffix(from: 71)
        #expect(cose.prefix(7) == Data([0xa5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01]))
        #expect(cose.count == 77)

        let client = try JSONSerialization.jsonObject(with: registration.clientDataJSON) as! [String: Any]
        #expect(client["type"] as? String == "webauthn.create")
        #expect(client["origin"] as? String == "https://example.com")
        #expect(client["challenge"] as? String == Data(repeating: 7, count: 32).base64URL)
        #expect(String(decoding: registration.clientDataJSON, as: UTF8.self).hasPrefix("{\"type\":\"webauthn.create\",\"challenge\":"))
    }

    @Test func assertionSignsAuthenticatorDataAndTheClientDataHash() throws {
        let origin = RAVEPasskeyOrigin(scheme: "https", host: "example.com", port: 443)
        let assertion = RAVEPasskeyAuthenticator.assertion(rpId: "example.com", origin: origin, challenge: Data(count: 32))
        #expect(assertion.authenticatorData.count == 37)
        #expect(assertion.authenticatorData[32] == 0x05)
        #expect(assertion.signedData == assertion.authenticatorData + Data(SHA256.hash(data: assertion.clientDataJSON)))
    }

    @Test func base64URLRoundTrips() {
        let data = Data([0xfb, 0xff, 0xfe, 0x00, 0x01])
        #expect(data.base64URL == "-__-AAE")
        #expect(Data(base64URL: "-__-AAE") == data)
    }
}

#if canImport(WebKit) && os(macOS)
import WebKit

/// The whole ceremony through a real WebKit page: the page's own
/// `navigator.credentials` calls, Swift's answers, and a signature checked
/// against the public key the registration handed the site.
@MainActor
@Suite(.serialized) struct RAVEPasskeyPageTests {
    private final class Loader: NSObject, WKNavigationDelegate {
        var continuation: CheckedContinuation<Void, Never>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { continuation?.resume(); continuation = nil }
    }

    private func page(_ feature: RAVEPasskeyFeature, base: String = "https://login.example.com/") async -> (WKWebView, Loader) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        feature.install(on: configuration.userContentController)
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        feature.attach(to: view)
        let loader = Loader()
        view.navigationDelegate = loader
        await withCheckedContinuation { continuation in
            loader.continuation = continuation
            view.loadHTMLString("<!doctype html><title>t</title>", baseURL: URL(string: base))
        }
        return (view, loader)
    }

    private func run(_ view: WKWebView, _ body: String) async throws -> [String: Any] {
        try await view.callAsyncJavaScript(body, contentWorld: .page) as? [String: Any] ?? [:]
    }

    private static let createJS = """
        const b = s => new TextEncoder().encode(s);
        try {
          const c = await navigator.credentials.create({ publicKey: {
            rp: { id: rpId, name: 'Example' }, user: { id: b('user-1'), name: 'alice@example.com', displayName: 'Alice' },
            challenge: new Uint8Array(32).fill(3), pubKeyCredParams: [{ type: 'public-key', alg: -7 }, { type: 'public-key', alg: -257 }],
            extensions: { credProps: true } } });
          const r = c.response;
          return { id: c.id, isPKC: c instanceof PublicKeyCredential, isAtt: r instanceof AuthenticatorAttestationResponse,
                   rawIdLength: c.rawId.byteLength, client: new TextDecoder().decode(r.clientDataJSON),
                   alg: r.getPublicKeyAlgorithm(), spki: btoa(String.fromCharCode(...new Uint8Array(r.getPublicKey()))),
                   transports: r.getTransports(), rk: c.getClientExtensionResults().credProps.rk,
                   json: c.toJSON().response.attestationObject.length > 0, attachment: c.authenticatorAttachment,
                   uvpa: await PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable() };
        } catch (e) { return { error: e.name, message: e.message }; }
        """

    private static let getJS = """
        try {
          const c = await navigator.credentials.get({ publicKey: { challenge: new Uint8Array(32).fill(9), rpId: rpId,
                                                                     userVerification: 'required' } });
          const r = c.response;
          const enc = buf => btoa(String.fromCharCode(...new Uint8Array(buf)));
          return { id: c.id, isAss: r instanceof AuthenticatorAssertionResponse, auth: enc(r.authenticatorData),
                   client: enc(r.clientDataJSON), signature: enc(r.signature),
                   user: new TextDecoder().decode(r.userHandle) };
        } catch (e) { return { error: e.name, message: e.message }; }
        """

    @Test func registersThenSignsIn() async throws {
        let keyring = RAVESoftwarePasskeyKeyring()
        let feature = RAVEPasskeyFeature(store: RAVEPasskeyStore(file: nil), keyring: keyring)
        let (view, _) = await page(feature)

        let created = try await run(view, "const rpId = 'example.com';\n" + Self.createJS)
        #expect(created["error"] == nil, "\(created)")
        #expect(created["isPKC"] as? Bool == true)
        #expect(created["isAtt"] as? Bool == true)
        #expect(created["rawIdLength"] as? Int == 16)
        #expect(created["alg"] as? Int == -7)
        #expect(created["transports"] as? [String] == ["internal"])
        #expect(created["rk"] as? Bool == true)
        #expect(created["attachment"] as? String == "platform")
        #expect(created["uvpa"] as? Bool == true)
        let client = try JSONSerialization.jsonObject(with: Data((created["client"] as! String).utf8)) as! [String: Any]
        #expect(client["origin"] as? String == "https://login.example.com")
        #expect(keyring.reasons == ["save a passkey for alice@example.com on example.com"])
        #expect(feature.store.records(for: "example.com").count == 1)

        let got = try await run(view, "const rpId = 'example.com';\n" + Self.getJS)
        #expect(got["error"] == nil, "\(got)")
        #expect(got["id"] as? String == created["id"] as? String)
        #expect(got["isAss"] as? Bool == true)
        #expect(got["user"] as? String == "user-1")
        #expect(keyring.reasons.last == "sign in to example.com as alice@example.com")

        // What a relying party does: verify against the registered key.
        let spki = Data(base64Encoded: created["spki"] as! String)!
        let publicKey = try P256.Signing.PublicKey(derRepresentation: spki)
        let auth = Data(base64Encoded: got["auth"] as! String)!
        let clientData = Data(base64Encoded: got["client"] as! String)!
        let signature = try P256.Signing.ECDSASignature(derRepresentation: Data(base64Encoded: got["signature"] as! String)!)
        #expect(publicKey.isValidSignature(signature, for: auth + Data(SHA256.hash(data: clientData))))
        #expect(auth.prefix(32) == Data(SHA256.hash(data: Data("example.com".utf8))))
        let parsed = try JSONSerialization.jsonObject(with: clientData) as! [String: Any]
        #expect(parsed["type"] as? String == "webauthn.get")
        #expect(parsed["challenge"] as? String == Data(repeating: 9, count: 32).base64URL)
    }

    @Test func refusesAnotherSitesRelyingPartyWithoutAsking() async throws {
        let keyring = RAVESoftwarePasskeyKeyring()
        let feature = RAVEPasskeyFeature(store: RAVEPasskeyStore(file: nil), keyring: keyring)
        let (view, _) = await page(feature)
        let created = try await run(view, "const rpId = 'evil.com';\n" + Self.createJS)
        #expect(created["error"] as? String == "SecurityError")
        let suffix = try await run(view, "const rpId = 'com';\n" + Self.createJS)
        #expect(suffix["error"] as? String == "SecurityError")
        #expect(keyring.reasons.isEmpty)
    }

    @Test func aDeclinedApprovalIsNotAllowed() async throws {
        let keyring = RAVESoftwarePasskeyKeyring(approve: { _ in false })
        let feature = RAVEPasskeyFeature(store: RAVEPasskeyStore(file: nil), keyring: keyring)
        let (view, _) = await page(feature)
        let created = try await run(view, "const rpId = 'example.com';\n" + Self.createJS)
        #expect(created["error"] as? String == "NotAllowedError")
        #expect(feature.store.records.isEmpty)
    }

    @Test func aSiteWithoutARavenPasskeyFallsThroughToWebKit() async throws {
        let keyring = RAVESoftwarePasskeyKeyring()
        let feature = RAVEPasskeyFeature(store: RAVEPasskeyStore(file: nil), keyring: keyring)
        let (view, _) = await page(feature)
        // WebKit's own implementation answers (and, with no entitlement, refuses);
        // Raven never asked the person anything.
        let got = try await run(view, "const rpId = 'example.com';\n" + Self.getJS)
        #expect(got["error"] != nil)
        #expect(keyring.reasons.isEmpty)
    }

    @Test func excludedCredentialsAreNotRegisteredTwice() async throws {
        let keyring = RAVESoftwarePasskeyKeyring()
        let feature = RAVEPasskeyFeature(store: RAVEPasskeyStore(file: nil), keyring: keyring)
        let (view, _) = await page(feature)
        let first = try await run(view, "const rpId = 'example.com';\n" + Self.createJS)
        let id = try #require(first["id"] as? String)
        let again = try await run(view, """
            const id = Uint8Array.from(atob('\(id)'.replace(/-/g, '+').replace(/_/g, '/') + '=='), c => c.charCodeAt(0));
            try {
              await navigator.credentials.create({ publicKey: { rp: { id: 'example.com', name: 'x' }, user: { id: new Uint8Array([1]), name: 'a', displayName: 'a' },
                challenge: new Uint8Array(32), pubKeyCredParams: [{ type: 'public-key', alg: -7 }],
                excludeCredentials: [{ type: 'public-key', id: id }] } });
              return { ok: true };
            } catch (e) { return { error: e.name }; }
            """)
        #expect(again["error"] as? String == "InvalidStateError")
    }
}
#endif
