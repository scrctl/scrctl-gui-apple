import XCTest
@testable import ScrctlGuiUI

private actor TypingRecorder: RemoteSessionProtocol, RemoteSessionService {
    let (events, output) = AsyncStream<RemoteSessionEvent>.makeStream()
    let (gate, release) = AsyncStream<Void>.makeStream()
    private(set) var keys: [RemoteKeyEvent] = []
    private(set) var clipboardWrites = 0
    private(set) var closed = false
    let pauseFirst: Bool

    init(pauseFirst: Bool) { self.pauseFirst = pauseFirst }
    nonisolated func makeSession() -> any RemoteSessionProtocol { self }
    func connect(profile: ConnectionProfile, password: String?, macSessionChoice: MacSessionChoice?) {
        output.yield(.state(.connected))
    }
    func disconnect() {
        closed = true
        output.finish()
    }
    func sendKey(_ event: RemoteKeyEvent) async {
        keys.append(event)
        if pauseFirst && keys.count == 1 {
            for await _ in gate { break }
        }
    }
    func sendPointer(_ event: PointerEvent) {}
    func sendClipboard(_ text: String, automatic: Bool) { clipboardWrites += 1 }
    func setClipboardSharing(_ enabled: Bool) {}
    func requestClipboard() -> Bool { false }
    func setObserveMode(_ observing: Bool) {}
    func selectDisplay(_ id: Int?) {}
}

