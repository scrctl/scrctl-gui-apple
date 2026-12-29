import Foundation
import ScrctlGuiCanvas
import struct ScrctlGuiCore.GsGamepad
@testable import ScrctlGuiUI
import XCTest

@MainActor
private class BackgroundTransport: RemoteSessionProtocol {
    let (events, output) = AsyncStream<RemoteSessionEvent>.makeStream()
    var closed = false
    var password: String?
    var heldClose: CheckedContinuation<Void, Never>?
    var waitForClose = false
    var startedInObserve = false

    func connect(profile: ConnectionProfile, password: String?, macSessionChoice: MacSessionChoice?) async throws {
        self.password = password
        startedInObserve = profile.controls.startInObserveMode
        output.yield(.framebufferSize(width: 2, height: 2))
        output.yield(.state(.connected))
        if profile.usesSpice {
            output.yield(.spiceAudio(available: true, enabled: false))
            output.yield(.frame(RemoteFrame(width: 2, height: 2, data: Data(repeating: 255, count: 16))))
        }
        output.yield(.serverFeatures(appleRemote: true, fileUpload: false, fileDownload: true))
    }

    func disconnect() async {
        if waitForClose { await withCheckedContinuation { heldClose = $0 } }
        closed = true
        output.finish()
    }

    func setSpiceAudio(_ enabled: Bool) async throws { output.yield(.spiceAudio(available: true, enabled: enabled)) }
    func sendPointer(_ event: PointerEvent) async {}
    func sendKey(_ event: RemoteKeyEvent) async {}
    func sendClipboard(_ text: String, automatic: Bool) async throws {}
    func setClipboardSharing(_ enabled: Bool) async throws {}
    func requestClipboard() async throws -> Bool { false }
    func setObserveMode(_ observing: Bool) async {}
    func selectDisplay(_ id: Int?) async throws {}
}

@MainActor
private class BackgroundNative: BackgroundTransport, NativeCanvasSession, HPTextTarget {
    var localIME = false
    func pasteCommit(_ text: String) -> Bool { false }
    func bind(_ renderer: RemoteCanvasRenderer, synchronize: @escaping @MainActor (Bool, Bool) -> Void) {}
}

@MainActor
private final class BackgroundSunshine: BackgroundNative, SunshineSession {
    let browser = SunshineBrowser()
    var resumeTarget: SunshineResumeTarget?
    func perform(_ action: SunshineAction) {}
    func sendGamepad(_ state: GsGamepad) {}
}

@MainActor
private class BackgroundService: RemoteSessionService {
    let make: () -> BackgroundTransport
    var sessions: [BackgroundTransport] = []
    nonisolated let usesTemporarySpiceFile: Bool

    init(temporary: Bool = false, make: @escaping () -> BackgroundTransport = { BackgroundTransport() }) {
        usesTemporarySpiceFile = temporary
        self.make = make
    }

    func makeSession() -> any RemoteSessionProtocol {
        let session = make()
        sessions.append(session)
        return session
    }
}

@MainActor
private final class BackgroundHPService: BackgroundService, NativeCanvasSessionService {
    let tunnelRevision: UUID? = nil
    let canRemember = true
}

@MainActor
final class SessionBackgroundTests: XCTestCase {
    private func waitFor(_ ready: () -> Bool) async {
        let limit = ContinuousClock.now + .seconds(2)
        while !ready() && ContinuousClock.now < limit { await Task.yield() }
        XCTAssertTrue(ready())
    }

    private func session(_ kind: DesktopProtocol, _ service: BackgroundService,
                         store: ConnectionStore? = nil) -> SessionViewModel {
        var profile = ConnectionProfile(name: "Fixture", host: "10.0.0.8", protocolKind: kind, username: "alice").normalized()
        profile.controls.autoReconnect = false
        profile.controls.keepScreenAwake = false
        store?.add(profile)
        let model = SessionViewModel(profile: profile, service: service, connectionStore: store,
                                     initialHPPassword: kind == .macHighPerformance ? "fixture" : nil)
        model.recoveryTiming.enabled = true
        return model
    }

    func testSpiceWaitsForTeardownAndRestoresAudioAndObserveModeOnce() async {
        let service = BackgroundService()
        let model = session(.spice, service)
        defer { model.stop() }
        model.start()
        await waitFor { model.supportsSpiceAudio }
        model.setSpiceAudio(true)
        await waitFor { model.spiceAudioEnabled }
        model.toggleObserveMode()
        let old = service.sessions[0]
        old.waitForClose = true
        model.handleScenePhase(.background)
        await waitFor { old.heldClose != nil }
        model.handleScenePhase(.active)
        model.start()
        model.handleScenePhase(.active)
        XCTAssertEqual(service.sessions.count, 1)
        old.heldClose?.resume()
        old.heldClose = nil
        await waitFor { service.sessions.count == 2 && model.spiceAudioEnabled }
        XCTAssertTrue(old.closed)
        XCTAssertTrue(service.sessions.last?.startedInObserve == true)
        XCTAssertTrue(model.state.isConnected)
        XCTAssertNil(model.failureMessage)
    }

