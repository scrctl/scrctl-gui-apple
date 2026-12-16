import CryptoKit
import Foundation
import Observation
import ScrctlGuiCore

/// A login belongs to one HTTPS origin, realm-qualified identity and trust decision.
/// VM IDs and cluster nodes are deliberately not part of the login identity.
struct ProxmoxAccount: Hashable, Sendable {
    let host: String
    let port: UInt16
    let username: String
    let fingerprint: String?
    let tunnelID: UUID?

    // Keep the credential separate from other protocols and never reuse it
    // across a change of HTTPS origin, account or certificate trust.
    var passwordKind: String {
        let fields = [host, String(port), username, fingerprint ?? ""] + (tunnelID.map { [$0.uuidString] } ?? [])
        let key = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return "pve-" + Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
    }

    static func qualifiedUser(_ input: String) -> String {
        let user = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return user.isEmpty || user.contains("@") ? user : user + "@pam"
    }

    init?(_ profile: ConnectionProfile) {
        let host = profile.trimmedHost
        let user = Self.qualifiedUser(profile.username)
        guard profile.usesProxmox, !host.isEmpty, !host.contains(where: \.isWhitespace),
              host.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\?#@")) == nil,
              let port = UInt16(exactly: profile.connectionPort), port > 0,
              let at = user.lastIndex(of: "@"), at != user.startIndex, user.index(after: at) != user.endIndex,
              !user.contains(where: \.isWhitespace) else { return nil }
        self.host = host.lowercased()
        self.port = port
        self.username = user
        self.fingerprint = profile.proxmoxFingerprint
        self.tunnelID = profile.tunnelID
    }
}

enum ProxmoxError: LocalizedError {
    case settings, certificate, verify(String), changed, login, list, console, network

    var errorDescription: String? {
        switch self {
        case .settings:
            String(localized: "Check the Proxmox VE address, user name and virtual machine.")
        case .certificate:
            String(localized: "Could not check the Proxmox VE certificate. Check the host and HTTPS port.")
        case .verify, .changed:
            String(localized: "The Proxmox VE certificate has changed. Edit the connection and verify the fingerprint.")
        case .login:
            String(localized: "Proxmox VE rejected the login or the session expired. Sign in again.")
        case .list:
            String(localized: "Could not load virtual machines. Check your Proxmox VE permissions.")
        case .console:
            String(localized: "Could not open the console. Check that the VM is running, SPICE is enabled and you have console access.")
        case .network:
            String(localized: "Could not reach Proxmox VE. Check the address and network connection.")
        }
    }
}

/// In-memory only. UI and transport share the opaque Core client, never the password or a .vv file.
@MainActor @Observable
public final class ProxmoxSessions {
    public static let shared = ProxmoxSessions()

    private var signedOut: Set<ProxmoxAccount> = []
    private var clients: [ProxmoxAccount: any ProxmoxClientProtocol] = [:]
    private let certificate: @MainActor (ProxmoxAccount) async throws -> String
    private let login: @MainActor (ProxmoxAccount, String) async throws -> any ProxmoxClientProtocol

    init(
        certificate: @escaping @MainActor (ProxmoxAccount) async throws -> String = {
            try await proxmoxCertificate(host: $0.host, port: $0.port)
        },
        login: @escaping @MainActor (ProxmoxAccount, String) async throws -> any ProxmoxClientProtocol = {
            try await proxmoxLogin(host: $0.host, port: $0.port, username: $0.username,
                                   password: $1, fingerprint: $0.fingerprint)
        }
    ) {
        self.certificate = certificate
        self.login = login
    }

    func signedIn(_ account: ProxmoxAccount) -> Bool { clients[account] != nil }
    func signOut(_ account: ProxmoxAccount) {
        signedOut.insert(account)
        forget(account)
    }

    func canAutoLogin(_ account: ProxmoxAccount) -> Bool {
        !signedIn(account) && !signedOut.contains(account)
    }

    func forget(_ account: ProxmoxAccount) { clients[account] = nil }

    private var generations: [UUID: Int] = [:]

    func invalidate(tunnelID: UUID) {
        generations[tunnelID, default: 0] += 1
        clients = clients.filter { $0.key.tunnelID != tunnelID }
    }

    private func client(_ account: ProxmoxAccount, password: String?,
                        tunnel: TunnelConfiguration?) async throws -> any ProxmoxClientProtocol {
        guard (account.tunnelID == nil) == (tunnel == nil) else { throw TunnelFailure.unavailable }
        let generation = account.tunnelID.flatMap { generations[$0] }

        try Task.checkCancellation()
        if let cached = clients[account] { return cached }
        guard let password, !password.isEmpty else {
            throw RemoteSessionFailure(kind: .missingPassword, reason: "")
        }
        let route = try await tunnel?.openRoute()
        try Task.checkCancellation()
        let observed: String
        do {
            if let route {
                observed = try await route.certificate(host: account.host, port: account.port)
            } else {
                observed = try await certificate(account)
            }
        } catch {
            throw ProxmoxError.certificate
        }
        try Task.checkCancellation()
        if !observed.isEmpty && observed != account.fingerprint { throw ProxmoxError.verify(observed) }
        // A pinned origin must not silently revert to system trust.
        if observed.isEmpty, account.fingerprint != nil { throw ProxmoxError.changed }
        do {
            let authenticated: any ProxmoxClientProtocol
            if let route {
                authenticated = try await route.login(host: account.host, port: account.port,
                                                       username: account.username, password: password,
                                                       fingerprint: account.fingerprint)
            } else {
                authenticated = try await login(account, password)
            }
            guard generation == account.tunnelID.flatMap({ generations[$0] }) else { throw CancellationError() }
            try Task.checkCancellation()
            signedOut.remove(account)
            clients[account] = authenticated
            return authenticated
        } catch {
            throw translate(error, fallback: .login)
        }
    }

    func machines(_ account: ProxmoxAccount, password: String, tunnel: TunnelConfiguration? = nil) async throws -> [ProxmoxMachine] {
        let client = try await client(account, password: password, tunnel: tunnel)
        do {
            return try await client.machines()
        } catch {
            throw translate(error, fallback: .list, account: account, client: client)
        }
    }

    public func openConsole(profile: ConnectionProfile, password: String?, tunnel: TunnelConfiguration? = nil) async throws -> SpiceViewerFile {
        try profile.validateTunnel(tunnel)
        guard profile.isValid, let account = ProxmoxAccount(profile), let vmID = profile.proxmoxVMID else {
            throw ProxmoxError.settings
        }
        let client = try await client(account, password: password, tunnel: tunnel)
        do {
            return try await client.openConsole(vmId: vmID)
        } catch {
            throw translate(error, fallback: .console, account: account, client: client)
        }
    }

    private func translate(_ error: Error, fallback: ProxmoxError,
                           account: ProxmoxAccount? = nil, client: (any ProxmoxClientProtocol)? = nil) -> Error {
        if error is CancellationError || Task.isCancelled { return CancellationError() }
        guard case let SessionFailure.Session(kind, _) = error else { return fallback }
        switch kind {
        case .authenticationFailed:
            if let account, let client, clients[account] === client { forget(account) }
            return RemoteSessionFailure(kind: .authenticationFailed, reason: "")
        case .network, .connectionRefused, .tunnel, .sshTunnel:
            if account?.tunnelID != nil, let account, let client, clients[account] === client { forget(account) }
            return ProxmoxError.network
        case .invalidInput:
            if let account, let client, clients[account] === client {
                forget(account)
                return ProxmoxError.changed
            }
            return ProxmoxError.settings
        default: return fallback
        }
    }
}
