import XCTest
import Synchronization
@testable import ScrctlGuiUI

@MainActor
final class TunnelTests: XCTestCase {
    func testProtocolChoosesUsingCapabilities() throws {
        for desktop in [DesktopProtocol.vnc, .spice, .proxmox] {
            XCTAssertFalse(desktop.accepts([]))
            XCTAssertFalse(desktop.accepts([.udpDatagrams]))
            XCTAssertTrue(desktop.accepts([.tcpStream]))
            XCTAssertTrue(desktop.accepts([.tcpStream, .udpDatagrams]))
            XCTAssertEqual(desktop.availableTunnelKinds, TunnelKind.allCases)
        }
        XCTAssertEqual(TunnelKind.ssh.capabilities, [.tcpStream])
    }

    func testMacHighPerformanceNeedsBothTransportsAndNeverBypassesATunnel() throws {
        let hp = DesktopProtocol.macHighPerformance
        XCTAssertFalse(hp.accepts([]))
        XCTAssertFalse(hp.accepts([.tcpStream]))
        XCTAssertFalse(hp.accepts([.udpDatagrams]))
        XCTAssertTrue(hp.accepts([.tcpStream, .udpDatagrams]))
        XCTAssertTrue(hp.availableTunnelKinds.isEmpty)
        var profile = ConnectionProfile(name: "Mac", host: "10.0.0.2", protocolKind: hp, username: "alice")
        XCTAssertTrue(profile.normalized().isValid)
        let secrets = TunnelSecrets(read: { _ in
            XCTFail("Unsupported routes must be rejected before reading secrets")
            return nil
        }, write: { _, _ in false }, remove: { _ in false })
        for kind in TunnelKind.allCases {
            let tunnel = NamedTunnel(name: "Test", kind: kind)
            profile.tunnelID = tunnel.id
            let saved = profile.normalized()
            XCTAssertEqual(saved.tunnelID, tunnel.id)
            XCTAssertFalse(saved.isValid)
            XCTAssertThrowsError(try saved.resolveTunnel(in: [tunnel], using: secrets))
            XCTAssertThrowsError(try saved.validateTunnel(nil))
        }
    }

    func testMissingOrIncompatibleTunnelCannotFallBackToDirect() throws {
        var profile = ConnectionProfile(host: "desktop.invalid")
        let named = NamedTunnel(name: "Home", kind: .wireGuard)
        XCTAssertNil(try profile.resolveTunnel(in: []))
        profile.tunnelID = named.id
        XCTAssertThrowsError(try profile.resolveTunnel(in: []))
        XCTAssertThrowsError(try profile.validateTunnel(nil))
        XCTAssertNoThrow(try profile.validateTunnel(.wireGuard("fixture")))
        profile.protocolKind = .proxmox
        let unavailable = TunnelSecrets(read: { _ in nil }, write: { _, _ in false }, remove: { _ in false })
        XCTAssertThrowsError(try profile.resolveTunnel(in: [named], using: unavailable))
        XCTAssertNoThrow(try profile.validateTunnel(.wireGuard("fixture")))
        XCTAssertThrowsError(try profile.validateTunnel(nil))
        profile.protocolKind = .vnc
        profile.openVpnConfig = "legacy"
        XCTAssertTrue(profile.hasTunnelConflict)
        XCTAssertThrowsError(try profile.validateTunnel(.wireGuard("fixture")))
    }

    func testProxmoxLoginAndPasswordCannotCrossRoutes() async throws {
        var profile = ConnectionProfile(name: "VM", host: "desktop.invalid", protocolKind: .proxmox, username: "alice")
        profile.proxmoxVMID = 110
        let direct = try XCTUnwrap(ProxmoxAccount(profile))
        profile.tunnelID = UUID()
        XCTAssertTrue(profile.isValid)
        let routed = try XCTUnwrap(ProxmoxAccount(profile))
        XCTAssertNotEqual(direct, routed)
        XCTAssertNotEqual(direct.passwordKind, routed.passwordKind)
        let sessions = ProxmoxSessions(certificate: { _ in XCTFail("Unexpected direct probe"); return "" },
                                       login: { _, _ in throw TunnelFailure.unavailable })
        do {
            _ = try await sessions.openConsole(profile: profile, password: "fixture")
            XCTFail("Missing route should fail")
        } catch TunnelFailure.unavailable {}
    }

    func testImportedKeyAndSystemFileAreBothValidSources() throws {
        var ssh = SSHProfile(enabled: true, host: "jump.invalid", username: "alice", authMethod: .privateKey)
        XCTAssertFalse(ssh.isValid)
        ssh.importedKeyID = UUID()
        XCTAssertTrue(ssh.isValid)
        ssh.importedKeyID = nil
        ssh.keyPath = "~/.ssh/test-fixture"
        XCTAssertTrue(ssh.isValid)
        let profile = ConnectionProfile(host: "desktop.invalid", ssh: ssh)
        let decoded = try JSONDecoder().decode(ConnectionProfile.self, from: JSONEncoder().encode(profile))
        XCTAssertNil(decoded.tunnelID)
        XCTAssertEqual(decoded.ssh, ssh)
        XCTAssertTrue(decoded.hasInlineTunnel)
    }

    func testSharedReferencePersistsAndPreventsRemovalWhileInUse() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("library.json")
        let store = ConnectionStore(fileURL: file, seedDemoData: false)
        final class Storage: Sendable { let values = Mutex<[UUID: String]>([:]) }
        let memory = Storage()
        let secrets = TunnelSecrets(
            read: { id in memory.values.withLock { $0[id] } },
            write: { id, value in memory.values.withLock { $0[id] = value }; return true },
            remove: { id in memory.values.withLock { $0.removeValue(forKey: id) != nil } }
        )
        store.tunnelSecrets = secrets
        let tunnel = try store.saveTunnel(NamedTunnel(name: "Home", kind: .wireGuard),
                                          configuration: .wireGuard("fixture-one"))
        for name in ["One", "Two"] {
            var profile = ConnectionProfile(name: name, host: "desktop.invalid")
            profile.tunnelID = tunnel.id
            store.add(profile)
        }
        let restored = ConnectionStore(fileURL: file, seedDemoData: false)
        restored.tunnelSecrets = secrets
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("fixture-one"))
        XCTAssertEqual(restored.tunnels, [tunnel])
        let update = try restored.saveTunnel(tunnel, configuration: .wireGuard("fixture-two"))
        XCTAssertNil(secrets.read(tunnel.revision))
        XCTAssertEqual(update.id, tunnel.id)
        for profile in restored.connections {
            guard case .wireGuard(let text) = try restored.resolveTunnel(for: profile) else {
                return XCTFail("Expected a shared WireGuard tunnel")
            }
            XCTAssertEqual(text, "fixture-two")
        }
        restored.tunnelSecrets.write = { _, _ in false }
        XCTAssertThrowsError(try restored.saveTunnel(update, configuration: .openVPN("invalid")))
        XCTAssertEqual(restored.tunnels, [update])
        XCTAssertEqual(restored.tunnelUsers(tunnel.id).count, 2)
        XCTAssertThrowsError(try restored.deleteTunnel(update)) { error in
            guard case TunnelFailure.inUse = error else { return XCTFail("Expected in-use protection") }
        }
    }
}
