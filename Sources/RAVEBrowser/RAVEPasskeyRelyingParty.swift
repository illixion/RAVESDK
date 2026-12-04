/*
 RAVEBrowser — which site a passkey belongs to.

 **This is the security boundary of Raven's built-in passkeys.** A passkey is
 scoped to a relying-party id (`rpId`), a domain. A page may ask for an `rpId`
 equal to its own host or a parent of it (`login.example.com` may use
 `example.com`), never a sibling, never a public suffix (`co.uk`, `github.io`),
 and never for a page that is not a secure context. Getting this wrong lets one
 site sign in as another, so the rules are WebAuthn's, the origin always comes
 from WebKit's `WKFrameInfo.securityOrigin` (never from page JavaScript), and the
 public suffixes are Mozilla's list (bundled, `Resources/public_suffix_list.dat`,
 MPL-2.0, private section included: that is what keeps `alice.github.io` from
 claiming `github.io`).
 */

import Foundation

public struct RAVEPasskeyOrigin: Equatable, Sendable {
    public var scheme: String
    public var host: String
    public var port: Int

    public init(scheme: String, host: String, port: Int) {
        self.scheme = scheme.lowercased()
        self.host = host.lowercased()
        self.port = port
    }

    /// The serialised origin, as it goes into `clientDataJSON`: no default port.
    public var serialized: String {
        let isDefault = (scheme == "https" && port == 443) || (scheme == "http" && port == 80) || port == 0
        let shownHost = host.contains(":") ? "[\(host)]" : host
        return "\(scheme)://\(shownHost)\(isDefault ? "" : ":\(port)")"
    }

    var isLoopback: Bool {
        host == "localhost" || host.hasSuffix(".localhost") || host == "127.0.0.1" || host == "::1"
    }

    var isIPAddress: Bool {
        host.contains(":") || host.split(separator: ".").allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }
}

public enum RAVEPasskeyRelyingParty {
    public enum Refusal: Error, Equatable, LocalizedError {
        case insecureOrigin
        case invalidRelyingParty
        case relyingPartyNotForThisSite
        case publicSuffix

        public var errorDescription: String? {
            switch self {
            case .insecureOrigin: "passkeys need an https page"
            case .invalidRelyingParty: "the site named an invalid relying party"
            case .relyingPartyNotForThisSite: "the site asked for a passkey belonging to another domain"
            case .publicSuffix: "the site asked for a passkey scoped to a public suffix"
            }
        }
    }

    /// The `rpId` a ceremony from `origin` is allowed to use: `requested` if the
    /// page named one and it is acceptable, else the origin's host.
    public static func relyingParty(for origin: RAVEPasskeyOrigin, requested: String?,
                                    suffixes: RAVEPublicSuffixList = .shared) throws -> String {
        // A secure context: https, or plain http on loopback (WebAuthn allows it).
        guard origin.scheme == "https" || (origin.scheme == "http" && origin.isLoopback) else {
            throw Refusal.insecureOrigin
        }
        guard !origin.host.isEmpty else { throw Refusal.insecureOrigin }
        guard let requested, !requested.isEmpty else { return origin.host }

        let rpId = requested.lowercased()
        guard rpId.first != ".", rpId.last != ".", !rpId.contains(".."),
              rpId.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "." || $0 == ":") })
        else { throw Refusal.invalidRelyingParty }

        if rpId == origin.host { return rpId }
        // An IP address has no parents to share a passkey with.
        guard !origin.isIPAddress, origin.host.hasSuffix("." + rpId) else { throw Refusal.relyingPartyNotForThisSite }
        guard !suffixes.isPublicSuffix(rpId) else { throw Refusal.publicSuffix }
        return rpId
    }
}

/// Mozilla's Public Suffix List, with its wildcard (`*.ck`) and exception
/// (`!www.ck`) rules.
public final class RAVEPublicSuffixList: Sendable {
    public static let shared: RAVEPublicSuffixList = {
        guard let url = Bundle.module.url(forResource: "public_suffix_list", withExtension: "dat"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            // A missing list must fail closed: every parent domain is refused.
            return RAVEPublicSuffixList(rules: [], failClosed: true)
        }
        return RAVEPublicSuffixList(listText: text)
    }()

