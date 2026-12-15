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
        let first = RemoteDisplay(id: 1, name: "A", width: 800, height: 600)
        let second = RemoteDisplay(id: 2, name: "B", width: 800, height: 600)
        model.followWindowSize()
        XCTAssertTrue(model.followsWindowSize)
        transport.output.yield(.displays([first, second]))
        try await waitFor { model.resolutionBlock == .multiple }
        XCTAssertFalse(model.followsWindowSize)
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

    func testSpiceTicketFailureDoesNotReplayTemporaryCredentials() async throws {
        for kind in [RemoteFailureKind.authenticationFailed, .closed, .network] {
            let transport = AgentFixture(temporary: true, failure: kind)
            let profile = ConnectionProfile(host: "desktop.test", protocolKind: .spice)
            let model = SessionViewModel(profile: profile, service: transport)
            model.start()
            defer { model.stop() }
            try await waitFor { model.state.isTerminal }
            XCTAssertEqual(model.canReconnect, kind == .network)
            XCTAssertNil(model.credentialChallenge)
            if kind != .network {
                XCTAssertTrue(model.failureMessage?.contains(".vv") == true)
                model.reconnect()
                model.start() // A scene can reappear with the same expired file.
                XCTAssertTrue(model.state.isTerminal)
            }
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
    private(set) var manual: [String] = []
    private(set) var automatic: [String] = []
    private(set) var toggles: [Bool] = []
    private(set) var requests = 0
    private(set) var sizes: [[UInt16]] = []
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
        if usesTemporarySpiceFile { XCTAssertFalse(profile.controls.sharedClipboard) }
        if let failure { throw RemoteSessionFailure(kind: failure, reason: "fixture") }
        output.yield(.state(.connected))
    }
    func disconnect() { output.finish() }
    func sendPointer(_ event: PointerEvent) {}
    func sendKey(_ event: RemoteKeyEvent) { keys.append(event.key) }
    func sendClipboard(_ text: String, automatic: Bool) {
        if automatic { self.automatic.append(text) } else { manual.append(text) }
    }
    func setClipboardSharing(_ enabled: Bool) { toggles.append(enabled) }
    func requestClipboard() -> Bool { requests += 1; return true }
    func setObserveMode(_ observing: Bool) {}
    func selectDisplay(_ id: Int?) {}
    func setDesktopSize(width: UInt16, height: UInt16) async throws -> Bool {
        sizes.append([width, height])
        return true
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
