import XCTest
import Synchronization
@testable import ScrctlGuiUI

@MainActor
final class TunnelTests: XCTestCase {
    func testConnectionSourcesResolveToEngines() {
        XCTAssertEqual(ConnectionProfile(name: "Legacy", host: "desktop.invalid").engine, .vnc)
        XCTAssertEqual(DesktopProtocol.macHighPerformance.engine, .macHighPerformance)
        XCTAssertEqual(DesktopProtocol.spice.engine, DesktopProtocol.proxmox.engine)
        XCTAssertEqual(DesktopProtocol.proxmox.engine, .spice)
        XCTAssertFalse(SessionEngine.xdb.accepts([.tcpStream, .udpDatagrams]))
    }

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
        XCTAssertEqual(hp.availableTunnelKinds, [.wireGuard, .openVPN])
        var profile = ConnectionProfile(name: "Mac", host: "10.0.0.2", protocolKind: hp, username: "alice")
        XCTAssertTrue(profile.normalized().isValid)
        let secrets = TunnelSecrets(read: { _ in
            XCTFail("Unsupported routes must be rejected before reading secrets")
            return nil
        }, write: { _, _ in false }, remove: { _ in false })
        for kind in [TunnelKind.ssh] {
            let tunnel = NamedTunnel(name: "Test", kind: kind)
            profile.tunnelID = tunnel.id
            let saved = profile.normalized()
            XCTAssertEqual(saved.tunnelID, tunnel.id)
            XCTAssertTrue(saved.isValid) // named routes require resolution against the store
            XCTAssertThrowsError(try saved.resolveTunnel(in: [tunnel], using: secrets))
            XCTAssertThrowsError(try saved.validateTunnel(nil))
        }
    }

    func testHPKeychainScopeAndCleanup() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("library.json")
        let store = ConnectionStore(fileURL: file, seedDemoData: false)
        var vault = [HPAccount: String]()
        store.hpSecrets = HPSecrets(read: { vault[$0] }, write: { vault[$0] = $1; return true },
                                    remove: { vault[$0] = nil; return true })
        var hp = ConnectionProfile(name: "Mac", host: "10.0.0.8", protocolKind: .macHighPerformance, username: "alice")
        store.add(hp)
        XCTAssertNil(store.hpPassword(for: hp))
        XCTAssertTrue(store.rememberHPPassword(for: hp, revision: nil, password: "hp-fixture"))
        XCTAssertEqual(store.hpPassword(for: hp), "hp-fixture")
        let copy = try XCTUnwrap(store.duplicate(id: hp.id))
        XCTAssertNil(store.hpPassword(for: copy))
        XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("hp-fixture"))
        for change in 0..<4 {
            let old = hp
            switch change {
            case 0: hp.username = "bob"
            case 1: hp.host = "10.0.0.9"
            case 2: hp.protocolKind = .vnc
            default: hp.tunnelID = UUID()
            }
            store.update(hp)
            XCTAssertTrue(vault.isEmpty)
            XCTAssertFalse(store.rememberHPPassword(for: old, revision: nil, password: "stale"))
            hp = old
            store.update(hp)
            XCTAssertTrue(store.rememberHPPassword(for: hp, revision: nil, password: "hp-fixture"))
        }
        store.delete(id: hp.id)
        XCTAssertTrue(vault.isEmpty)
        XCTAssertFalse(ConnectionProfile.validHPPassword(String(repeating: "é", count: 32)))
        XCTAssertFalse(ConnectionProfile.validHPPassword("a\0b"))
    }

    func testHPForgetsPasswordWhenTunnelIsReplaced() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ConnectionStore(fileURL: dir.appendingPathComponent("library.json"), seedDemoData: false)
        store.tunnelSecrets = TunnelSecrets(read: { _ in nil }, write: { _, _ in true }, remove: { _ in true })
        var vault = [HPAccount: String]()
        store.hpSecrets = HPSecrets(read: { vault[$0] }, write: { vault[$0] = $1; return true },
                                    remove: { vault[$0] = nil; return true })
        let vpn = try store.saveTunnel(NamedTunnel(name: "VPN", kind: .wireGuard),
                                       configuration: .wireGuard("initial"))
        var hp = ConnectionProfile(name: "Mac", host: "10.0.0.8", protocolKind: .macHighPerformance, username: "alice")
        hp.tunnelID = vpn.id
        store.add(hp)
        XCTAssertTrue(store.rememberHPPassword(for: hp, revision: vpn.revision, password: "first"))
        let updated = try store.saveTunnel(vpn, configuration: .wireGuard("replacement"))
        XCTAssertTrue(vault.isEmpty)
        XCTAssertNil(store.hpPassword(for: hp))
        XCTAssertThrowsError(try store.hpTunnel(for: hp, revision: vpn.revision))
        XCTAssertFalse(store.rememberHPPassword(for: hp, revision: vpn.revision, password: "stale"))
        XCTAssertTrue(store.rememberHPPassword(for: hp, revision: updated.revision, password: "second"))
        XCTAssertEqual(store.hpPassword(for: hp), "second")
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