@MainActor
final class KeyboardTypingTests: XCTestCase {
    private func waitFor(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func connected(pauseFirst: Bool = false) async throws -> (SessionViewModel, TypingRecorder) {
        let recorder = TypingRecorder(pauseFirst: pauseFirst)
        let model = SessionViewModel(
            profile: ConnectionProfile(controls: ControlPreferences(sharedClipboard: false)), service: recorder,
            readClipboard: { "original" }
        )
        model.start()
        try await waitFor { model.state.isConnected }
        return (model, recorder)
    }

    func testLimitIsUnicodeScalarsBeforeNormalizingAndOtherControlsAreRejected() throws {
        let content = String(repeating: "e\u{301}", count: 2048)
        XCTAssertEqual(try KeyboardTypingPlan(content).keys.count, 4096)
        XCTAssertThrowsError(try KeyboardTypingPlan(content + "a"))
        XCTAssertThrowsError(try KeyboardTypingPlan(String(repeating: "a", count: 4095) + "\r\n"))
        XCTAssertThrowsError(try KeyboardTypingPlan(""))
        let controls = Array(0...31) + Array(127...159) + Array(0x2028...0x202e) + Array(0x2066...0x2069)
        for code in controls where ![9, 10, 13].contains(code) {
            let control = try XCTUnwrap(Unicode.Scalar(code))
            XCTAssertThrowsError(try KeyboardTypingPlan("valid" + String(control)))
        }
    }

    func testShiftAndLineEndingPlan() throws {
        let shifted = "ABCDEFGHIJKLMNOPQRSTUVWXYZ~!@#$%^&*()_+{}|:\"<>?"
        let plain = "abcdefghijklmnopqrstuvwxyz0123456789-=[]\\;',./\u{60} 中文🙂"
        for (text, flags) in [(shifted, RemoteModifiers.shift), (plain, RemoteModifiers())] {
            let plan = try KeyboardTypingPlan(text)
            XCTAssertFalse(plan.hasReturn || plan.hasTab)
            XCTAssertEqual(plan.keys.map(\.key), text.unicodeScalars.map { .text(String($0)) })
            XCTAssertTrue(plan.keys.allSatisfy { $0.modifiers == flags })
        }
        let plan = try KeyboardTypingPlan("\r\n\r\n\rx\n\t")
        XCTAssertTrue(plan.hasReturn && plan.hasTab)
        XCTAssertEqual(plan.keys.map(\.key), [.returnKey, .returnKey, .returnKey, .text("x"), .returnKey, .tab])
    }

    func testOnlyExplicitEditedConfirmationTypesOnceAndIgnoresStickyModifiers() async throws {
        let (model, session) = try await connected()
        defer { model.stop() }
        model.keyboardModifiers = .all
        model.previewKeyboardTyping()
        let preview = try XCTUnwrap(model.typingPreview)
        XCTAssertEqual(preview.text, "original")
        XCTAssertTrue(model.keyboardModifiers.isEmpty)
        model.type("ignored")
        model.sendKey(.returnKey)
        model.confirmKeyboardTyping(id: preview.id, text: "bad\u{0}")
        XCTAssertFalse(model.isTypingPreview)
        model.keyboardModifiers = [.control, .command]
        model.confirmKeyboardTyping(id: preview.id, text: "aA!\r\n\t🙂")
        model.confirmKeyboardTyping(id: preview.id, text: "duplicate")
        try await waitFor { model.typingPreview == nil }
        let keys = await session.keys
        XCTAssertEqual(keys.map(\.key), [.text("a"), .text("A"), .text("!"), .returnKey, .tab, .text("🙂")])
        XCTAssertEqual(keys.map(\.modifiers), [[], .shift, .shift, [], [], []])
        let writes = await session.clipboardWrites
        XCTAssertEqual(writes, 0)
        XCTAssertTrue(model.keyboardModifiers.isEmpty)
    }

    func testStaleSheetAndReadOnlyCannotTypeOrReadClipboard() async throws {
        let session = TypingRecorder(pauseFirst: false)
        var reads = 0
        let model = SessionViewModel(
            profile: ConnectionProfile(controls: ControlPreferences(startInObserveMode: true)), service: session,
            readClipboard: { reads += 1; return "local" }
        )
        model.start()
        defer { model.stop() }
        try await waitFor { model.state.isConnected }
        model.previewKeyboardTyping()
        XCTAssertNil(model.typingPreview)
        XCTAssertEqual(reads, 0)
        model.toggleObserveMode()
        model.previewKeyboardTyping()
        let first = try XCTUnwrap(model.typingPreview)
        session.output.yield(.state(.reconnecting(attempt: 1)))
        try await waitFor { model.typingPreview == nil }
        session.output.yield(.state(.connected))
        try await waitFor { model.state.isConnected }
        model.previewKeyboardTyping()
        model.confirmKeyboardTyping(id: first.id, text: "old")
        XCTAssertFalse(model.isTypingPreview)
        model.cancelKeyboardTyping()
        let keys = await session.keys
        XCTAssertTrue(keys.isEmpty)
    }

    func testStopObserveDisconnectAndInactiveCancelBeforeNextKey() async throws {
        for action in 0...3 {
            let (model, session) = try await connected(pauseFirst: true)
            model.previewKeyboardTyping()
            let preview = try XCTUnwrap(model.typingPreview)
            model.confirmKeyboardTyping(id: preview.id, text: "a\r\n")
            try await waitFor { await session.keys.count == 1 }
            switch action {
            case 0: model.cancelKeyboardTyping()
            case 1: model.toggleObserveMode()
            case 2: model.disconnect()
            default: model.handleScenePhase(.inactive)
            }
            XCTAssertNil(model.typingPreview)
            if action == 1 { model.toggleObserveMode() }
            if action == 3 { model.handleScenePhase(.active) }
            session.release.finish()
            if action != 2 {
                // Wait for a later input to prove it was cancellation, not
                // closing the whole queue, that suppressed the pending Return.
                model.sendKey(.escape)
                try await waitFor { await session.keys.last?.key == .escape }
            }
            model.stop()
            try await waitFor { await session.closed }
            let keys = await session.keys
            XCTAssertEqual(keys.map(\.key), action == 2 ? [.text("a")] : [.text("a"), .escape])
        }
    }
}
