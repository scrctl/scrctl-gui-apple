import Foundation
import os
import XCTest
import ScrctlGuiCore
@testable import ScrctlGuiClient
@testable import ScrctlGuiUI

private final class TestSunshineHost: GsHostProtocol {
    let pairing = DispatchSemaphore(value: 0)
    let cancelled = OSAllocatedUnfairLock(initialState: false)
    let catalogs = OSAllocatedUnfairLock(initialState: [Data]())
    let opening = OSAllocatedUnfairLock<GsConfig?>(initialState: nil)

    func newPin() throws -> String { "0234" }

    func pair(pin: String) throws -> Data {
        guard pin == "0234", pairing.wait(timeout: .now() + 4) == .success else {
            throw GsError.Failed(code: "timeout", reason: "Timed out")
        }
        // Simulate completion racing cancellation of an outstanding request.
        return Data([0, 0xff, 0x42])
    }

    func catalog(identity: Data) throws -> GsCatalog {
        catalogs.withLock { $0.append(identity) }
        return GsCatalog(name: "Test host", hostId: "device", fingerprint: "1234", currentGame: 42,
                         hevc: false, apps: [GsApp(id: 19, title: "Editor")])
    }

    func cancel() {
        cancelled.withLock { $0 = true }
        pairing.signal()
    }

    func launch(_ config: GsConfig) throws -> GsSession {
        opening.withLock { $0 = config }
        throw GsError.Failed(code: "invalid_launch", reason: "Test complete")
    }
}

