import DebugLog
import Foundation

/// GitHub's OAuth **device-authorization flow**, run on the device itself so an app can mint a
/// token without a browser redirect, a client secret or a server of its own. Extracted from
/// Longwave (which mints a token for the GitHub Copilot CLI with it) when Apparition needed the
/// same thing to read a private repository's release assets: two consumers is the trigger for
/// moving code here.
///
/// The flow is two steps and a person in the middle. `requestCode()` returns a short `userCode`
/// and a `verificationURI`; the app shows both, the person types the code at that address on any
/// browser, and `pollForToken(_:)` returns the `access_token` once they approve.
///
/// The client is a **public** OAuth client (no secret), so nothing here is a credential.
/// Which one is the app's choice, see ``Client``.
public enum GitHubDeviceFlow {

    /// A public OAuth client id and the scope asked for.
    public struct Client: Sendable, Equatable {
        public var id: String
        public var scope: String

        public init(id: String, scope: String) {
            self.id = id
            self.scope = scope
        }

        /// The GitHub Copilot CLI's own client id, taken from the installed `@github/copilot`
        /// package. It is what Longwave has used from the start, GitHub documents the resulting
        /// token as "an OAuth token from the GitHub Copilot CLI app", and it needs no registration.
        /// **The approval screen therefore says "GitHub Copilot CLI", whatever app asked.** An app
        /// that is public should register its own OAuth app (device flow enabled) and pass that id.
        public static let copilotCLIID = "Ov23ctDVkRmgkPke0Mmm"

        /// What Longwave asks for, because Copilot needs `read:user,read:org` and `gist` too.
        public static let copilotCLI = Client(
            id: copilotCLIID, scope: "read:user,read:org,repo,gist")

        /// The least that reads a private repository's releases: `repo`. GitHub offers no
        /// narrower OAuth scope for private content.
        public static func readPrivateRepositories(id: String = copilotCLIID) -> Client {
            Client(id: id, scope: "repo")
        }
    }

    private static let host = "https://github.com"
    private static let deviceCodePath = "/login/device/code"
    private static let tokenPath = "/login/oauth/access_token"

    private static let log = DebugLogger(subsystem: "com.illixion.RAVEGitHub", category: "DeviceFlow")

    /// The user-facing step of the flow: show `userCode`, send them to `verificationURI`,
    /// then poll with `deviceCode`.
    public struct DeviceCode: Sendable {
        public let deviceCode: String
        public let userCode: String
        public let verificationURI: String
        public let interval: Int
        public let expiresIn: Int
        /// The client the code was issued for, so polling asks as the same one.
        public let client: Client

        public init(
            deviceCode: String, userCode: String, verificationURI: String,
            interval: Int, expiresIn: Int, client: Client
        ) {
            self.deviceCode = deviceCode
            self.userCode = userCode
            self.verificationURI = verificationURI
            self.interval = interval
            self.expiresIn = expiresIn
            self.client = client
        }
    }

    public enum FlowError: LocalizedError, Equatable {
        case http(Int)
        case malformedResponse
        case authorizationDeclined
        case expired
        case server(String)

        public var errorDescription: String? {
            switch self {
            case .http(let code):
                String(localized: "GitHub returned HTTP \(code).", comment: "GitHub sign-in error; the argument is an HTTP status code")
            case .malformedResponse:
                String(localized: "Unexpected response from GitHub.", comment: "GitHub sign-in error")
            case .authorizationDeclined:
                String(localized: "Authorization was declined.", comment: "GitHub sign-in error")
            case .expired:
                String(localized: "The code expired before you authorized. Try again.", comment: "GitHub sign-in error: the one-time code shown to the user expired")
            case .server(let message):
                message
            }
        }
    }

    /// Step 1: request a device and user code.
    public static func requestCode(
        client: Client, session: URLSession = .shared
    ) async throws -> DeviceCode {
        let json = try await postForm(
            path: deviceCodePath, fields: ["client_id": client.id, "scope": client.scope],
            session: session)
        guard let device = json["device_code"] as? String,
            let user = json["user_code"] as? String,
            let uri = json["verification_uri"] as? String
        else { throw FlowError.malformedResponse }
        let interval = (json["interval"] as? Int) ?? 5
        let expires = (json["expires_in"] as? Int) ?? 900
        log.log("Device code issued; user_code shown, polling every \(interval)s")
        return DeviceCode(
            deviceCode: device, userCode: user, verificationURI: uri,
            interval: interval, expiresIn: expires, client: client)
    }

    /// Step 2: poll until the person authorizes (or the code expires). Honors `slow_down` and
    /// `authorization_pending` per the device-flow spec. Cancellation-aware: stop the enclosing
    /// `Task` to abort. Returns the `access_token`.
    ///
    /// `pause` is the sleep between polls, a parameter so a test need not wait out GitHub's
    /// five-second minimum.
    public static func pollForToken(
        _ code: DeviceCode,
        session: URLSession = .shared,
        pause: @Sendable (Int) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
        }
    ) async throws -> String {
        var interval = code.interval
        let deadline = Date().addingTimeInterval(TimeInterval(code.expiresIn))
        while Date() < deadline {
            try await pause(interval)
            try Task.checkCancellation()
            let json = try await postForm(
                path: tokenPath,
                fields: [
                    "client_id": code.client.id,
                    "device_code": code.deviceCode,
                    "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
                ], session: session)
            if let token = json["access_token"] as? String, !token.isEmpty {
                log.log("Device flow authorized; token captured")
                return token
            }
            switch json["error"] as? String {
            case "authorization_pending":
                continue
            case "slow_down":
                // Spec: back off. Use the server's new interval if given, else +5s.
                interval = (json["interval"] as? Int) ?? (interval + 5)
                continue
            case "expired_token":
                throw FlowError.expired
            case "access_denied":
                throw FlowError.authorizationDeclined
            case .some(let other):
                throw FlowError.server((json["error_description"] as? String) ?? other)
            case nil:
                throw FlowError.malformedResponse
            }
        }
        throw FlowError.expired
    }

    // MARK: - Transport

    private static func postForm(
        path: String, fields: [String: String], session: URLSession
    ) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: host + path)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var components = URLComponents()
        components.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        request.httpBody = components.percentEncodedQuery?.data(using: .utf8)

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            // The token endpoint reports pending/slow_down as 4xx with a JSON `error`;
            // surface that body rather than the bare status when present.
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                object["error"] != nil
            {
                return object
            }
            throw FlowError.http(http.statusCode)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FlowError.malformedResponse
        }
        return object
    }
}