    func testSingleUseViewerFileStaysAttachedAndNeverReplays() async {
        let service = BackgroundService(temporary: true)
        let model = session(.spice, service)
        defer { model.stop() }
        model.start()
        await waitFor { model.state.isConnected }
        model.handleScenePhase(.background)
        model.handleScenePhase(.active)
        await Task.yield()
        XCTAssertFalse(service.sessions[0].closed)
        XCTAssertEqual(service.sessions.count, 1)
        XCTAssertTrue(model.state.isConnected)
    }

    func testLockedStartAndExplicitCloseDoNotConnectOrReviveInBackground() async {
        let service = BackgroundService()
        let model = session(.spice, service)
        defer { model.stop() }
        model.handleScenePhase(.background)
        model.start()
        model.handleScenePhase(.inactive)
        XCTAssertTrue(service.sessions.isEmpty)
        model.handleScenePhase(.active)
        await waitFor { model.state.isConnected }
        model.handleScenePhase(.background)
        model.disconnect()
        await waitFor { service.sessions[0].closed }
        model.handleScenePhase(.active)
        XCTAssertEqual(service.sessions.count, 1)
        XCTAssertTrue(model.state.isTerminal)
    }

    func testSunshineCarriesOnlyTheSelectedApplicationAndKeepsOtherSessionsClosed() async throws {
        let service = BackgroundService { BackgroundSunshine() }
        let model = session(.sunshine, service)
        defer { model.stop() }
        model.start()
        await waitFor { model.state.isConnected }
        let old = try XCTUnwrap(service.sessions.first as? BackgroundSunshine)
        let target = SunshineResumeTarget(appID: 7, fingerprint: "host", identity: Data([1]))
        old.resumeTarget = target
        model.handleScenePhase(.background)
        await waitFor { old.closed }
        XCTAssertFalse(model.state.isTerminal)
        model.handleScenePhase(.inactive)
        model.handleRecoveryPath(available: true)
        XCTAssertEqual(service.sessions.count, 1)
        model.handleScenePhase(.active)
        await waitFor { service.sessions.count == 2 && model.state.isConnected }
        XCTAssertEqual((service.sessions.last as? BackgroundSunshine)?.resumeTarget, target)
        model.disconnect()
        model.handleScenePhase(.background)
        model.handleScenePhase(.active)
        XCTAssertEqual(service.sessions.count, 2)
    }

    func testEditedSpiceEndpointCannotAutomaticallyReconnectWithOldCredentials() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ConnectionStore(fileURL: folder.appendingPathComponent("test.json"), seedDemoData: false)
        let service = BackgroundService()
        let model = session(.spice, service, store: store)
        defer { model.stop() }
        model.start()
        await waitFor { model.state.isConnected }
        model.handleScenePhase(.background)
        await waitFor { service.sessions[0].closed }
        var edited = model.profile
        edited.host = "10.0.0.9"
        store.update(edited)
        model.handleScenePhase(.active)
        await waitFor { model.state.isTerminal }
        XCTAssertNotNil(model.failureMessage)
        XCTAssertEqual(service.sessions.count, 1)
    }

    func testHPWaitsForDownloadsThenRechecksAccountAndRestoresInput() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ConnectionStore(fileURL: folder.appendingPathComponent("test.json"), seedDemoData: false)
        var authorized = true
        store.hpSecrets = HPSecrets(read: { _ in authorized ? "fixture" : nil }, write: { _, _ in false }, remove: { _ in true })
        let service = BackgroundHPService { BackgroundNative() }
        let model = session(.macHighPerformance, service, store: store)
        defer { model.stop() }
        model.start()
        await waitFor { model.supportsFileDownload }
        model.toggleHPInput()
        model.download(remotePath: "/fixture")
        XCTAssertTrue(model.hasActiveTransfers)
        model.handleScenePhase(.background)
        let old = service.sessions[0]
        XCTAssertFalse(old.closed)
        XCTAssertTrue(model.hasActiveTransfers)
        old.output.yield(.downloadComplete(items: [], error: nil))
        await waitFor { old.closed }
        XCTAssertEqual(service.sessions.count, 1)
        model.handleScenePhase(.active)
        await waitFor { service.sessions.count == 2 && model.state.isConnected }
        XCTAssertEqual(service.sessions.last?.password, "fixture")
        XCTAssertTrue((service.sessions.last as? BackgroundNative)?.localIME == true)
        model.handleScenePhase(.background)
        authorized = false
        model.handleScenePhase(.active)
        await waitFor { model.credentialChallenge == .missingPassword }
        XCTAssertEqual(service.sessions.count, 2)
    }
}
