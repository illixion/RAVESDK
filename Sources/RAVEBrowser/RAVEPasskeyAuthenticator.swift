/*
 RAVEBrowser — the WebAuthn authenticator behind Raven's built-in passkeys.

 Builds exactly what a platform authenticator returns to a relying party, so a
 site cannot tell Raven from any other passkey provider:

 - `clientDataJSON`, serialised the way the spec's "limited verification
   algorithm" expects (`type`, `challenge`, `origin`, `crossOrigin`, in that order);
 - authenticator data: SHA-256 of the rpId, flags, a sign counter that stays 0
   (what every passkey provider sends; a counter means nothing for a key that is
   never cloned), and on registration the attested credential: AAGUID, id,
   COSE public key;
 - attestation `none`: a provider without a vendor certificate attests nothing,
   and sites that ask for more are told nothing instead (as Safari does).

 Only ES256 (P-256, COSE -7): it is what the Secure Enclave signs with, and every
 site that offers passkeys accepts it. A site listing no -7 is told
 `NotSupportedError`.

 The flags say **UP and UV always** (each ceremony is a Touch ID / Optic ID or
 device-password check), and **BE/BS never**: a Secure Enclave key cannot be
 backed up or synced, and claiming otherwise would let a site skip offering a
 recovery method it should offer.
 */

import CryptoKit
import Foundation

public enum RAVEPasskeyAuthenticator {
    /// All zeros: no registered vendor. Sites then show a generic "passkey".
    public static let aaguid = Data(count: 16)
    public static let es256: Int = -7

    struct Flags: OptionSet {
        let rawValue: UInt8
        static let userPresent = Flags(rawValue: 0x01)
        static let userVerified = Flags(rawValue: 0x04)
        static let attestedCredential = Flags(rawValue: 0x40)
    }

    // MARK: - Client data

    public static func clientDataJSON(type: String, challenge: Data, origin: RAVEPasskeyOrigin,
                                      crossOrigin: Bool = false) -> Data {
        // Hand-serialised for the field order; every value is escaped by JSON.
        func quoted(_ text: String) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes])) ?? Data("[\"\"]".utf8)
            return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
        }
        let json = "{\"type\":\(quoted(type)),\"challenge\":\(quoted(challenge.base64URL)),"
            + "\"origin\":\(quoted(origin.serialized)),\"crossOrigin\":\(crossOrigin ? "true" : "false")}"
        return Data(json.utf8)
    }

    // MARK: - Authenticator data

    static func authenticatorData(rpId: String, flags: Flags, attested: (credentialID: Data, publicKey: P256.Signing.PublicKey)? = nil) -> Data {
        var data = Data(SHA256.hash(data: Data(rpId.utf8)))
        data.append((attested == nil ? flags : flags.union(.attestedCredential)).rawValue)
        data.append(contentsOf: [0, 0, 0, 0])
        if let attested {
            data.append(aaguid)
            data.append(UInt8(attested.credentialID.count >> 8))
            data.append(UInt8(attested.credentialID.count & 0xff))
            data.append(attested.credentialID)
            data.append(coseKey(attested.publicKey))
        }
        return data
    }

    /// `{1: 2 (EC2), 3: -7 (ES256), -1: 1 (P-256), -2: x, -3: y}`, keys in
    /// CTAP2 canonical order.
    static func coseKey(_ key: P256.Signing.PublicKey) -> Data {
        let raw = key.rawRepresentation  // x ‖ y, 32 bytes each
        return CBOR.map([
            (CBOR.int(1), CBOR.int(2)),
            (CBOR.int(3), CBOR.int(-7)),
            (CBOR.int(-1), CBOR.int(1)),
            (CBOR.int(-2), CBOR.bytes(raw.prefix(32))),
            (CBOR.int(-3), CBOR.bytes(raw.suffix(32))),
        ])
    }

    /// `{"fmt": "none", "attStmt": {}, "authData": …}`, canonical order.
    static func attestationObject(authenticatorData: Data) -> Data {
        CBOR.map([
            (CBOR.text("fmt"), CBOR.text("none")),
            (CBOR.text("attStmt"), CBOR.map([])),
            (CBOR.text("authData"), CBOR.bytes(authenticatorData)),
        ])
    }

    // MARK: - Ceremonies

    public struct Registration: Equatable, Sendable {
        public var credentialID: Data
        public var clientDataJSON: Data
        public var authenticatorData: Data
        public var attestationObject: Data
        /// SubjectPublicKeyInfo DER, for `getPublicKey()`.
        public var publicKeyDER: Data
    }

    public static func register(rpId: String, origin: RAVEPasskeyOrigin, challenge: Data,
                                credentialID: Data, publicKey: P256.Signing.PublicKey) -> Registration {
        let client = clientDataJSON(type: "webauthn.create", challenge: challenge, origin: origin)
        let auth = authenticatorData(rpId: rpId, flags: [.userPresent, .userVerified],
                                     attested: (credentialID, publicKey))
        return Registration(credentialID: credentialID, clientDataJSON: client, authenticatorData: auth,
                            attestationObject: attestationObject(authenticatorData: auth),
                            publicKeyDER: publicKey.derRepresentation)
    }

    public struct Assertion: Equatable, Sendable {
        public var clientDataJSON: Data
        public var authenticatorData: Data
        /// What the key signs: authenticator data ‖ SHA-256(clientDataJSON).
        public var signedData: Data
    }

    public static func assertion(rpId: String, origin: RAVEPasskeyOrigin, challenge: Data) -> Assertion {
        let client = clientDataJSON(type: "webauthn.get", challenge: challenge, origin: origin)
        let auth = authenticatorData(rpId: rpId, flags: [.userPresent, .userVerified])
        return Assertion(clientDataJSON: client, authenticatorData: auth,
                         signedData: auth + Data(SHA256.hash(data: client)))
    }
}

// MARK: - CBOR, the few shapes WebAuthn needs

enum CBOR {
    static func int(_ value: Int) -> Data {
        value >= 0 ? head(major: 0, UInt64(value)) : head(major: 1, UInt64(-1 - value))
    }
    static func bytes<D: DataProtocol>(_ value: D) -> Data { head(major: 2, UInt64(value.count)) + Data(value) }
    static func text(_ value: String) -> Data { head(major: 3, UInt64(value.utf8.count)) + Data(value.utf8) }
    static func map(_ pairs: [(Data, Data)]) -> Data {
        pairs.reduce(head(major: 5, UInt64(pairs.count))) { $0 + $1.0 + $1.1 }
    }

    private static func head(major: UInt8, _ value: UInt64) -> Data {
        let m = major << 5
        switch value {
        case 0..<24: return Data([m | UInt8(value)])
        case 24..<0x100: return Data([m | 24, UInt8(value)])
        case 0x100..<0x10000: return Data([m | 25, UInt8(value >> 8), UInt8(value & 0xff)])
        case 0x10000..<0x1_0000_0000:
            return Data([m | 26] + (0..<4).reversed().map { UInt8((value >> (8 * UInt64($0))) & 0xff) })
        default:
            return Data([m | 27] + (0..<8).reversed().map { UInt8((value >> (8 * UInt64($0))) & 0xff) })
        }
    }
}

// MARK: - base64url

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL text: String) {
        var base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base.count % 4 != 0 { base.append("=") }
        self.init(base64Encoded: base)
    }
}
