import XCTest
@testable import ScrctlGuiUI

@MainActor
final class SunshineConnectionTests: XCTestCase {
    private func withLibrary(_ test: (ConnectionStore, URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.json")
        let store = ConnectionStore(fileURL: url, seedDemoData: false)
        var pairs: [SunshineAccount: Data] = [:]
        store.sunshineSecrets = SunshineSecrets(
            read: { pairs[$0] },
            write: { pairs[$0] = $1 },
            remove: { pairs.removeValue(forKey: $0) }
        )
        try test(store, url)
    }

    func testManualHostParsingMatchesCore() {
        for (entry, expected) in [
            (" Test-Host.local ", "test-host.local:47989"),
            ("host.example.:81", "host.example.:81"),
            ("192.0.2.1:57989", "192.0.2.1:57989"),
            ("[2001:db8::2]:57989", "[2001:db8::2]:57989"),
            ("::1", "[::1]:47989"),
            ("[::1]", "[::1]:47989"),
        ] {
            XCTAssertEqual(SunshineEndpoint(entry)?.address, expected)
        }
        for input in [
            "", "host:0", "host:65536", "host:+2", "host:", "host:000001", ":42",
            "https://host:47990", "user@host", "host/path", "host?key=1", "a..b", "[example]",
            "host\r\nTest: injected", "[::1]oops", "host:2:3", "123.456.789.000", "127.1",
            "-host.local", "host-.local", "[fe80::1%en0]:47989",
        ] {
            XCTAssertNil(SunshineEndpoint(input), input)
        }
    }

    func testDefaultsAndDirectConnectionOnly() throws {
        var profile = ConnectionProfile(name: "Studio", host: "host.test", protocolKind: .sunshine)
        XCTAssertEqual(profile.engine, .sunshine)
        XCTAssertEqual(profile.connectionPort, 47989)
        XCTAssertTrue(DesktopProtocol.sunshine.availableTunnelKinds.isEmpty)
        XCTAssertTrue(profile.isValid)
        XCTAssertEqual(profile.sunshineStream.width, 1920)
        XCTAssertEqual(profile.sunshineStream.height, 1080)
        XCTAssertEqual(profile.sunshineStream.fps, 60)
        XCTAssertEqual(profile.sunshineStream.bitrateKbps, 20_000)
        XCTAssertTrue(profile.sunshineStream.audio)
        XCTAssertFalse(profile.sunshineStream.preferHEVC)
        profile.disconnectAction = .logOut
        profile.username = "alice"
        XCTAssertEqual(profile.supportedDisconnectAction, .none)
        profile = profile.normalized()
        XCTAssertEqual(profile.username, "")
        XCTAssertEqual(profile.authentication, .none)
        XCTAssertFalse(profile.controls.autoReconnect)
        XCTAssertFalse(profile.controls.sharedClipboard)
        XCTAssertTrue(profile.forSession(observeOnly: true).controls.startInObserveMode)
        XCTAssertNoThrow(try profile.validateTunnel(nil))

        for route in 0...3 {
            var blocked = profile
            switch route {
            case 0: blocked.ssh = SSHProfile(enabled: true, host: "jump", username: "user")
            case 1: blocked.openVpnConfig = "client"
            case 2: blocked.wireGuardConfig = "[Interface]"
            default: blocked.tunnelID = UUID()
            }
            XCTAssertFalse(blocked.normalized().isValid)
            XCTAssertThrowsError(try blocked.validateTunnel(nil))
        }
        profile.port = 0
        XCTAssertFalse(profile.normalized().isValid)
    }

    func testSavedEndpointAndPairingAreBoundToLibraryEntry() throws {
        try withLibrary { store, url in
            let target = try XCTUnwrap(SunshineEndpoint("host.local:57989"))
            var profile = try XCTUnwrap(store.openSunshine(target))
            XCTAssertEqual(store.openSunshine(target)?.id, profile.id)
            XCTAssertNotEqual(store.resolveLink(URL(string: "vnc://host.local:57989")!)?.id, profile.id)
            let credential = Data([0, 255, 0, 0x42, 0x20, 0x36, 0x9a])
            try store.saveSunshineIdentity(credential, replacing: nil, for: profile)
            XCTAssertThrowsError(try store.saveSunshineIdentity(Data([1]), replacing: nil, for: profile))
            XCTAssertEqual(try store.sunshineIdentity(for: profile), credential)
            XCTAssertFalse(store.rememberLogin(for: profile, username: "unused", password: "forbidden"))
            profile.name = "Renamed"
            profile.sunshineStream.lowBandwidth = true
            profile.sunshineStream.preferHEVC = true
            profile.sunshineStream.audio = false
            profile.sunshineStream.bitrateMbps = 8
            store.update(profile)
            store.rememberObserveMode(true, for: profile.id)
            XCTAssertEqual(try store.sunshineIdentity(for: profile), credential)
            let data = try Data(contentsOf: url)
            let json = String(decoding: data, as: UTF8.self)
            XCTAssertFalse(json.contains(credential.base64EncodedString()))
            XCTAssertFalse(json.contains("forbidden"))
            let restored = ConnectionStore(fileURL: url, seedDemoData: false)
            let saved = try XCTUnwrap(restored.connection(id: profile.id))
            XCTAssertEqual(saved.sunshineStream, profile.sunshineStream)
            XCTAssertEqual(saved.sunshineStream.width, 1280)
            XCTAssertEqual(saved.sunshineStream.height, 720)
            XCTAssertEqual(saved.sunshineStream.fps, 30)
            XCTAssertTrue(saved.controls.startInObserveMode)

            var changed = profile
            changed.port = 47989
            store.update(changed)
            XCTAssertThrowsError(try store.sunshineIdentity(for: profile))
            XCTAssertThrowsError(try store.saveSunshineIdentity(Data([3]), replacing: credential, for: profile))
            XCTAssertNil(try store.sunshineIdentity(for: changed))
            store.update(profile)
            XCTAssertNil(try store.sunshineIdentity(for: profile))
            profile.tunnelID = UUID()
            store.update(profile)
            XCTAssertNil(store.openSunshine(target))
        }
    }

    func testOnlyTheCurrentApplicationCanBeResumed() {
        let apps = [SunshineCatalog.App(id: 18, title: "Editor"), .init(id: 18, title: "Duplicate"), .init(id: 0, title: "")]
        let available = SunshineCatalog(name: "", fingerprint: "", currentGame: 0, hevc: true, apps: apps)
        XCTAssertEqual(available.apps.map(\.id), [18])
        XCTAssertTrue(available.allows(id: 18, resume: false))
        XCTAssertFalse(available.allows(id: 18, resume: true))
        XCTAssertFalse(available.allows(id: 17, resume: false))
        let busy = SunshineCatalog(name: "", fingerprint: "", currentGame: 37, hevc: true, apps: apps)
        XCTAssertEqual(busy.currentApp?.id, 37)
        XCTAssertFalse(busy.allows(id: 18, resume: false))
        XCTAssertFalse(busy.allows(id: 37, resume: false))
        XCTAssertTrue(busy.allows(id: 37, resume: true))
    }

    func testSunshineCannotFallBackToAnRFBSimulation() {
        let profile = ConnectionProfile(name: "Game", host: "gaming.local", protocolKind: .sunshine)
        let model = SessionViewModel(profile: profile, service: MockSessionService())
        model.start()
        XCTAssertTrue(model.state.isTerminal)
        XCTAssertFalse(model.clipboardAvailable)
        XCTAssertFalse(model.sharedClipboard)
        XCTAssertNil(model.credentialChallenge)
        model.stop()
    }
}
