import Foundation
import Testing

@testable import RAVEGitHub

@Suite("GitHubRedirectPolicy")
struct GitHubRedirectPolicyTests {
    private func request(_ url: String) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        return request
    }

    @Test("the token stays on GitHub's own hosts")
    func keptOnGitHub() {
        for url in [
            "https://api.github.com/repos/o/r/releases/assets/1", "https://github.com/o/r",
        ] {
            let kept = GitHubRedirectPolicy.sanitized(request(url))
            #expect(kept.value(forHTTPHeaderField: "Authorization") == "Bearer secret", "\(url)")
        }
    }

    @Test("the signed storage host the API redirects to never gets it")
    func strippedForStorage() {
        for url in [
            "https://release-assets.githubusercontent.com/github-production-release-asset/x?sig=1",
            "https://objects.githubusercontent.com/x",
            "https://s3.amazonaws.com/bucket/key",
        ] {
            let stripped = GitHubRedirectPolicy.sanitized(request(url))
            #expect(stripped.value(forHTTPHeaderField: "Authorization") == nil, "\(url)")
            // Only the credential goes: the download still asks for the bytes.
            #expect(
                stripped.value(forHTTPHeaderField: "Accept") == "application/octet-stream")
        }
    }

    @Test("a GitHub look-alike, or plain http, does not get it either")
    func lookAlikesAndDowngrades() {
        for url in [
            "https://api.github.com.evil.example/x", "https://evilgithub.com/x",
            "http://api.github.com/x", "https://github.com@evil.example/x",
        ] {
            let result = GitHubRedirectPolicy.sanitized(request(url))
            #expect(result.value(forHTTPHeaderField: "Authorization") == nil, "\(url)")
        }
    }
}

/// Answers each request from a script of JSON bodies, in order.
final class ScriptedGitHub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var script: [(status: Int, body: String)] = []
    nonisolated(unsafe) static var seenBodies: [String] = []
    private static let lock = NSLock()

    static func reset(_ script: [(status: Int, body: String)]) {
        lock.lock()
        defer { lock.unlock() }
        self.script = script
        seenBodies = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let step = Self.script.isEmpty ? (status: 500, body: "{}") : Self.script.removeFirst()
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 2048)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                data.append(buffer, count: n)
            }
            stream.close()
            Self.seenBodies.append(String(data: data, encoding: .utf8) ?? "")
        }
        Self.lock.unlock()
        let response = HTTPURLResponse(
            url: request.url!, statusCode: step.status, httpVersion: nil,
            headerFields: ["content-type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(step.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("GitHubDeviceFlow", .serialized)
struct GitHubDeviceFlowTests {
    private var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedGitHub.self]
        return URLSession(configuration: configuration)
    }

    private let client = GitHubDeviceFlow.Client.readPrivateRepositories(id: "client-x")

    @Test("a code request carries the client id and scope, and keeps the client for polling")
    func requestsCode() async throws {
        ScriptedGitHub.reset([
            (
                200,
                #"{"device_code":"dc","user_code":"ABCD-1234","verification_uri":"https://github.com/login/device","interval":5,"expires_in":900}"#
            )
        ])
        let code = try await GitHubDeviceFlow.requestCode(client: client, session: session)
        #expect(code.userCode == "ABCD-1234")
        #expect(code.client == client)
        let sent = try #require(ScriptedGitHub.seenBodies.first)
        #expect(sent.contains("client_id=client-x"))
        #expect(sent.contains("scope=repo"))
    }

    @Test("polling waits through pending and slow_down, then returns the token")
    func polls() async throws {
        ScriptedGitHub.reset([
            (400, #"{"error":"authorization_pending"}"#),
            (400, #"{"error":"slow_down","interval":10}"#),
            (200, #"{"access_token":"gho_token","token_type":"bearer"}"#),
        ])
        let code = GitHubDeviceFlow.DeviceCode(
            deviceCode: "dc", userCode: "U", verificationURI: "v", interval: 5, expiresIn: 900,
            client: client)
        let waits = WaitLog()
        let token = try await GitHubDeviceFlow.pollForToken(
            code, session: session, pause: { await waits.add($0) })
        #expect(token == "gho_token")
        // Five to start, five again after pending, then the 10 slow_down asked for.
        #expect(await waits.values == [5, 5, 10])
    }

    @Test("a declined authorization and an expired code are named, not retried")
    func terminalErrors() async throws {
        let code = GitHubDeviceFlow.DeviceCode(
            deviceCode: "dc", userCode: "U", verificationURI: "v", interval: 5, expiresIn: 900,
            client: client)
        ScriptedGitHub.reset([(400, #"{"error":"access_denied"}"#)])
        await #expect(throws: GitHubDeviceFlow.FlowError.authorizationDeclined) {
            _ = try await GitHubDeviceFlow.pollForToken(code, session: session, pause: { _ in })
        }
        ScriptedGitHub.reset([(400, #"{"error":"expired_token"}"#)])
        await #expect(throws: GitHubDeviceFlow.FlowError.expired) {
            _ = try await GitHubDeviceFlow.pollForToken(code, session: session, pause: { _ in })
        }
    }
}

actor WaitLog {
    private(set) var values: [Int] = []
    func add(_ seconds: Int) { values.append(seconds) }
}

@Suite("GitHubTokenStore", .serialized)
struct GitHubTokenStoreTests {
    @Test("a token saves, reads back, replaces and deletes")
    func roundTrip() throws {
        let store = GitHubTokenStore(service: "com.illixion.RAVEGitHubTests.\(UUID().uuidString)")
        defer { store.delete() }
        #expect(store.token() == nil)
        try store.save("first")
        #expect(store.token() == "first")
        try store.save("second")
        #expect(store.token() == "second")
        store.delete()
        #expect(store.token() == nil)
    }
}