    private let rules: Set<String>
    private let wildcards: Set<String>
    private let exceptions: Set<String>
    private let failClosed: Bool

    public convenience init(listText: String) {
        var rules: [String] = []
        for raw in listText.split(whereSeparator: \.isNewline) {
            let line = raw.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
            if line.isEmpty || line.hasPrefix("//") { continue }
            rules.append(line)
        }
        self.init(rules: rules, failClosed: false)
    }

    init(rules list: [String], failClosed: Bool) {
        var rules = Set<String>(), wildcards = Set<String>(), exceptions = Set<String>()
        for rule in list {
            let rule = Self.ascii(rule)
            if rule.hasPrefix("!") { exceptions.insert(String(rule.dropFirst())) }
            else if rule.hasPrefix("*.") { wildcards.insert(String(rule.dropFirst(2))) }
            else { rules.insert(rule) }
        }
        self.rules = rules
        self.wildcards = wildcards
        self.exceptions = exceptions
        self.failClosed = failClosed
    }

    /// Whether `domain` is itself a public suffix (so nothing may be scoped to it).
    /// A single label is always one (the list's implicit `*` rule).
    public func isPublicSuffix(_ domain: String) -> Bool {
        if failClosed { return true }
        let domain = Self.ascii(domain.lowercased())
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 1 else { return true }
        if exceptions.contains(domain) { return false }
        if rules.contains(domain) { return true }
        let parent = labels.dropFirst().joined(separator: ".")
        return wildcards.contains(parent)
    }

    /// The list writes internationalised rules in Unicode; hosts reach Raven in
    /// punycode (`xn--…`), so each non-ASCII label is converted (RFC 3492).
    /// Leaving them as written would fail open: `foo.xn--55qx5d.cn` could then
    /// claim the public suffix `xn--55qx5d.cn`.
    static func ascii(_ text: String) -> String {
        guard !text.allSatisfy(\.isASCII) else { return text }
        return text.split(separator: ".", omittingEmptySubsequences: false).map { label -> String in
            let scalars = Array(String(label).lowercased().unicodeScalars)
            guard !scalars.allSatisfy(\.isASCII), let encoded = punycode(scalars) else { return String(label) }
            return "xn--" + encoded
        }.joined(separator: ".")
    }

    private static func punycode(_ input: [Unicode.Scalar]) -> String? {
        let base = 36, tMin = 1, tMax = 26, skew = 38, damp = 700
        func digit(_ d: Int) -> Character {
            Character(Unicode.Scalar(UInt8(d < 26 ? d + 97 : d + 22)))
        }
        func adapt(_ delta: Int, _ count: Int, _ first: Bool) -> Int {
            var delta = first ? delta / damp : delta / 2
            delta += delta / count
            var k = 0
            while delta > ((base - tMin) * tMax) / 2 { delta /= base - tMin; k += base }
            return k + (base - tMin + 1) * delta / (delta + skew)
        }
        let codes = input.map { Int($0.value) }
        var output = String(input.filter(\.isASCII).map(Character.init))
        let basicCount = output.count
        var handled = basicCount
        if basicCount > 0 { output.append("-") }
        var n = 128, delta = 0, bias = 72
        while handled < codes.count {
            guard let m = codes.filter({ $0 >= n }).min() else { return nil }
            delta += (m - n) * (handled + 1)
            n = m
            for c in codes {
                if c < n { delta += 1 }
                if c == n {
                    var q = delta, k = base
                    while true {
                        let t = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias)
                        if q < t { break }
                        output.append(digit(t + (q - t) % (base - t)))
                        q = (q - t) / (base - t)
                        k += base
                    }
                    output.append(digit(q))
                    bias = adapt(delta, handled + 1, handled == basicCount)
                    delta = 0
                    handled += 1
                }
            }
            delta += 1
            n += 1
        }
        return output
    }
}
