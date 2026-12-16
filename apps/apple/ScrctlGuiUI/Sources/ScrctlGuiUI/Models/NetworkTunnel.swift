import Foundation

/// Capabilities describe what a destination can use *inside* this tunnel.
enum TunnelCapability: Hashable, Sendable { case tcpStream, udpDatagrams }

enum TunnelKind: String, CaseIterable, Codable, Sendable {
    case ssh = "SSH", wireGuard = "WireGuard", openVPN = "OpenVPN"

    var capabilities: Set<TunnelCapability> {
        switch self {
        case .ssh: [.tcpStream]
        case .wireGuard, .openVPN: [.tcpStream] // Until the userspace stacks expose datagrams.
        }
    }
}

extension DesktopProtocol {
    func accepts(_ capabilities: Set<TunnelCapability>) -> Bool {
        switch self {
        case .vnc: capabilities.contains(.tcpStream)
        // Keep the UI and connection path consistent until every channel can use a tunnel.
        case .spice, .proxmox: false
        }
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
    case unavailable, storage, inUse, duplicate, unsupported
    var errorDescription: String? {
        switch self {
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
        guard let configuration else {
            if tunnelID != nil { throw TunnelFailure.unavailable }
            return
        }
        guard tunnelID != nil, !hasInlineTunnel, configuration.isValid,
              (protocolKind ?? .vnc).accepts(configuration.kind.capabilities)
        else { throw TunnelFailure.unsupported }
    }
}
