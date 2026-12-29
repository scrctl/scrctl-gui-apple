import Foundation
@testable import ScrctlGuiUI
import XCTest

final class SessionRecoveryTests: XCTestCase {
    func testOnlyNewFramesArmOneProbeForAQuietBurst() {
        var policy = SessionRecoveryPolicy()
        policy.record(sequence: 1, at: 0, canArm: true)
        policy.record(sequence: 1, at: 1, canArm: true)
        XCTAssertNil(policy.watchDelay(at: 10, quiet: 8))
        XCTAssertTrue(policy.inputNeedsProbe(at: 10, quiet: 8))

        policy.record(sequence: 2, at: 2, canArm: true)
        XCTAssertEqual(policy.watchDelay(at: 7, quiet: 8), 3)
        XCTAssertEqual(policy.watchDelay(at: 10, quiet: 8), 0)
        policy.disarm()
        policy.record(sequence: 3, at: 11, canArm: false)
        XCTAssertNil(policy.watchDelay(at: 50, quiet: 8))
        XCTAssertFalse(policy.isNewFrame(sequence: 3))

        policy.record(sequence: 4, at: 12, canArm: true)
        XCTAssertEqual(policy.watchDelay(at: 14, quiet: 8), 6)
    }

    @MainActor
    func testPictureLossEndsDragWithoutChangingSelectedMode() async {
        let service = RecoveryService()
        let model = makeModel(service: service, clock: RecoveryTestClock())
        defer { model.stop() }
        model.start()
        await drain()
        let session = service.sessions[0]
        session.frame(1)
        await drain()
        let size = CGSize(width: 100, height: 100)
        model.beginPress(button: .left, at: .zero, in: size)
        session.pause(true)
        await drain()
        XCTAssertTrue(model.inputSuspended)
        XCTAssertFalse(model.isObserving)
        model.beginPress(button: .left, at: .zero, in: size)
        session.pause(false)
        await drain()
        model.movePress(to: .zero, in: size)
        model.endPress()
        await drain()
        let actions = await session.actions
        XCTAssertEqual(actions, [.move, .down, .up])
        XCTAssertFalse(model.inputSuspended)
        XCTAssertFalse(model.isObserving)
        session.pause(true)
        await drain()
        model.toggleObserveMode()
        session.pause(false)
        await drain()
        XCTAssertTrue(model.isObserving)
    }

    @MainActor
    func testRecoveredPathProbesOnceAndAnIdleReplyDoesNotRearm() async {
        let service = RecoveryService()
        let clock = RecoveryTestClock()
        let model = makeModel(service: service, clock: clock)
        defer { model.stop() }
        model.start()
        await drain()
        service.sessions[0].frame(1)
        await drain()
        model.handleRecoveryPath(available: false)
        model.handleRecoveryPath(available: true)
        model.handleRecoveryPath(available: true)
        await drain()
        let requests = await service.sessions[0].refreshCount
        XCTAssertEqual(requests, 1)
        service.sessions[0].frame(2)
        await drain()
        await clock.advance(60)
        XCTAssertTrue(model.state.isConnected)
        XCTAssertEqual(service.sessions.count, 1)
        let finalRequests = await service.sessions[0].refreshCount
        XCTAssertEqual(finalRequests, 1)
    }

    @MainActor
    func testSilentProbeClosesOldTransportAndRetryWaitsForPath() async {
        let service = RecoveryService()
        let clock = RecoveryTestClock()
        let model = makeModel(service: service, clock: clock)
        defer { model.stop() }
        model.start()
        await drain()
        let first = service.sessions[0]
        first.frame(1)
        await drain()
        model.handleRecoveryPath(available: true)
        await clock.advance(9)
        model.sendKey(.text("probe"))
        await drain()
        let requests = await first.refreshCount
        XCTAssertEqual(requests, 1)

        await clock.advance(30)
        XCTAssertEqual(model.state, .reconnecting(attempt: 1))
        let disconnects = await first.disconnectCount
        XCTAssertEqual(disconnects, 1)
        model.handleRecoveryPath(available: false)
        await clock.advance(15)
        XCTAssertEqual(service.sessions.count, 1)
        model.handleRecoveryPath(available: true)
        await drain()
        await clock.advance(2)
        XCTAssertEqual(service.sessions.count, 2)
        XCTAssertTrue(model.state.isConnected)
    }

