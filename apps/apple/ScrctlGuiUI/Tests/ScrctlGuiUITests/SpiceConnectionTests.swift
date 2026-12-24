import XCTest
import protocol ScrctlGuiCore.ProxmoxClientProtocol
import struct ScrctlGuiCore.ProxmoxMachine
import enum ScrctlGuiCore.SessionFailure
import class ScrctlGuiCore.SpiceViewerFile
@testable import ScrctlGuiUI

@MainActor
final class SpiceConnectionTests: XCTestCase {
    func testNewHPFollowsDisplayWithoutOverridingExistingModes() {
        var hp = ConnectionProfile(name: "Mac", host: "mac.local", protocolKind: .macHighPerformance, username: "alice")
        XCTAssertEqual(hp.normalized().macDisplaySize, .fit)
        #if os(macOS)
        XCTAssertTrue(hp.normalized().followsHPWindow)
        #endif
        hp.macDisplaySize = .fullHD
        XCTAssertFalse(hp.normalized().followsHPWindow)
        XCTAssertEqual(hp.normalized().macDisplaySize, .fullHD)
        hp.macDisplaySize = .fit
        hp.hpFitWindow = false
        XCTAssertFalse(hp.normalized().followsHPWindow)
    }

    private func proxmoxProfile() -> ConnectionProfile {
        var profile = ConnectionProfile(name: "Desktop VM", host: "cluster.invalid", protocolKind: .proxmox,
                                        platform: .generic, username: "alice@pam")
        profile.proxmoxVMID = 110
        profile.createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        return profile
    }

    func testProxmoxLibraryDefaultsToPAMAndStoresOnlyMetadata() throws {
        var profile = proxmoxProfile()
        XCTAssertTrue(profile.usesSpice)
        XCTAssertTrue(profile.isValid)
        XCTAssertEqual(profile.connectionPort, 8006)
        XCTAssertTrue(profile.endpoint.contains("VM 110"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("library.json")
        let store = ConnectionStore(fileURL: file, seedDemoData: false)
        store.add(profile.normalized())
        XCTAssertFalse(store.rememberLogin(for: profile, username: profile.username, password: "not-persistent"))
        let json = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        XCTAssertFalse(json.contains("not-persistent"))
        XCTAssertFalse(json.lowercased().contains("ticket"))
        XCTAssertEqual(ConnectionStore(fileURL: file, seedDemoData: false).connection(id: profile.id), profile.normalized())
        XCTAssertNotEqual(store.resolveLink(URL(string: "vnc://cluster.invalid:8006")!)?.id, profile.id)
        profile.username = " root "
        XCTAssertEqual(ProxmoxAccount(profile)?.username, "root@pam")
        XCTAssertEqual(profile.normalized().username, "root@pam")
        profile.username = "alice@custom"
        XCTAssertEqual(profile.normalized().username, "alice@custom")
        profile.username = "alice@"
        XCTAssertFalse(profile.isValid)
        profile.username = "alice@pam"
        profile.proxmoxVMID = nil
        XCTAssertFalse(profile.isValid)
        profile.proxmoxVMID = 110
        profile.proxmoxPort = 65536
        XCTAssertFalse(profile.isValid)
        profile.protocolKind = .vnc
        XCTAssertNil(profile.normalized().proxmoxVMID)
        XCTAssertNil(profile.normalized().proxmoxPort)
    }

    @MainActor
    func testTemporaryProxmoxPasswordIsNotSaved() throws {
        let profile = proxmoxProfile()
        let account = try XCTUnwrap(ProxmoxAccount(profile))
        let lookup = ProxmoxLookup()
        lookup.editPassword("temporary")
        XCTAssertEqual(lookup.passwordChange(for: account), .unchanged)
        lookup.setRememberPassword(true)
        XCTAssertEqual(lookup.passwordChange(for: account), .save)
        lookup.setRememberPassword(false)
        XCTAssertTrue(lookup.password.isEmpty)
        lookup.clear()
        lookup.restore(profile) { _, _ in "fixture" }
        XCTAssertTrue(lookup.rememberPassword)
        lookup.setRememberPassword(false)
        lookup.editPassword("temporary")
        XCTAssertEqual(lookup.passwordChange(for: account), .remove)
    }

    @MainActor
    func testGlobalUsernames() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["mac", "shared"], forKey: "recentUsers.macHighPerformance")
        defaults.set(["shared"], forKey: "recentUsers.vnc")
        XCTAssertEqual(RecentUsernames.names(.proxmox, defaults: defaults), ["shared", "mac"])
        RecentUsernames.record("mac", for: .vnc, defaults: defaults)
        XCTAssertEqual(RecentUsernames.names(.macHighPerformance, defaults: defaults), ["mac", "shared"])
        RecentUsernames.record("mac", for: .proxmox, remove: true, defaults: defaults)
        XCTAssertEqual(RecentUsernames.names(.vnc, defaults: defaults), ["shared"])
    }

