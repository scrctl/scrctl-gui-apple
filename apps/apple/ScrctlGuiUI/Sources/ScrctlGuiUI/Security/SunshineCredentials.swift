import CryptoKit
import Foundation
import Security

/// Bind the opaque Core credential to both the saved entry and its endpoint.
/// No PIN, private key, or host-supplied name goes in the library or route.
struct SunshineAccount: Hashable, Sendable {
    let id: UUID
    let endpoint: SunshineEndpoint

    init?(_ profile: ConnectionProfile) {
        guard let endpoint = profile.sunshineEndpoint else { return nil }
        self.endpoint = endpoint
        id = profile.id
    }

    fileprivate var query: [String: Any] {
        let digest = Data(SHA256.hash(data: Data(endpoint.address.utf8))).base64EncodedString()
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.openscreens.sunshine",
            kSecAttrAccount as String: "\(id.uuidString).\(digest)",
            kSecAttrSynchronizable as String: false,
        ]
    }
}

enum SunshineCredentialError: LocalizedError {
    case changed, keychain

    var errorDescription: String? {
        switch self {
        case .changed: String(localized: "This connection has changed. Open it again.")
        case .keychain: String(localized: "Could not access the Sunshine pairing in Keychain.")
        }
    }
}

struct SunshineSecrets {
    var read: (SunshineAccount) throws -> Data?
    var write: (SunshineAccount, Data) throws -> Void
    var remove: (SunshineAccount) throws -> Void

    @MainActor static let keychain = SunshineSecrets(
        read: { account in
            var query = account.query
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = item as? Data, !data.isEmpty else {
                throw SunshineCredentialError.keychain
            }
            return data
        },
        write: { account, identity in
            let query = account.query
            let changes: [String: Any] = [
                kSecValueData as String: identity,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ]
            var status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
            if status == errSecItemNotFound {
                status = SecItemAdd(query.merging(changes) { _, new in new } as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw SunshineCredentialError.keychain }
        },
        remove: { account in
            let status = SecItemDelete(account.query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw SunshineCredentialError.keychain
            }
        }
    )
}

extension ConnectionStore {
    private func checkedSunshineAccount(for profile: ConnectionProfile) throws -> SunshineAccount {
        guard let account = SunshineAccount(profile), profile.isValid,
              let saved = connection(id: profile.id), saved.isValid,
              SunshineAccount(saved) == account else { throw SunshineCredentialError.changed }
        return account
    }

    public func sunshineIdentity(for profile: ConnectionProfile) throws -> Data? {
        try sunshineSecrets.read(checkedSunshineAccount(for: profile))
    }

    /// A delayed pairing result must not replace a newer pairing from another window.
    public func saveSunshineIdentity(_ identity: Data, replacing previous: Data?, for profile: ConnectionProfile) throws {
        let account = try checkedSunshineAccount(for: profile)
        guard !identity.isEmpty else { throw SunshineCredentialError.keychain }
        guard try sunshineSecrets.read(account) == previous else { throw SunshineCredentialError.changed }
        try sunshineSecrets.write(account, identity)
    }

    func forgetSunshineIdentity(for profile: ConnectionProfile) throws {
        guard let account = SunshineAccount(profile) else { return }
        try sunshineSecrets.remove(account)
    }
}