    @MainActor
    func testRepeatedPathChangesAndForegroundDoNotReplaceHandshakeInFlight() async {
        let service = RecoveryService()
        let clock = RecoveryTestClock()
        let model = makeModel(service: service, clock: clock)
        defer { model.stop() }
        model.start()
        await drain()
        service.sessions[0].frame(1)
        await drain()
        model.handleRecoveryPath(available: false)
        model.handleRecoveryPath(available: true)
        await drain()
        await clock.advance(30)
        service.holdNextConnection = true
        await clock.advance(2)
        XCTAssertEqual(model.state, .reconnecting(attempt: 1))
        XCTAssertEqual(service.sessions.count, 2)

        model.handleRecoveryPath(available: true)
        model.handleScenePhase(.inactive)
        model.handleScenePhase(.active)
        model.handleRecoveryPath(available: true)
        await drain()
        await clock.advance(10)
        XCTAssertEqual(service.sessions.count, 2)
        let disconnects = await service.sessions[1].disconnectCount
        XCTAssertEqual(disconnects, 0)
    }

    @MainActor
    func testOfflineRetryDoesNotConsumeTheThreeAttemptBudget() async {
        let service = RecoveryService()
        let clock = RecoveryTestClock()
        let model = makeModel(service: service, clock: clock)
        defer { model.stop() }
        model.start()
        await drain()
        service.sessions[0].frame(1)
        await drain()
        model.handleRecoveryPath(available: false)
        model.handleRecoveryPath(available: true)
        await drain()
        await clock.advance(30)
        model.handleRecoveryPath(available: false)
        await clock.advance(100)
        XCTAssertEqual(service.sessions.count, 1)

        service.failNewConnections = true
        model.handleRecoveryPath(available: true)
        await drain()
        for attempt in 1...3 {
            XCTAssertEqual(model.state, .reconnecting(attempt: attempt))
            await clock.advance(2)
            XCTAssertEqual(service.sessions.count, attempt + 1)
        }
        await clock.advance(100)
        XCTAssertEqual(service.sessions.count, 4)
        XCTAssertTrue(model.state.isTerminal)
    }

    @MainActor
    func testMovingDownloadDefersProbeFailureUntilProgressStops() async {
        let service = RecoveryService()
        let clock = RecoveryTestClock()
        let model = makeModel(service: service, clock: clock)
        defer { model.stop() }
        model.start()
        await drain()
        let transport = service.sessions[0]
        transport.frame(1)
        await drain()
        model.download(remotePath: "/fixture.bin")
        XCTAssertTrue(model.hasActiveTransfers)
        model.handleRecoveryPath(available: false)
        model.handleRecoveryPath(available: true)
        await drain()

        await clock.advance(20)
        transport.downloadProgress(20)
        await drain()
        await clock.advance(10)
        XCTAssertTrue(model.state.isConnected)
        transport.downloadProgress(20)
        await drain()
        await clock.advance(20)
        XCTAssertEqual(model.state, .reconnecting(attempt: 1))
    }

    @MainActor
    func testGuestIsNotAutomaticallyReinvitedAfterProbeTimesOut() async {
        let service = RecoveryService()
        let clock = RecoveryTestClock()
        let model = makeModel(service: service, clock: clock, choice: .guest)
        defer { model.stop() }
        model.start()
        await drain()
        service.sessions[0].frame(1)
        await drain()
        model.handleRecoveryPath(available: false)
        model.handleRecoveryPath(available: true)
        await drain()
        await clock.advance(30)
        await clock.advance(25)
        XCTAssertEqual(service.sessions.count, 1)
        XCTAssertTrue(model.state.isTerminal)
    }

    @MainActor
    func testBackgroundPausesOriginalVNCAndResumesOnceAfterUnlock() async {
        let service = RecoveryService()
        let model = makeModel(service: service, clock: RecoveryTestClock())
        defer { model.stop() }
        model.start()
        await drain()
        let transport = service.sessions[0]
        transport.frame(1)
        await drain()
        model.handleScenePhase(.inactive)
        model.handleScenePhase(.background)
        model.handleScenePhase(.background)
        await drain()
        let background = await transport.pauseCalls
        XCTAssertEqual(background, [true])
        XCTAssertTrue(model.inputSuspended)
        model.handleScenePhase(.inactive)
        transport.frame(2)
        await drain()
        XCTAssertTrue(model.inputSuspended)
        XCTAssertEqual(model.receivedFrames, 1)
        model.handleScenePhase(.active)
        model.handleScenePhase(.active)
        await drain()
        let resumed = await transport.pauseCalls
        let refreshes = await transport.refreshCount
        XCTAssertEqual(resumed, [true, false])
        XCTAssertEqual(refreshes, 0)
        XCTAssertTrue(model.inputSuspended)
        transport.frame(3)
        await drain()
        XCTAssertFalse(model.inputSuspended)
        XCTAssertEqual(service.sessions.count, 1)
    }

