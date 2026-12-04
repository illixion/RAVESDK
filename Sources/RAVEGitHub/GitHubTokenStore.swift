import Foundation
import Security

/// A GitHub access token in the Keychain, one per `service`.
///
/// `AfterFirstUnlockThisDeviceOnly`: readable by a background refresh after the first unlock,
/// never synced to iCloud Keychain and never restored onto another device. A token that can read
/// a person's private repositories belongs to the device they approved it on.
public struct GitHubTokenStore: Sendable {
    public let service: String
    public let account: String

    public init(service: String, account: String = "github.com") {
        self.service = service
        self.account = account
    }

    public struct StoreError: Error, Equatable {
        public let status: OSStatus
    }

    private var identity: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    /// The saved token, or nil when none is saved (or the Keychain cannot be read).
    public func token() -> String? {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
            let data = item as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public var hasToken: Bool { token() != nil }

    public func save(_ token: String) throws {
        let data = Data(token.utf8)
        let update = SecItemUpdate(
            identity as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw StoreError(status: update) }
        var add = identity
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw StoreError(status: status) }
    }

    public func delete() {
        SecItemDelete(identity as CFDictionary)
    }
}