    @MainActor
    func testPasswordReuseRequiresSameMacAndAccount() {
        let hp = ConnectionProfile(name: "mac", host: "10.0.0.1", protocolKind: .macHighPerformance, username: "user")
        var vnc = ConnectionProfile(name: "mac", host: "10.0.0.1", username: "user")
        XCTAssertTrue(ConnectionEditorView.sameMacAccount(hp, vnc))
        vnc.username = "other"
        XCTAssertFalse(ConnectionEditorView.sameMacAccount(hp, vnc))
        vnc.username = "user"
        vnc.port = 5901
        XCTAssertFalse(ConnectionEditorView.sameMacAccount(hp, vnc))
        vnc.port = 5900
        vnc.host = "10.0.0.2"
        XCTAssertFalse(ConnectionEditorView.sameMacAccount(hp, vnc))
    }

    @MainActor
    func testUsernameSelectionKeepsHostAndPort() {
        let address = RecentUsernames.address("vnc://old@[::1]:5901", with: "a@b")
        XCTAssertEqual(VNCLink.parse(userInput: address)?.username, "a@b")
        XCTAssertEqual(VNCLink.parse(userInput: address)?.port, 5901)
        XCTAssertEqual(RecentUsernames.address("mac.local", with: "user"), "user@mac.local")
    }

    func testProxmoxPasswordFollowsExplicitEditsAndIsBoundToAccount() throws {
        let profile = proxmoxProfile()
        let account = try XCTUnwrap(ProxmoxAccount(profile))
        let lookup = ProxmoxLookup()
        lookup.restore(profile) { kind, id in
            XCTAssertEqual(id, profile.id)
            XCTAssertEqual(kind, account.passwordKind)
            return "fixture"
        }
        XCTAssertEqual(lookup.password, "fixture")
        XCTAssertEqual(lookup.passwordChange(for: account), .unchanged)
        lookup.editPassword("new")
        lookup.restore(profile) { _, _ in XCTFail("Overwrote edited password"); return nil }
        XCTAssertEqual(lookup.passwordChange(for: account), .save)
        lookup.clear(keepingPassword: true)
        XCTAssertEqual(lookup.password, "new")
        lookup.editPassword("")
        XCTAssertEqual(lookup.passwordChange(for: account), .remove)
        lookup.clear()
        XCTAssertEqual(lookup.passwordChange(for: account), .unchanged)
        XCTAssertTrue(lookup.password.isEmpty)

        var changed = profile
        changed.proxmoxVMID = 203
        changed.username = "alice"
        XCTAssertEqual(ProxmoxAccount(changed)?.passwordKind, account.passwordKind)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConnectionStore(fileURL: root.appendingPathComponent("library.json"), seedDemoData: false)
        store.add(profile)
        for change in 0...3 {
            changed = profile
            switch change {
            case 0: changed.host = "other.invalid"
            case 1: changed.proxmoxPort = 8443
            case 2: changed.username = "alice@pve"
            default: changed.proxmoxFingerprint = "new-pin"
            }
            XCTAssertNotEqual(try XCTUnwrap(ProxmoxAccount(changed)).passwordKind, account.passwordKind)
            XCTAssertFalse(store.rememberProxmoxPassword(for: changed, password: "fixture"))
        }
    }

    func testExplicitProxmoxSignOutRequiresManualLogin() async throws {
        let client = ProxmoxFixture()
        let sessions = ProxmoxSessions(certificate: { _ in "" }, login: { _, _ in client })
        let account = try XCTUnwrap(ProxmoxAccount(proxmoxProfile()))
        XCTAssertTrue(sessions.canAutoLogin(account))
        _ = try await sessions.machines(account, password: "fixture")
        XCTAssertFalse(sessions.canAutoLogin(account))
        sessions.signOut(account)
        XCTAssertFalse(sessions.signedIn(account))
        XCTAssertFalse(sessions.canAutoLogin(account))
        _ = try await sessions.machines(account, password: "fixture")
        sessions.forget(account)
        XCTAssertTrue(sessions.canAutoLogin(account))
    }

    func testProxmoxChecksPinBeforeLoginAndSeparatesAccounts() async throws {
        let client = ProxmoxFixture()
        var logins = 0
        let pin = Array(repeating: "AB", count: 32).joined(separator: ":")
        let sessions = ProxmoxSessions(certificate: { _ in pin }, login: { account, password in
            logins += 1
            XCTAssertEqual(account.fingerprint, pin)
            XCTAssertEqual(password, "one-use")
            return client
        })
        var profile = proxmoxProfile()
        for old in [nil, "changed"] {
            profile.proxmoxFingerprint = old
            do {
                _ = try await sessions.openConsole(profile: profile, password: "one-use")
                XCTFail("Unconfirmed certificate accepted")
            } catch ProxmoxError.verify(let observed) {
                XCTAssertEqual(observed, pin)
            }
        }
        XCTAssertEqual(logins, 0)
        profile.proxmoxFingerprint = pin
        let account = try XCTUnwrap(ProxmoxAccount(profile))
        let machines = try await sessions.machines(account, password: "one-use")
        XCTAssertEqual(machines.map(\.vmId), [203, 110])
        _ = try await sessions.openConsole(profile: profile, password: nil)
        profile.proxmoxVMID = 203
        _ = try await sessions.openConsole(profile: profile, password: nil)
        _ = try await sessions.openConsole(profile: profile, password: nil)
        XCTAssertEqual(logins, 1)
        let ids = await client.opened
        XCTAssertEqual(ids, [110, 203, 203])
        for change in 0...3 {
            var other = profile
            switch change {
            case 0: other.host = "other.invalid"
            case 1: other.proxmoxPort = 8443
            case 2: other.username = "alice@pve"
            default: other.proxmoxFingerprint = nil
            }
            XCTAssertFalse(sessions.signedIn(try XCTUnwrap(ProxmoxAccount(other))))
        }
        await client.expire()
        for expected in [RemoteFailureKind.authenticationFailed, .missingPassword] {
            do {
                _ = try await sessions.openConsole(profile: profile, password: nil)
                XCTFail("Expected a new login")
            } catch let error as RemoteSessionFailure {
                XCTAssertEqual(error.kind, expected)
            }
        }
        XCTAssertFalse(sessions.signedIn(account))
    }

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