    @MainActor
    func testRejectedPauseReopensOnlyOnForegroundAndNeverReinvitesGuests() async {
        for guest in [false, true] {
            let service = RecoveryService()
            let model = makeModel(service: service, clock: RecoveryTestClock(), choice: guest ? .guest : nil)
            defer { model.stop() }
            model.start()
            await drain()
            let transport = service.sessions[0]
            await transport.rejectPause()
            model.handleScenePhase(.background)
            await drain()
            XCTAssertEqual(service.sessions.count, 1)
            let closed = await transport.disconnectCount
            XCTAssertEqual(closed, guest ? 0 : 1)
            model.handleScenePhase(.active)
            await drain()
            XCTAssertEqual(service.sessions.count, guest ? 1 : 2)
        }
    }

    @MainActor
    func testStaticFrameCanPrecedeResumeReplyWithoutUnlockingStaleInput() async {
        let service = RecoveryService()
        let clock = RecoveryTestClock()
        let model = makeModel(service: service, clock: clock)
        defer { model.stop() }
        model.start()
        await drain()
        let transport = service.sessions[0]
        transport.frame(1)
        await transport.holdResumeReply()
        await drain()
        model.handleScenePhase(.background)
        model.handleScenePhase(.active)
        await drain()
        transport.frame(2)
        await drain()
        XCTAssertEqual(model.receivedFrames, 2)
        XCTAssertTrue(model.inputSuspended)
        await transport.finishResume()
        await drain()
        XCTAssertFalse(model.inputSuspended)
        await clock.advance(32)
        XCTAssertTrue(model.state.isConnected)
        XCTAssertEqual(service.sessions.count, 1)
    }

    @MainActor
    func testVNCDownloadCanContinueDuringPauseEvenIfServerRejectsIt() async {
        for reject in [false, true] {
            let service = RecoveryService()
            let model = makeModel(service: service, clock: RecoveryTestClock())
            defer { model.stop() }
            model.start()
            await drain()
            let transport = service.sessions[0]
            if reject { await transport.rejectPause() }
            model.download(remotePath: "/fixture.bin")
            model.handleScenePhase(.background)
            await drain()
            let calls = await transport.pauseCalls
            XCTAssertEqual(calls, [true])
            let closed = await transport.disconnectCount
            XCTAssertEqual(closed, 0)
            XCTAssertTrue(model.hasActiveTransfers)
            transport.downloadProgress(50)
            await drain()
            XCTAssertEqual(model.downloadFraction, 0.5)
            transport.completeDownload()
            await drain()
            XCTAssertFalse(model.hasActiveTransfers)
            XCTAssertEqual(service.sessions.count, 1)
            model.handleScenePhase(.active)
            await drain()
            XCTAssertEqual(service.sessions.count, reject ? 2 : 1)
        }
    }

    @MainActor
    func testStuckResumeIsReplacedAndLateReplyCannotUnsuspendNextSession() async {
        let service = RecoveryService()
        let clock = RecoveryTestClock()
        let model = makeModel(service: service, clock: clock)
        defer { model.stop() }
        model.start()
        await drain()
        let transport = service.sessions[0]
        transport.frame(1)
        await transport.holdResumeReply()
        model.handleScenePhase(.background)
        await drain()
        model.handleScenePhase(.active)
        await drain()
        model.handleScenePhase(.inactive)
        await clock.advance(40)
        XCTAssertEqual(service.sessions.count, 1)
        model.handleScenePhase(.active)
        await drain()
        await clock.advance(31)
        XCTAssertEqual(service.sessions.count, 2)
        await transport.finishResume()
        await drain()
        XCTAssertTrue(model.inputSuspended)
        service.sessions.last?.frame(1)
        await drain()
        XCTAssertFalse(model.inputSuspended)
    }

