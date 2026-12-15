import XCTest
@testable import ScrctlGuiUI

@MainActor
final class SpiceConnectionTests: XCTestCase {
    func testLegacyLibraryDefaultsToVNCAndProtocolPortsRemainIndependent() throws {
        let legacy = ConnectionProfile(name: "desktop", host: "desktop.test", port: 5918)
        let data = try JSONEncoder().encode(legacy)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("protocolKind"))
        var profile = try JSONDecoder().decode(ConnectionProfile.self, from: data)
        XCTAssertFalse(profile.usesSpice)
        XCTAssertEqual(profile.endpoint, "desktop.test:5918")
        profile.protocolKind = .spice
        XCTAssertEqual(profile.connectionPort, 5901)
        profile.spiceTLSPort = 6123
        profile.spiceCAPEM = " \r\n"
        XCTAssertTrue(profile.isValid)
        XCTAssertNil(profile.normalized().spiceCAPEM)
        let saved = try JSONEncoder().encode(profile.normalized())
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).lowercased().contains("ticket"))
        profile = try JSONDecoder().decode(ConnectionProfile.self, from: saved)
        XCTAssertTrue(profile.usesSpice)
        XCTAssertEqual(profile.endpoint, "SPICE TLS · desktop.test:6123")
        profile.protocolKind = .vnc
        XCTAssertEqual(profile.connectionPort, 5918)
    }

    func testInvalidPortCAAndEveryActiveTunnelAreRejected() {
        var profile = ConnectionProfile(name: "desktop", host: "desktop.test", protocolKind: .spice)
        for invalid in [0, -1, 65536] {
            profile.spiceTLSPort = invalid
            XCTAssertFalse(profile.isValid)
        }
        profile.spiceTLSPort = 65535
        XCTAssertTrue(profile.isValid)
        for invalid in ["not PEM", "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----",
                        "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----"] {
            profile.spiceCAPEM = invalid
            XCTAssertFalse(profile.isValid)
        }
        profile.spiceCAPEM = nil
        profile.ssh = SSHProfile(enabled: true, username: "example")
        XCTAssertFalse(profile.isValid)
        profile.ssh?.enabled = false
        XCTAssertTrue(profile.isValid)
        profile.wireGuardConfig = "configured"
        XCTAssertFalse(profile.isValid)
        profile.wireGuardConfig = " "
        profile.openVpnConfig = "configured"
        XCTAssertFalse(profile.isValid)
    }

    func testBonjourAndVNClinksDoNotReuseSpiceProfiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConnectionStore(fileURL: root.appendingPathComponent("library.json"), seedDemoData: false)
        let profile = ConnectionProfile(name: "spice", host: "desktop.test", protocolKind: .spice, spiceTLSPort: 5900)
        store.add(profile)
        store.syncDiscovered([DiscoveredComputer(name: "vnc", host: profile.host, port: 5900)])
        let nearby = store.profiles(in: .nearby)
        XCTAssertEqual(nearby.count, 1)
        XCTAssertEqual(nearby.first?.isDiscovered, true)
        let linked = try XCTUnwrap(store.resolveLink(URL(string: "vnc://desktop.test")!))
        XCTAssertNotEqual(linked.id, profile.id)
        XCTAssertFalse(linked.usesSpice)
    }

    func testSpiceKeepsLayoutAndInputGuardsWithoutVNCFeatures() async throws {
        let transport = SpiceSessionFixture()
        let profile = ConnectionProfile(name: "spice", host: "desktop.test", protocolKind: .spice,
                                        controls: ControlPreferences(startInObserveMode: true, sharedClipboard: true))
        let model = SessionViewModel(profile: profile, service: transport,
                                     readClipboard: { XCTFail("Unexpected clipboard access"); return nil })
        model.start()
        defer { model.stop() }
        let deadline = ContinuousClock.now + .seconds(3)
        while model.displays.isEmpty && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(model.state.isConnected)
        XCTAssertEqual(model.displays.count, 2)
        XCTAssertEqual(model.remoteCursor, CGPoint(x: 0.25, y: 0.75))
        XCTAssertFalse(model.canToggleObserveMode)
        model.toggleObserveMode()
        XCTAssertTrue(model.isObserving)
        model.setClipboardSharing(true)
        model.sendLocalClipboard()
        model.fetchRemoteClipboard()
        model.previewKeyboardTyping()
        XCTAssertFalse(model.sharedClipboard)
        XCTAssertNil(model.typingPreview)
        XCTAssertNil(model.frameUpdateMode)
        XCTAssertNil(model.diagnosticsSession)
        XCTAssertFalse(model.supportsFileTransfer)
        XCTAssertFalse(model.supportsDesktopResize)
        model.setQuality(.low)
        XCTAssertFalse(model.changingQuality)
    }
}

private actor SpiceSessionFixture: RemoteSessionProtocol, RemoteSessionService {
    let (events, output) = AsyncStream<RemoteSessionEvent>.makeStream()
    nonisolated func makeSession() -> any RemoteSessionProtocol { self }
    func connect(profile: ConnectionProfile, password: String?, macSessionChoice: MacSessionChoice?) {
        XCTAssertTrue(profile.usesSpice)
        XCTAssertFalse(profile.controls.sharedClipboard)
        XCTAssertTrue(profile.controls.startInObserveMode)
        output.yield(.state(.connected))
        output.yield(.serverFeatures(appleRemote: true, fileUpload: true, fileDownload: true))
        output.yield(.desktopResizeSupport(true))
        output.yield(.frameUpdateMode(.live, liveAvailable: true))
        output.yield(.pointerPosition(x: 0.25, y: 0.75))
        output.yield(.displays([RemoteDisplay(id: 1, name: "A", width: 400, height: 300),
                                RemoteDisplay(id: 2, name: "B", width: 400, height: 300)]))
    }
    func disconnect() { output.finish() }
    func sendPointer(_ event: PointerEvent) { XCTFail("Unexpected pointer") }
    func sendKey(_ event: RemoteKeyEvent) { XCTFail("Unexpected key") }
    func sendClipboard(_ text: String, automatic: Bool) { XCTFail("Unexpected clipboard") }
    func setClipboardSharing(_ enabled: Bool) { XCTFail("Unexpected clipboard sharing") }
    func requestClipboard() -> Bool { XCTFail("Unexpected clipboard request"); return false }
    func setObserveMode(_ observing: Bool) { XCTFail("Unexpected change to view-only session") }
    func selectDisplay(_ id: Int?) {}
}