@MainActor
final class SunshineServiceTests: XCTestCase {
    private func fixture() -> (URL, ConnectionStore, ConnectionProfile, TestSunshineHost, SunshineRemoteSession) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ConnectionStore(fileURL: folder.appendingPathComponent("library.json"), seedDemoData: false)
        var saved: Data?
        store.sunshineSecrets = SunshineSecrets(read: { _ in saved }, write: { _, new in saved = new }, remove: { _ in saved = nil })
        var profile = ConnectionProfile(name: "Host", host: "test.invalid", protocolKind: .sunshine).normalized()
        profile.sunshineStream.lowBandwidth = true
        profile.sunshineStream.audio = false
        profile.sunshineStream.preferHEVC = true
        profile.controls.startInObserveMode = true
        store.add(profile)
        let host = TestSunshineHost()
        var service = SunshineService(profile: profile, store: store)
        service.makeHost = { _ in host }
        service.open = { try host.launch($0) }
        return (folder, store, profile, host, SunshineRemoteSession(service: service))
    }

    private func waitFor(_ predicate: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(3)
        while !predicate(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(predicate())
    }

    private func pair(_ session: SunshineRemoteSession, profile: ConnectionProfile) async throws {
        try await session.connect(profile: profile)
        try await waitFor { if case .unpaired = session.browser.phase { true } else { false } }
        session.perform(.pair)
        try await waitFor { if case .pairing("0234") = session.browser.phase { true } else { false } }
    }

    func testPairAndExplicitlyResumeAnUnlistedApp() async throws {
        let (folder, store, profile, host, session) = fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await pair(session, profile: profile)
        host.pairing.signal()
        try await waitFor { if case .choose = session.browser.phase { true } else { false } }
        XCTAssertEqual(try store.sunshineIdentity(for: profile), Data([0, 0xff, 0x42]))
        XCTAssertEqual(host.catalogs.withLock { $0.count }, 1)
        session.perform(.open(id: 19, resume: false))
        guard case .choose = session.browser.phase else { return XCTFail("Blocked app switch should stay in picker") }
        session.perform(.open(id: 42, resume: true))
        try await waitFor { if case .failed = session.browser.phase { true } else { false } }
        let config = try XCTUnwrap(host.opening.withLock { $0 })
        XCTAssertEqual(config.address, "test.invalid:47989")
        XCTAssertEqual(config.appId, 42)
        XCTAssertTrue(config.resume)
        XCTAssertTrue(config.viewOnly)
        XCTAssertEqual([config.width, config.height, config.fps, config.bitrateKbps], [1280, 720, 30, 20_000])
        XCTAssertFalse(config.preferHevc)
        XCTAssertFalse(config.audio)
        await session.disconnect()
    }

    func testCancelWhileWaitingForPINDiscardsLateCompletion() async throws {
        let (folder, store, profile, host, session) = fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await pair(session, profile: profile)
        session.cancelSetup()
        XCTAssertTrue(host.cancelled.withLock { $0 })
        await session.disconnect()
        XCTAssertNil(try store.sunshineIdentity(for: profile))
        XCTAssertTrue(host.catalogs.withLock { $0.isEmpty })
    }

    func testChangedHostCannotSaveFromAnOutstandingPairing() async throws {
        let (folder, store, profile, host, session) = fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await pair(session, profile: profile)
        var other = profile
        other.host = "other.invalid"
        store.update(other)
        host.pairing.signal()
        try await waitFor { if case .failed = session.browser.phase { true } else { false } }
        XCTAssertNil(try store.sunshineIdentity(for: other))
        XCTAssertTrue(host.catalogs.withLock { $0.isEmpty })
        await session.disconnect()
    }

    func testAnotherWindowReplacingIdentityInvalidatesTheListedApps() async throws {
        let (folder, store, profile, host, session) = fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        try store.saveSunshineIdentity(Data([1]), replacing: nil, for: profile)
        try await session.connect(profile: profile)
        try await waitFor { if case .choose = session.browser.phase { true } else { false } }
        try store.saveSunshineIdentity(Data([2]), replacing: Data([1]), for: profile)
        session.perform(.open(id: 42, resume: true))
        try await waitFor { if case .failed = session.browser.phase { true } else { false } }
        XCTAssertNil(host.opening.withLock { $0 })
        await session.disconnect()
    }

    func testRestorationUsesFreshCatalogWithoutPairingOrSwitchingApps() async throws {
        let identity = Data([3, 4, 5])
        for scenario in ["matching", "other application", "other host", "new pairing"] {
            let (folder, store, profile, host, session) = fixture()
            defer { try? FileManager.default.removeItem(at: folder) }
            try store.saveSunshineIdentity(identity, replacing: nil, for: profile)
            session.resumeTarget = SunshineResumeTarget(
                appID: scenario == "other application" ? 19 : 42,
                fingerprint: scenario == "other host" ? "other" : "1234",
                identity: scenario == "new pairing" ? Data([9]) : identity
            )
            try await session.connect(profile: profile)
            if scenario == "matching" {
                // The fake stream records the config, then returns a controlled failure.
                try await waitFor { if case .failed = session.browser.phase { true } else { false } }
                let request = try XCTUnwrap(host.opening.withLock { $0 })
                XCTAssertTrue(request.resume)
                XCTAssertEqual(request.appId, 42)
                XCTAssertTrue(request.viewOnly)
            } else {
                try await waitFor { if case .choose = session.browser.phase { true } else { false } }
                XCTAssertNil(host.opening.withLock { $0 })
            }
            XCTAssertEqual(host.catalogs.withLock { $0.count }, 1)
            await session.disconnect()
        }
    }

    func testCoveredPictureMeetsStreamDeadlineWithoutReleasingInput() {
        var gate = SunshinePictureGate()
        gate.pause(false, generation: 1)
        XCTAssertFalse(gate.hasCurrentPicture(awaitingPresentation: nil))
        XCTAssertTrue(gate.hasCurrentPicture(awaitingPresentation: 1))
        XCTAssertFalse(gate.canControl)
        gate.pause(true, generation: 2)
        XCTAssertFalse(gate.hasCurrentPicture(awaitingPresentation: 2))
        gate.pause(false, generation: 2)
        XCTAssertFalse(gate.hasCurrentPicture(awaitingPresentation: 1))
        XCTAssertTrue(gate.hasCurrentPicture(awaitingPresentation: 2))
        gate.present(generation: 1)
        XCTAssertFalse(gate.canControl)
        gate.present(generation: 2)
        XCTAssertTrue(gate.canControl)
    }

    func testInputNeedsBothHostRecoveryAndCurrentPictureInEitherOrder() {
        var gate = SunshinePictureGate()
        gate.pause(true, generation: 1)
        gate.pause(false, generation: 1)
        XCTAssertFalse(gate.canControl)
        gate.present(generation: 1)
        XCTAssertTrue(gate.canControl)
        gate.pause(true, generation: 2)
        XCTAssertFalse(gate.accepts(generation: 1))
        gate.present(generation: 1)
        XCTAssertFalse(gate.canControl)
        gate.present(generation: 2)
        XCTAssertFalse(gate.canControl)
        gate.pause(false, generation: 2)
        XCTAssertTrue(gate.canControl)
        gate.pause(true, generation: 3)
        gate.pause(false, generation: 3)
        gate.present(generation: 2)
        XCTAssertFalse(gate.canControl)
        gate.present(generation: 3)
        XCTAssertTrue(gate.canControl)
    }
}
