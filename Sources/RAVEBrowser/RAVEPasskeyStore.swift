/*
 RAVEBrowser — where Raven's built-in passkeys live.

 **Each private key is a Secure Enclave key** (`SecureEnclave.P256`), created
 with `.privateKeyUsage` + `.userPresence`: it never leaves the enclave, and the
 enclave signs only after Touch ID, Optic ID or the device password, so the
 consent is enforced by hardware rather than by this code. What is stored is the
 enclave's wrapped handle (`dataRepresentation`), useless on any other device,
 beside the passkey's metadata (rpId, user handle, names) in one JSON file,
 mode 0600, in Application Support.

 **Consequences, chosen on purpose:** these passkeys are device-bound. They do
 not sync between the Mac and the headset and are not backed up (the
 authenticator says so: BE/BS are clear), so losing the device loses them, and
 the site's other sign-in methods are the recovery. They live beside 1Password's,
 not inside it: 1Password's passkeys are reachable only through Apple's
 restricted browser entitlement.

 Why not the Keychain: a data-protection keychain item needs an application
 identifier entitlement an ad-hoc build lacks, and the legacy keychain ties each
 item's ACL to the code signature, so every rebuild would prompt for each one.
 The enclave handle needs neither.
 */

import CryptoKit
import Foundation
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif

/// One stored passkey. No secret: `keyHandle` is the enclave's wrapped key.
public struct RAVEPasskeyRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: String  // credential id, base64url
    public var rpId: String
    public var userHandle: String  // base64url
    public var userName: String
    public var displayName: String
    public var keyHandle: Data
    public var created: Date
    public var lastUsed: Date?

    public var credentialID: Data { Data(base64URL: id) ?? Data() }
}

/// Signs for a passkey. The enclave in the app, a software key in tests.
public protocol RAVEPasskeyKeyring: Sendable {
    var isAvailable: Bool { get }
    /// A new key: its stored handle and public key.
    func makeKey() throws -> (handle: Data, publicKey: P256.Signing.PublicKey)
    /// Signs `data` (DER ECDSA) after the person approves `reason`.
    func sign(_ data: Data, handle: Data, reason: String) async throws -> Data
    /// Asks the person to approve `reason` (registration signs nothing).
    func confirm(reason: String) async throws
}

public enum RAVEPasskeyError: Error, Equatable, LocalizedError {
    case unavailable
    case cancelled
    case keyUnusable

    public var errorDescription: String? {
        switch self {
        case .unavailable: "this device has no Secure Enclave"
        case .cancelled: "the person did not approve"
        case .keyUnusable: "the passkey's key cannot be used on this device"
        }
    }
}

#if canImport(LocalAuthentication)
public struct RAVESecureEnclaveKeyring: RAVEPasskeyKeyring {
    public init() {}

    public var isAvailable: Bool { SecureEnclave.isAvailable }

    public func makeKey() throws -> (handle: Data, publicKey: P256.Signing.PublicKey) {
        guard SecureEnclave.isAvailable else { throw RAVEPasskeyError.unavailable }
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .userPresence], &error
        ) else { throw RAVEPasskeyError.unavailable }
        let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
        return (key.dataRepresentation, key.publicKey)
    }

    public func sign(_ data: Data, handle: Data, reason: String) async throws -> Data {
        let context = LAContext()
        context.localizedReason = reason
        // The enclave asks; this only names why. Evaluate first so a cancel is
        // a clean `cancelled` rather than an opaque CryptoKit error.
        try await evaluate(context, reason: reason)
        let key: SecureEnclave.P256.Signing.PrivateKey
        do {
            key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: handle, authenticationContext: context)
        } catch {
            throw RAVEPasskeyError.keyUnusable
        }
        do {
            return try key.signature(for: data).derRepresentation
        } catch {
            throw RAVEPasskeyError.cancelled
        }
    }

    public func confirm(reason: String) async throws {
        try await evaluate(LAContext(), reason: reason)
    }

    private func evaluate(_ context: LAContext, reason: String) async throws {
        do {
            guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else {
                throw RAVEPasskeyError.cancelled
            }
        } catch let error as RAVEPasskeyError {
            throw error
        } catch {
            throw RAVEPasskeyError.cancelled
        }
    }
}
#endif

/// A software keyring: keys in memory, approval by a closure. For tests and
/// benches only; nothing ships with it.
public final class RAVESoftwarePasskeyKeyring: RAVEPasskeyKeyring, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [Data: P256.Signing.PrivateKey] = [:]
    private let approve: @Sendable (String) -> Bool
    public private(set) var reasons: [String] = []

    public init(approve: @escaping @Sendable (String) -> Bool = { _ in true }) { self.approve = approve }

    public var isAvailable: Bool { true }

    public func makeKey() throws -> (handle: Data, publicKey: P256.Signing.PublicKey) {
        let key = P256.Signing.PrivateKey()
        let handle = Data(UUID().uuidString.utf8)
        lock.withLock { keys[handle] = key }
        return (handle, key.publicKey)
    }

    public func sign(_ data: Data, handle: Data, reason: String) async throws -> Data {
        try await confirm(reason: reason)
        guard let key = lock.withLock({ keys[handle] }) else { throw RAVEPasskeyError.keyUnusable }
        return try key.signature(for: data).derRepresentation
    }

    public func confirm(reason: String) async throws {
        lock.withLock { reasons.append(reason) }
        guard approve(reason) else { throw RAVEPasskeyError.cancelled }
    }
}

/// The passkeys this app holds, persisted as one JSON file.
@MainActor
public final class RAVEPasskeyStore {
    public static let shared = RAVEPasskeyStore(file: RAVEPasskeyStore.defaultFile)

    public let file: URL?
    public private(set) var records: [RAVEPasskeyRecord] = []

    /// `nil` keeps everything in memory (tests).
    public init(file: URL?) {
        self.file = file
        if let file, let data = try? Data(contentsOf: file),
           let decoded = try? JSONDecoder.passkeys.decode([RAVEPasskeyRecord].self, from: data) {
            records = decoded
        }
    }

    public nonisolated static var defaultFile: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("RAVEPasskeys", isDirectory: true)
            .appendingPathComponent("passkeys.json")
    }

    public func records(for rpId: String) -> [RAVEPasskeyRecord] {
        records.filter { $0.rpId == rpId }
            .sorted { ($0.lastUsed ?? $0.created) > ($1.lastUsed ?? $1.created) }
    }

    public func add(_ record: RAVEPasskeyRecord) {
        // A site registering the same account again replaces the old passkey,
        // as platform authenticators do for one rpId and user handle.
        records.removeAll { $0.rpId == record.rpId && $0.userHandle == record.userHandle }
        records.append(record)
        save()
    }

    public func markUsed(_ id: String) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].lastUsed = Date()
        save()
    }

    public func remove(_ id: String) {
        records.removeAll { $0.id == id }
        save()
    }

    private func save() {
        guard let file else { return }
        let files = FileManager.default
        try? files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        guard let data = try? JSONEncoder.passkeys.encode(records) else { return }
        let temp = file.appendingPathExtension("tmp")
        guard files.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        if files.fileExists(atPath: file.path) {
            _ = try? files.replaceItemAt(file, withItemAt: temp)
        } else {
            try? files.moveItem(at: temp, to: file)
        }
    }
}

private extension JSONEncoder {
    static var passkeys: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

private extension JSONDecoder {
    static var passkeys: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