    func testMacHighPerformanceHasIndependentRoutingAndNoVNCFallback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("library.json")
        let store = ConnectionStore(fileURL: file, seedDemoData: false)
        var hp = ConnectionProfile(name: "Mac", host: " 10.24.24.3 ", port: 5905,
                                   protocolKind: .macHighPerformance, username: " alice ")
        hp.macDisplaySize = .ultraHD
        hp = hp.normalized()
        XCTAssertTrue(hp.isValid)
        XCTAssertEqual(hp.connectionPort, 5900)
        XCTAssertFalse(hp.usesVNC)
        XCTAssertFalse(hp.usesSpice)
        XCTAssertEqual(hp.authentication, .macOSAccount)
        store.add(hp)
        let restored = ConnectionStore(fileURL: file, seedDemoData: false).connection(id: hp.id)
        XCTAssertEqual(restored?.macDisplaySize, .ultraHD)
        XCTAssertEqual(restored?.protocolKind, .macHighPerformance)
        XCTAssertFalse(store.rememberLogin(for: hp, username: "alice", password: "unused"))
        hp.port = 5900
        store.update(hp)
        store.syncDiscovered([DiscoveredComputer(name: "VNC", host: hp.host, port: 5900)])
        XCTAssertEqual(store.profiles(in: .nearby).filter(\.isDiscovered).count, 1)
        let vnc = try XCTUnwrap(store.resolveLink(URL(string: "vnc://alice@10.24.24.3")!))
        XCTAssertTrue(vnc.usesVNC)
        XCTAssertNotEqual(vnc.id, hp.id)
        var stale = hp
        stale.protocolKind = nil
        XCTAssertFalse(store.rememberLogin(for: stale, username: "alice", password: "unused"))
        hp.wireGuardConfig = "configured"
        XCTAssertFalse(hp.isValid)
        hp.wireGuardConfig = nil
        hp.openVpnConfig = "configured"
        XCTAssertFalse(hp.isValid)
    }

    func testSavedHPLoginCancellationAndReopenKeepProfileIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("library.json")
        let store = ConnectionStore(fileURL: file, seedDemoData: false)
        var hp = ConnectionProfile(name: "Test Mac", host: "10.0.0.8", port: 5900,
                                   protocolKind: .macHighPerformance, username: "alice")
        hp.macDisplaySize = .ultraHD
        store.add(hp.normalized())
        // Merely opening the password prompt must not update recents.
        let restored = ConnectionStore(fileURL: file, seedDemoData: false)
        let pending = try XCTUnwrap(restored.connection(id: hp.id))
        XCTAssertNil(pending.lastConnectedAt)
        XCTAssertFalse(restored.rememberLogin(for: pending, username: "alice", password: "test-value"))
        // A restored HP ID cannot silently open the default VNC transport.
        let unavailable = SessionViewModel(profile: pending, connectionStore: restored)
        unavailable.start()
        XCTAssertTrue(unavailable.state.isTerminal)
        XCTAssertNil(unavailable.frameSize)
        XCTAssertFalse(unavailable.shouldWatchClipboard)
        unavailable.stop()
        XCTAssertNil(restored.connection(id: pending.id)?.lastConnectedAt)
        restored.markConnected(id: hp.id)
        let reopened = ConnectionStore(fileURL: file, seedDemoData: false)
        let profile = try XCTUnwrap(reopened.connection(id: hp.id))
        XCTAssertNotNil(profile.lastConnectedAt)
        XCTAssertTrue(profile.isValid && profile.usesMacHighPerformance)
        XCTAssertEqual(profile.macDisplaySize, .ultraHD)
        XCTAssertEqual(profile.username, "alice")
        XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("test-value"))
    }

    func testMacLANAndAccountValidation() {
        for host in ["10.0.0.1", "192.168.0.1", "172.16.0.1", "172.31.255.254"] {
            XCTAssertTrue(ConnectionProfile.validMacHost(host))
        }
        for host in ["127.0.0.1", "10.2.03.1", "172.32.0.1", "10.2.3", "192.168.0.1:5900", "example.org"] {
            XCTAssertFalse(ConnectionProfile.validMacHost(host))
        }
        XCTAssertTrue(ConnectionProfile.validMacAccount("远程用户"))
        XCTAssertFalse(ConnectionProfile.validMacAccount("a\0b"))
        XCTAssertFalse(ConnectionProfile.validMacAccount(String(repeating: "文", count: 22)))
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

    private func waitFor(_ condition: () async -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("SPICE session did not reach the expected state", line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testSpiceAudioIsOptInAndFilePickerConsentIsSessionScoped() async throws {
        let transport = AgentFixture()
        let profile = ConnectionProfile(host: "desktop.test", protocolKind: .spice)
        let model = SessionViewModel(profile: profile, service: transport)
        model.start()
        defer { model.stop() }
        try await waitFor { model.state.isConnected }
        XCTAssertFalse(model.supportsSpiceAudio)
        model.setSpiceAudio(true)
        transport.output.yield(.spiceAudio(available: true, enabled: false))
        transport.output.yield(.spiceAgent(clipboard: false, resize: false, upload: true))
        try await waitFor { model.supportsFileUpload }
        XCTAssertTrue(model.supportsSpiceAudio)
        XCTAssertFalse(model.spiceAudioEnabled)
        model.setSpiceAudio(true)
        try await waitFor { model.spiceAudioEnabled && !model.changingSpiceAudio }
        model.setSpiceAudio(false)
        try await waitFor { !model.spiceAudioEnabled && !model.changingSpiceAudio }
        let audio = await transport.audio
        XCTAssertEqual(audio, [true, false])

        let file = URL(fileURLWithPath: "/tmp/example.txt")
        let oldContext = model.spiceUploadContext
        model.uploadFiles([file]) // VNC drop route must not start a SPICE transfer.
        model.sendSelectedSpiceFile([file, file], context: oldContext)
        XCTAssertFalse(model.hasActiveTransfers)
        model.toggleObserveMode()
        model.sendSelectedSpiceFile([file], context: model.spiceUploadContext)
        XCTAssertFalse(model.hasActiveTransfers)
        model.toggleObserveMode()
        model.sendSelectedSpiceFile([file], context: oldContext)
        XCTAssertFalse(model.hasActiveTransfers)
        model.sendSelectedSpiceFile([file], context: model.spiceUploadContext)
        try await waitFor { await transport.uploads == 1 }
        XCTAssertTrue(model.hasActiveTransfers)
        XCTAssertTrue(model.sentFiles.isEmpty)
        model.cancelSpiceUpload()
        try await waitFor { !model.hasActiveTransfers }
        XCTAssertTrue(model.sentFiles.isEmpty)
        model.sendSelectedSpiceFile([file], context: model.spiceUploadContext)
        try await waitFor { model.sentFiles.count == 1 }
        XCTAssertEqual(model.sentFiles.first?.name, "example.txt")
        let context = model.spiceUploadContext
        transport.output.yield(.spiceAgent(clipboard: false, resize: false, upload: false))
        try await waitFor { !model.supportsFileUpload }
        XCTAssertNotEqual(model.spiceUploadContext, context)
    }

    func testTemporarySpiceClipboardRequiresExplicitActionAndFreshAgent() async throws {
        let transport = AgentFixture(temporary: true)
        var profile = ConnectionProfile(host: "desktop.test", protocolKind: .spice)
        profile.controls.spiceSharedClipboard = true // Even a stray profile flag must not opt a .vv in.
        var local = "本地 👋"
        var reads = 0
        let model = SessionViewModel(profile: profile, service: transport,
                                     readClipboardChangeCount: { XCTFail("Unexpected poll"); return 0 },
                                     readClipboard: { reads += 1; return local }, writeClipboard: { local = $0 })
        model.start()
        defer { model.stop() }
        try await waitFor { model.state.isConnected }
        model.sendLocalClipboard()
        model.fetchRemoteClipboard()
        XCTAssertFalse(model.clipboardAvailable)
        transport.output.yield(.spiceAgent(clipboard: true, resize: false, upload: false))
        transport.output.yield(.clipboardRequest)
        transport.output.yield(.clipboard("unsolicited"))
        transport.output.yield(.spiceAgent(clipboard: true, resize: true, upload: false))
        try await waitFor { model.supportsDesktopResize }
        XCTAssertTrue(model.clipboardAvailable)
        XCTAssertFalse(model.canShareClipboard)
        model.setClipboardSharing(true)
        XCTAssertFalse(model.sharedClipboard)
        XCTAssertFalse(model.shouldWatchClipboard)
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(local, "本地 👋")
        model.sendLocalClipboard()
        try await waitFor { await transport.manual == ["本地 👋"] }
        model.fetchRemoteClipboard()
        try await waitFor { await transport.requests == 1 }
        transport.output.yield(.clipboard("远程 🐢"))
        try await waitFor { local == "远程 🐢" }
        model.fetchRemoteClipboard()
        try await waitFor { await transport.requests == 2 }
        transport.output.yield(.spiceAgent(clipboard: false, resize: false, upload: false))
        transport.output.yield(.spiceAgent(clipboard: true, resize: false, upload: false))
        transport.output.yield(.clipboard("late reply"))
        transport.output.yield(.spiceAgent(clipboard: false, resize: false, upload: false))
        try await waitFor { !model.clipboardAvailable }
        XCTAssertEqual(local, "远程 🐢")
        XCTAssertEqual(reads, 1)
    }

    func testSpiceSharingRequiresExplicitOptInAndIgnoresGuestRequests() async throws {
        var profile = ConnectionProfile(host: "desktop.test", protocolKind: .spice)
        XCTAssertTrue(profile.controls.sharedClipboard)
        XCTAssertNil(profile.controls.spiceSharedClipboard)
        let transport = AgentFixture()
        var changeCount = 0
        var local = "before"
        var reads = 0
        let model = SessionViewModel(profile: profile, service: transport,
                                     readClipboardChangeCount: { changeCount },
                                     readClipboard: { reads += 1; return local },
                                     writeClipboard: { local = $0; changeCount += 1 })
        model.start()
        defer { model.stop() }
        try await waitFor { model.state.isConnected }
        transport.output.yield(.spiceAgent(clipboard: true, resize: false, upload: false))
        try await waitFor { model.clipboardAvailable }
        XCTAssertFalse(model.sharedClipboard)
        model.setClipboardSharing(true)
        try await waitFor { await transport.toggles == [true] }
        transport.output.yield(.clipboardRequest)
        transport.output.yield(.clipboard("from guest"))
        try await waitFor { local == "from guest" }
        XCTAssertEqual(reads, 0)
        local = "changed"
        changeCount += 1
        let watch = Task { await model.watchLocalClipboard() }
        defer { watch.cancel() }
        try await waitFor { await transport.automatic == ["changed"] }
        model.setClipboardSharing(false)
        try await waitFor { await transport.toggles == [true, false] }
        XCTAssertFalse(model.shouldWatchClipboard)
        profile.controls.spiceSharedClipboard = true
        let data = try JSONEncoder().encode(profile.normalized())
        let saved = try JSONDecoder().decode(ConnectionProfile.self, from: data)
        XCTAssertEqual(saved.controls.spiceSharedClipboard, true)
        profile.protocolKind = .vnc
        XCTAssertNil(profile.normalized().controls.spiceSharedClipboard)
    }

    func testSpiceResizeRequiresSingleScreenAndStopsOnLossOfAgentOrControl() async throws {
        let transport = AgentFixture()
        let profile = ConnectionProfile(host: "desktop.test", protocolKind: .spice)
        let model = SessionViewModel(profile: profile, service: transport)
        model.start()
        defer { model.stop() }
        try await waitFor { model.state.isConnected }
        XCTAssertEqual(model.resolutionBlock, .spice)
        transport.output.yield(.spiceAgent(clipboard: true, resize: true, upload: false))
        try await waitFor { model.resolutionBlock == nil }
        model.resizeDesktop(width: 1280, height: 720)
        try await waitFor { await transport.sizes == [[1280, 720]] }
        try await waitFor { !model.resizingDesktop }
        let first = RemoteDisplay(id: 0, name: "A", width: 800, height: 600)
        let second = RemoteDisplay(id: 2, name: "B", width: 800, height: 600)
        model.followWindowSize()
        XCTAssertTrue(model.followsWindowSize)
        transport.output.yield(.displays([first, second]))
        try await waitFor { model.resolutionBlock == .multiple }
        XCTAssertFalse(model.followsWindowSize)
        model.resizeDesktop(width: 1024, height: 768)
        transport.output.yield(.displays([second]))
        try await waitFor { model.resolutionBlock == .spiceLayout }
        model.followWindowSize()
        XCTAssertFalse(model.followsWindowSize)
        model.resizeDesktop(width: 1024, height: 768)
        transport.output.yield(.displays([]))
        try await waitFor { model.displays.isEmpty }
        XCTAssertEqual(model.resolutionBlock, .spiceLayout)
        model.resizeDesktop(width: 1024, height: 768)
        transport.output.yield(.displays([first]))
        try await waitFor { model.resolutionBlock == nil }
        model.showResolutionInput = true
        transport.output.yield(.spiceAgent(clipboard: true, resize: false, upload: false))
        try await waitFor { model.resolutionBlock == .spice }
        XCTAssertFalse(model.showResolutionInput)
        XCTAssertTrue(model.clipboardAvailable)
        model.toggleObserveMode()
        XCTAssertFalse(model.clipboardAvailable)
        XCTAssertEqual(model.resolutionBlock, .observing)
        let sizes = await transport.sizes
        XCTAssertEqual(sizes, [[1280, 720]])
    }

    func testProxmoxFollowCoalescesWindowChangesBeforeAndDuringARequest() async throws {
        let transport = AgentFixture()
        let model = SessionViewModel(profile: proxmoxProfile(), service: transport)
        model.start()
        defer { model.stop() }
        try await waitFor { model.state.isConnected }
        transport.output.yield(.spiceAgent(clipboard: false, resize: true, upload: false))
        try await waitFor { model.supportsDesktopResize }

        func window(_ width: CGFloat, _ height: CGFloat) {
            model.scheduleViewportUpdate(in: CGSize(width: width, height: height), screenPixelWidth: width * 2)
        }
        await transport.holdNextResize()
        window(800, 600)
        model.followWindowSize()
        window(900, 650)
        window(1000, 700)
        try await waitFor { await transport.sizes == [[1000, 700]] }
        window(1200, 750)
        window(1280, 800)
        transport.output.yield(.framebufferSize(width: 1000, height: 700))
        try await waitFor { model.serverSize == CGSize(width: 1000, height: 700) }
        await transport.replyToResize(true)
        try await waitFor { await transport.sizes == [[1000, 700], [1280, 800]] }
        try await waitFor { !model.resizingDesktop }

        window(1366, 768)
        model.handleScenePhase(.background)
        window(1440, 900)
        try await Task.sleep(for: .milliseconds(550))
        let hidden = await transport.sizes
        XCTAssertEqual(hidden, [[1000, 700], [1280, 800]])
        model.handleScenePhase(.active)
        try await waitFor { await transport.sizes == [[1000, 700], [1280, 800], [1440, 900]] }
    }

    func testSpiceStopFollowingDiscardsPendingWindowAndLateReply() async throws {
        let transport = AgentFixture()
        let profile = ConnectionProfile(host: "desktop.test", protocolKind: .spice)
        let model = SessionViewModel(profile: profile, service: transport)
        model.start()
        defer { model.stop() }
        try await waitFor { model.state.isConnected }
        transport.output.yield(.spiceAgent(clipboard: false, resize: true, upload: false))
        try await waitFor { model.supportsDesktopResize }
        await transport.holdNextResize()
        model.scheduleViewportUpdate(in: CGSize(width: 1000, height: 700), screenPixelWidth: 2000)
        model.followWindowSize()
        try await waitFor { await transport.sizes == [[1000, 700]] }
        model.scheduleViewportUpdate(in: CGSize(width: 1200, height: 800), screenPixelWidth: 2400)
        model.keepDesktopSize()
        XCTAssertFalse(model.resizingDesktop)
        XCTAssertFalse(model.followsWindowSize)
        await transport.replyToResize(true)
        transport.output.yield(.framebufferSize(width: 1000, height: 700))
        model.handleScenePhase(.inactive)
        model.handleScenePhase(.active)
        try await Task.sleep(for: .milliseconds(550))
        let stopped = await transport.sizes
        XCTAssertEqual(stopped, [[1000, 700]])

        // A late refusal from the previous request must not stop a new follow operation.
        await transport.holdNextResize()
        model.followWindowSize()
        try await waitFor { await transport.sizes == [[1000, 700], [1200, 800]] }
        model.keepDesktopSize()
        model.scheduleViewportUpdate(in: CGSize(width: 1280, height: 800), screenPixelWidth: 2560)
        model.followWindowSize()
        await transport.replyToResize(false)
        try await waitFor { await transport.sizes == [[1000, 700], [1200, 800], [1280, 800]] }
        XCTAssertTrue(model.followsWindowSize)
        XCTAssertNil(model.clipboardMessage)
    }

    func testSpiceRejectsUnmappableInputBeforeSendingAnyPart() async throws {
        let transport = AgentFixture()
        let profile = ConnectionProfile(host: "desktop.test", protocolKind: .spice)
        let model = SessionViewModel(profile: profile, service: transport,
                                     readClipboard: { XCTFail("Keyboard read clipboard"); return nil })
        model.start()
        defer { model.stop() }
        try await waitFor { model.state.isConnected }
        transport.output.yield(.spiceAgent(clipboard: true, resize: false, upload: false))
        try await waitFor { model.clipboardAvailable }
        model.toggleStickyModifier(.control)
        model.type("a中")
        XCTAssertTrue(model.keyboardModifiers.isEmpty)
        XCTAssertNotNil(model.clipboardMessage)
        model.sendKey(.text("é"))
        model.type("z")
        try await waitFor { await transport.keys == [.text("z")] }
        let manual = await transport.manual
        let automatic = await transport.automatic
        XCTAssertTrue(manual.isEmpty)
        XCTAssertTrue(automatic.isEmpty)
    }

    func testSpiceDisconnectExplainsHowToReopenTemporarySessions() async throws {
        for temporary in [true, false] {
            let model = SessionViewModel(
                profile: ConnectionProfile(host: "desktop.test", protocolKind: .spice),
                service: AgentFixture(temporary: temporary)
            )
            model.start()
            defer { model.stop() }
            try await waitFor { model.state.isConnected }
            XCTAssertTrue(model.requestDisconnectConfirmation(alwaysConfirm: true))
            let request = try XCTUnwrap(model.disconnectRequest)
            XCTAssertEqual(request.message.contains(".vv"), temporary)
            let transfer = SessionDisconnectRequest(action: .none, interruptsTransfers: true,
                                                    usesTemporarySpiceFile: temporary)
            XCTAssertEqual(transfer.message.contains(".vv"), temporary)
            XCTAssertEqual(transfer.message.split(separator: "\n").count, temporary ? 2 : 1)
        }
    }

    func testTemporarySpiceFileNeverReplaysAfterAnOpeningFailure() async throws {
        for kind in [RemoteFailureKind.authenticationFailed, .closed, .network, .connectionRefused, .unknown] {
            let transport = AgentFixture(temporary: true, failure: kind)
            let profile = ConnectionProfile(host: "desktop.test", protocolKind: .spice)
            let model = SessionViewModel(profile: profile, service: transport)
            model.start()
            defer { model.stop() }
            try await waitFor { model.state.isTerminal }
            XCTAssertFalse(model.canReconnect)
            XCTAssertNil(model.credentialChallenge)
            let message = try XCTUnwrap(model.failureMessage)
            XCTAssertTrue(message.contains(".vv"))
            if kind != .authenticationFailed {
                XCTAssertTrue(message.contains(SessionFailureText.localized(kind, reason: "fixture")))
            }
            model.reconnect()
            model.start()
            XCTAssertTrue(model.state.isTerminal)
            let attempts = await transport.connectAttempts
            XCTAssertEqual(attempts, 1)
        }
    }

    func testTemporarySpiceFileCannotReconnectAfterRemoteCloseOrSceneRestart() async throws {
        for kind in [RemoteFailureKind.closed, .network, .authenticationFailed] {
            let transport = AgentFixture(temporary: true)
            // Even if the profile requests reconnect, the viewer has already been consumed.
            let profile = ConnectionProfile(host: "desktop.test", protocolKind: .spice,
                                            controls: ControlPreferences(autoReconnect: true))
            let model = SessionViewModel(profile: profile, service: transport)
            model.start()
            defer { model.stop() }
            try await waitFor { model.state.isConnected }
            model.handleScenePhase(.background)
            transport.output.yield(.state(.disconnected(reason: nil, kind: kind)))
            try await waitFor { !model.state.isConnected }
            XCTAssertTrue(model.state.isTerminal)
            XCTAssertFalse(model.canReconnect)
            XCTAssertNil(model.credentialChallenge)
            let message = try XCTUnwrap(model.failureMessage)
            XCTAssertTrue(message.contains(".vv"))
            if kind != .authenticationFailed {
                XCTAssertTrue(message.contains(SessionFailureText.localized(kind, reason: "")))
            }
            model.handleScenePhase(.active)
            model.reconnect()
            model.stop()
            model.start()
            XCTAssertTrue(model.state.isTerminal)
            XCTAssertEqual(model.failureMessage, message)
            let attempts = await transport.connectAttempts
            XCTAssertEqual(attempts, 1)
        }
    }

    func testTemporarySpiceFileStaysClosedAfterLocalStop() async throws {
        for disconnect in [false, true] {
            let transport = AgentFixture(temporary: true)
            let profile = ConnectionProfile(host: "desktop.test", protocolKind: .spice)
            let model = SessionViewModel(profile: profile, service: transport)
            model.start()
            try await waitFor { model.state.isConnected }
            if disconnect { model.disconnect() }
            model.stop()
            model.start()
            XCTAssertTrue(model.state.isTerminal)
            XCTAssertFalse(model.canReconnect)
            XCTAssertTrue(model.failureMessage?.contains(".vv") == true)
            let attempts = await transport.connectAttempts
            XCTAssertEqual(attempts, 1)
        }
    }

    func testSavedSpiceAndProxmoxRetainTheirReconnectAndCredentialFlows() async throws {
        for profile in [proxmoxProfile(), ConnectionProfile(host: "desktop.test", protocolKind: .spice)] {
            let transport = AgentFixture()
            let model = SessionViewModel(profile: profile, service: transport)
            model.start()
            defer { model.stop() }
            try await waitFor { model.state.isConnected }
            transport.output.yield(.state(.disconnected(reason: nil, kind: .network)))
            try await waitFor { !model.state.isConnected }
            XCTAssertEqual(model.state, .reconnecting(attempt: 1))
        }
        let saved = SessionViewModel(profile: ConnectionProfile(host: "desktop.test", protocolKind: .spice),
                                     service: AgentFixture(failure: .authenticationFailed))
        saved.start()
        defer { saved.stop() }
        try await waitFor { saved.credentialChallenge == .authenticationFailed }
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

private actor AgentFixture: RemoteSessionProtocol, RemoteSessionService {
    let (events, output) = AsyncStream<RemoteSessionEvent>.makeStream()
    nonisolated let usesTemporarySpiceFile: Bool
    private let failure: RemoteFailureKind?
    private(set) var connectAttempts = 0
    private(set) var manual: [String] = []
    private(set) var automatic: [String] = []
    private(set) var toggles: [Bool] = []
    private(set) var requests = 0
    private(set) var sizes: [[UInt16]] = []
    private var holdResize = false
    private var resizeReply: CheckedContinuation<Bool, Never>?
    private(set) var keys: [RemoteKey] = []
    private(set) var uploads = 0
    private(set) var audio: [Bool] = []

    func setSpiceAudio(_ enabled: Bool) async throws {
        audio.append(enabled)
        output.yield(.spiceAudio(available: true, enabled: enabled))
    }

    func sendSpiceFile(_ file: URL) async throws {
        uploads += 1
        if uploads == 1 { try await Task.sleep(for: .seconds(5)) }
    }

    init(temporary: Bool = false, failure: RemoteFailureKind? = nil) {
        usesTemporarySpiceFile = temporary
        self.failure = failure
    }

    nonisolated func makeSession() -> any RemoteSessionProtocol { self }
    func connect(profile: ConnectionProfile, password: String?, macSessionChoice: MacSessionChoice?) throws {
        connectAttempts += 1
        if usesTemporarySpiceFile { XCTAssertFalse(profile.controls.sharedClipboard) }
        if let failure { throw RemoteSessionFailure(kind: failure, reason: "fixture") }
        output.yield(.state(.connected))
    }
    func disconnect() {
        replyToResize(false)
        output.finish()
    }
    func sendPointer(_ event: PointerEvent) {}
    func sendKey(_ event: RemoteKeyEvent) { keys.append(event.key) }
    func sendClipboard(_ text: String, automatic: Bool) {
        if automatic { self.automatic.append(text) } else { manual.append(text) }
    }
    func setClipboardSharing(_ enabled: Bool) { toggles.append(enabled) }
    func requestClipboard() -> Bool { requests += 1; return true }
    func setObserveMode(_ observing: Bool) {}
    func selectDisplay(_ id: Int?) {}
    func holdNextResize() { holdResize = true }
    func replyToResize(_ accepted: Bool) {
        resizeReply?.resume(returning: accepted)
        resizeReply = nil
    }
    func setDesktopSize(width: UInt16, height: UInt16) async throws -> Bool {
        sizes.append([width, height])
        guard holdResize else { return true }
        holdResize = false
        return await withCheckedContinuation { resizeReply = $0 }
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

private actor ProxmoxFixture: ProxmoxClientProtocol {
    private(set) var opened: [UInt32] = []
    private var expired = false

    func expire() { expired = true }

    func machines() async throws -> [ProxmoxMachine] {
        [ProxmoxMachine(vmId: 203, name: "Second", running: true, node: "B"),
         ProxmoxMachine(vmId: 110, name: "First", running: true, node: "A")]
    }

    func openConsole(vmId: UInt32) async throws -> SpiceViewerFile {
        if expired { throw SessionFailure.Session(kind: .authenticationFailed, reason: "expired") }
        opened.append(vmId)
        return SpiceViewerFile(noHandle: .init())
    }
}

final class MacDisplaySizeTests: XCTestCase {
    func testLegacyAndCustomSizes() throws {
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(MacDisplaySize.self, from: Data(#""1080p""#.utf8)), .fullHD)
        let custom = try XCTUnwrap(MacDisplaySize(rawValue: "960x640@2"))
        XCTAssertEqual(try decoder.decode(MacDisplaySize.self, from: JSONEncoder().encode(custom)), custom)
        XCTAssertEqual(custom.pixels.width, 1920)
        XCTAssertEqual(custom.pixels.height, 1280)
        XCTAssertNil(MacDisplaySize.ultraHD.withScale(2))
        for value in ["321x640", "319x640@2", "3842x2160", "fit@3", "1920x1081@2"] {
            XCTAssertNil(MacDisplaySize(rawValue: value))
        }
    }

    func testPaddedPortrait() throws {
        let size = try XCTUnwrap(MacDisplaySize(rawValue: "720x1560@2"))
        XCTAssertEqual(size.visibleSize(codedWidth: 1440, codedHeight: 3136, dynamic: true)?.1, 3120)
        XCTAssertEqual(size.visibleSize(codedWidth: 3136, codedHeight: 1440, dynamic: true)?.0, 3120)
        XCTAssertNil(size.visibleSize(codedWidth: 3136, codedHeight: 1440, dynamic: false))
        XCTAssertNil(size.visibleSize(codedWidth: 1440, codedHeight: 3119, dynamic: true))
    }

    func testServerDesktopOverridesRequestButKeepsKnownPadding() throws {
        let size = try XCTUnwrap(MacDisplaySize(rawValue: "512x1056@2"))
        let actual = size.receivedSize(width: 1600, height: 1216)
        XCTAssertEqual(actual.0, 1600)
        XCTAssertEqual(actual.1, 1216)
        XCTAssertEqual(MacDisplaySize.fullHD.receivedSize(width: 1920, height: 1088).1, 1080)
    }

    func testRotation() throws {
        let fit = try XCTUnwrap(MacDisplaySize.fit.withScale(2))
        for screen in [CGSize(width: 1125, height: 2274), CGSize(width: 1320, height: 2868), CGSize(width: 1008, height: 2160)] {
            let portrait = fit.resolved(pixels: screen)
            let landscape = fit.resolved(pixels: CGSize(width: screen.height, height: screen.width))
            XCTAssertEqual(portrait.width, landscape.height)
            XCTAssertEqual(portrait.height, landscape.width)
            XCTAssertEqual(portrait.scale, 2)
            XCTAssertEqual(portrait.pixels.width % 32, 0)
            XCTAssertEqual(portrait.pixels.height % 32, 0)
            XCTAssertGreaterThanOrEqual(portrait.width, 600)
            XCTAssertLessThanOrEqual(portrait.pixels.height, 2560)
            XCTAssertLessThanOrEqual(portrait.pixels.width * portrait.pixels.height, 3_145_728)
            XCTAssertTrue(portrait.request(dynamic: true).hasSuffix("@2d"))
        }
    }
}
