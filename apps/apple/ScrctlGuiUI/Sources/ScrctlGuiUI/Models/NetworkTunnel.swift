import Foundation
import ScrctlGuiCore

typealias TunnelCapability = NetworkCapability

enum TunnelKind: String, CaseIterable, Codable, Sendable {
    case ssh = "SSH", wireGuard = "WireGuard", openVPN = "OpenVPN"

    // Core reports the inner transports without loading a profile or opening a connection.
    var capabilities: Set<TunnelCapability> {
        let kind: NetworkTunnelKind = switch self {
        case .ssh: .ssh
        case .wireGuard: .wireGuard
        case .openVPN: .openVpn
        }
        return Set(networkTunnelCapabilities(kind: kind))
    }
}

struct TunnelSecrets: Sendable {
    var read: @Sendable (UUID) -> String?
    var write: @Sendable (UUID, String) -> Bool
    var remove: @Sendable (UUID) -> Bool

    static let keychain = TunnelSecrets(
        read: { OpenScreensCredentials.secret(kind: "network-tunnel", for: $0) },
        write: { OpenScreensCredentials.setSecret($1, kind: "network-tunnel", for: $0) },
        remove: { OpenScreensCredentials.deleteSecret(kind: "network-tunnel", for: $0) }
    )
}

struct NamedTunnel: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var kind: TunnelKind
    var revision = UUID()

    func configuration(using secrets: TunnelSecrets = .keychain) throws -> TunnelConfiguration {
        guard let value = secrets.read(revision),
              let config = try? JSONDecoder().decode(TunnelConfiguration.self, from: Data(value.utf8)),
              config.kind == kind, config.isValid else { throw TunnelFailure.unavailable }
        return config
    }
}

enum TunnelFailure: LocalizedError {
    case unavailable, storage, inUse, duplicate, unsupported, key
    var errorDescription: String? {
        switch self {
        case .key: String(localized: "Choose an SSH private key for this connection.")
        case .unavailable: String(localized: "Tunnel unavailable. Check its settings before connecting.")
        case .storage: String(localized: "Could not save tunnel settings.")
        case .inUse: String(localized: "Change the connections using this tunnel before deleting it.")
        case .duplicate: String(localized: "Choose a different tunnel name.")
        case .unsupported: String(localized: "This protocol does not support the selected tunnel.")
        }
    }
}

/// Only the named reference is Codable as part of the library. This payload lives in Keychain.
public enum TunnelConfiguration: Codable, Sendable {
    case ssh(SSHProfile, secret: String)
    case wireGuard(String)
    case openVPN(String)

    var kind: TunnelKind {
        switch self {
        case .ssh: .ssh
        case .wireGuard: .wireGuard
        case .openVPN: .openVPN
        }
    }

    var isValid: Bool {
        switch self {
        case .ssh(let ssh, _):
            ssh.enabled && ssh.isValid && !ssh.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .wireGuard(let text), .openVPN(let text):
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

extension SSHProfile {
    var isValid: Bool {
        !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (1...65535).contains(port) &&
            (authMethod == .password || importedKeyID != nil ||
                !keyPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

extension ConnectionProfile {
    func resolveTunnel(in tunnels: [NamedTunnel], using secrets: TunnelSecrets = .keychain) throws -> TunnelConfiguration? {
        guard let id = tunnelID else { return nil }
        guard let tunnel = tunnels.first(where: { $0.id == id }) else { throw TunnelFailure.unavailable }
        guard !hasInlineTunnel, (protocolKind ?? .vnc).accepts(tunnel.kind.capabilities)
        else { throw TunnelFailure.unsupported }
        return try tunnel.configuration(using: secrets)
    }

    public func validateTunnel(_ configuration: TunnelConfiguration?) throws {
        if usesSunshine && (hasTunnel || configuration != nil) { throw TunnelFailure.unsupported }
        guard let configuration else {
            if tunnelID != nil { throw TunnelFailure.unavailable }
            return
        }
        guard tunnelID != nil, !hasInlineTunnel, configuration.isValid,
              (protocolKind ?? .vnc).accepts(configuration.kind.capabilities)
        else { throw TunnelFailure.unsupported }
    }
}

extension TunnelConfiguration {
    public func openRoute() async throws -> NetworkRoute {
        guard isValid else { throw TunnelFailure.unavailable }
        let spec: TunnelSpec
        switch self {
        case .wireGuard(let text): spec = .wireGuard(profile: text)
        case .openVPN(let text): spec = .openVpn(profile: text)
        case .ssh(let ssh, let secret):
            let auth = try ssh.authentication(secret: secret)
            spec = .ssh(host: ssh.host, port: UInt16(ssh.port), username: ssh.username,
                        auth: auth, fingerprint: ssh.hostKeyFingerprint.isEmpty ? nil : ssh.hostKeyFingerprint)
        }
        do {
            return try await openNetworkTunnel(spec: spec)
        } catch {
            try Task.checkCancellation()
            throw TunnelFailure.unavailable
        }
    }
}

extension SSHProfile {
    public func authentication(secret: String) throws -> SshAuthConfig {
        guard authMethod == .privateKey else { return .password(password: secret) }
        let pem: String
        if let key = importedKeyID {
            guard let stored = OpenScreensCredentials.secret(kind: SSHKeyVault.secretKind, for: key),
                  !stored.isEmpty else { throw TunnelFailure.key }
            pem = stored
        } else {
            #if os(macOS)
            let path = (keyPath as NSString).expandingTildeInPath
            guard !path.isEmpty, let file = try? String(contentsOfFile: path, encoding: .utf8)
            else { throw TunnelFailure.key }
            pem = file
            #else
            throw TunnelFailure.key
            #endif
        }
        return .privateKey(pem: pem, passphrase: secret.isEmpty ? nil : secret)
    }
}