    @MainActor
    private func makeModel(service: RecoveryService, clock: RecoveryTestClock,
                           choice: MacSessionChoice? = nil) -> SessionViewModel {
        var profile = ConnectionProfile(name: "Recovery fixture", host: "127.0.0.1")
        profile.controls.autoReconnect = true
        let model = SessionViewModel(profile: profile, service: service, initialMacSessionChoice: choice)
        model.recoveryTiming = SessionRecoveryTiming(enabled: true, now: { clock.now }, sleep: clock.sleep)
        return model
    }
}

@MainActor
private func drain() async {
    for _ in 0..<40 { await Task.yield() }
}

@MainActor
private final class RecoveryTestClock {
    private var waiters: [(time: TimeInterval, reply: CheckedContinuation<Void, Never>)] = []
    private(set) var now: TimeInterval = 0

    func sleep(_ delay: TimeInterval) async throws {
        try Task.checkCancellation()
        await withCheckedContinuation { waiters.append((now + delay, $0)) }
        try Task.checkCancellation()
    }

    func advance(_ seconds: TimeInterval) async {
        now += seconds
        let ready = waiters.filter { $0.time <= now }
        waiters.removeAll { $0.time <= now }
        ready.forEach { $0.reply.resume() }
        await drain()
    }

    deinit {
        waiters.forEach { $0.reply.resume() }
    }
}

@MainActor
private final class RecoveryService: RemoteSessionService {
    private(set) var sessions: [RecoveryTransport] = []
    var holdNextConnection = false
    var failNewConnections = false

    func makeSession() -> any RemoteSessionProtocol {
        let session = RecoveryTransport(holdHandshake: holdNextConnection, shouldFail: failNewConnections)
        holdNextConnection = false
        sessions.append(session)
        return session
    }
}

private actor RecoveryTransport: RemoteSessionProtocol {
    nonisolated let events: AsyncStream<RemoteSessionEvent>
    private nonisolated let stream: AsyncStream<RemoteSessionEvent>.Continuation
    private(set) var refreshCount = 0
    private(set) var disconnectCount = 0
    private let holdHandshake: Bool
    private let shouldFail: Bool

    init(holdHandshake: Bool, shouldFail: Bool) {
        self.holdHandshake = holdHandshake
        self.shouldFail = shouldFail
        (events, stream) = AsyncStream.makeStream(of: RemoteSessionEvent.self)
    }

    func connect(profile: ConnectionProfile, password: String?, macSessionChoice: MacSessionChoice?) async throws {
        if holdHandshake { try await Task.sleep(for: .seconds(45)) }
        if shouldFail { throw RemoteSessionFailure(kind: .network, reason: "Offline fixture") }
        stream.yield(.serverFeatures(appleRemote: true, fileUpload: false, fileDownload: true))
        stream.yield(.state(.connected))
    }

    nonisolated func downloadProgress(_ bytes: Int64) {
        stream.yield(.downloadProgress(name: "fixture.bin", received: bytes, total: 100))
    }

    nonisolated func frame(_ sequence: UInt64) {
        stream.yield(.frame(RemoteFrame(width: 1, height: 1, data: Data([0, 0, 0, 255]), sequence: sequence)))
    }

    func disconnect() async {
        disconnectCount += 1
        stream.finish()
    }

    private(set) var pauseCalls: [Bool] = []
    private var reject = false
    private var holdResume = false
    private var reply: CheckedContinuation<Void, Never>?
    func holdResumeReply() { holdResume = true }
    func finishResume() {
        holdResume = false
        reply?.resume()
        reply = nil
    }
    nonisolated func completeDownload() { stream.yield(.downloadComplete(items: [], error: nil)) }
    func rejectPause() { reject = true }
    func setFrameUpdatesPaused(_ paused: Bool) async throws {
        pauseCalls.append(paused)
        if reject { throw RemoteTransferError.unsupported }
        if !paused && holdResume { await withCheckedContinuation { reply = $0 } }
    }
    func requestRefresh() async throws { refreshCount += 1 }
    nonisolated func pause(_ suspended: Bool) { stream.yield(.inputSuspended(suspended)) }
    private(set) var actions: [PointerAction] = []
    func sendPointer(_ event: PointerEvent) async { actions.append(event.action) }
    func sendKey(_ event: RemoteKeyEvent) async {}
    func sendClipboard(_ text: String, automatic: Bool) async throws {}
    func setClipboardSharing(_ enabled: Bool) async throws {}
    func requestClipboard() async throws -> Bool { false }
    func setObserveMode(_ observing: Bool) async {}
    func selectDisplay(_ id: Int?) async throws {}
}
