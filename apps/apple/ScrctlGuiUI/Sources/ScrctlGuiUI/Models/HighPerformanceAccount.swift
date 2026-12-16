import CryptoKit
import Foundation

struct HPAccount: Hashable, Sendable {
    let id: UUID
    let kind: String

    init?(_ profile: ConnectionProfile, revision: UUID?) {
        let user = profile.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard profile.usesMacHighPerformance, !profile.hasInlineTunnel,
              ConnectionProfile.validMacHost(profile.trimmedHost), ConnectionProfile.validMacAccount(user),
              (profile.tunnelID == nil) == (revision == nil) else { return nil }
        id = profile.id
        let fields = [profile.trimmedHost, String(profile.connectionPort), user,
                      profile.tunnelID?.uuidString ?? "", revision?.uuidString ?? ""]
        let key = fields.map { "\($0.utf8.count):\($0)" }.joined()
        kind = "mac-hp-" + Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
    }
}

struct HPSecrets {
    var read: (HPAccount) -> String?
    var write: (HPAccount, String) -> Bool
    var remove: (HPAccount) -> Bool

    @MainActor static let keychain = HPSecrets(
        read: { OpenScreensCredentials.secret(kind: $0.kind, for: $0.id) },
        write: { OpenScreensCredentials.setSecret($1, kind: $0.kind, for: $0.id) },
        remove: { OpenScreensCredentials.deleteSecret(kind: $0.kind, for: $0.id) }
    )
}

extension ConnectionStore {
    public func hpTunnelRevision(_ id: UUID?) -> UUID? {
        guard let id else { return nil }
        return tunnels.first { $0.id == id && DesktopProtocol.macHighPerformance.accepts($0.kind.capabilities) }?.revision
    }

    func hpAccount(_ profile: ConnectionProfile) -> HPAccount? {
        HPAccount(profile, revision: hpTunnelRevision(profile.tunnelID))
    }

    func forgetHPPassword(_ profile: ConnectionProfile, revision: UUID? = nil) {
        if let account = HPAccount(profile, revision: revision ?? hpTunnelRevision(profile.tunnelID)) {
            _ = hpSecrets.remove(account)
        }
    }

    public func hpPassword(for profile: ConnectionProfile) -> String? {
        guard let account = hpAccount(profile), let current = connection(id: profile.id),
              hpAccount(current) == account else { return nil }
        return hpSecrets.read(account)
    }

    public func rememberHPPassword(for profile: ConnectionProfile, revision: UUID?, password: String) -> Bool {
        guard let account = HPAccount(profile, revision: revision), let current = connection(id: profile.id),
              hpAccount(current) == account, ConnectionProfile.validHPPassword(password) else { return false }
        return hpSecrets.write(account, password)
    }

    public func hpTunnel(for profile: ConnectionProfile, revision: UUID?) throws -> TunnelConfiguration? {
        guard profile.usesMacHighPerformance, profile.isValid, !profile.hasInlineTunnel,
              hpTunnelRevision(profile.tunnelID) == revision else { throw TunnelFailure.unavailable }
        let tunnel = try resolveTunnel(for: profile)
        try profile.validateTunnel(tunnel)
        return tunnel
    }
}

extension ConnectionProfile {
    public static func validHPPassword(_ password: String) -> Bool {
        (1...63).contains(password.utf8.count) && !password.utf8.contains(0)
    }
}
