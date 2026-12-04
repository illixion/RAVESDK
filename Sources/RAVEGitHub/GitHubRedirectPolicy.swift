import Foundation

/// Where a GitHub access token may travel when a request is redirected.
///
/// A private release asset is fetched from `api.github.com/repos/…/releases/assets/<id>` with
/// `Accept: application/octet-stream`, and the API answers with a 302 to a **signed** storage URL
/// (`release-assets.githubusercontent.com`, formerly `objects.githubusercontent.com`).
/// That URL carries its own authorization in the query string and has no use for the token, so
/// the token is a credential handed to a host that never asked for it.
///
/// It is not known to break anything either way. On 2026-12-04 a request that kept
/// `Authorization` across that redirect still downloaded (HTTP 200) from the current storage host.
/// The earlier S3-backed host is reported to have answered such a request with 400
/// ("only one auth mechanism allowed"); that was not reproduced, so do not rely on it as the
/// reason, and do not rely on the policy being forgiving either. The rule is least privilege:
/// the token goes to GitHub's own hosts and nowhere else. `URLSession` strips the header on some
/// cross-origin redirects, but nothing here should depend on that, and a test can pin this.
public enum GitHubRedirectPolicy {
    /// The hosts that may receive the token: GitHub's own API and web hosts, over https.
    public static let tokenHosts: Set<String> = ["api.github.com", "github.com"]

    public static func mayReceiveToken(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https",
            let host = url.host()?.lowercased()
        else { return false }
        return tokenHosts.contains(host)
    }

    /// `request`, as it may be sent to its own URL: unchanged when the destination may receive
    /// the token, otherwise with `Authorization` removed.
    public static func sanitized(_ request: URLRequest) -> URLRequest {
        guard !mayReceiveToken(request.url) else { return request }
        var copy = request
        copy.setValue(nil, forHTTPHeaderField: "Authorization")
        return copy
    }
}
