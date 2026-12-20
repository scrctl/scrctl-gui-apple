#if os(macOS)
import AppKit
import XCTest
@testable import ScrctlGuiUI

private actor InputRecorder: RemoteSessionProtocol, RemoteSessionService {
    enum Event: Equatable {
        case pointer(PointerAction, PointerButton, CGPoint)
        case scroll(CGPoint, Int32, Int32)
        case modifier(RemoteModifiers, Bool)
        case key(RemoteKey, RemoteModifiers)
        case observe(Bool)
        case mode(Bool)
        case relative(UInt8, Int32, Int32, Int32)
    }

    let (events, continuation) = AsyncStream<RemoteSessionEvent>.makeStream()
    let (disconnected, disconnectSignal) = AsyncStream<Void>.makeStream()
    private(set) var recorded: [Event] = []
    nonisolated func makeSession() -> any RemoteSessionProtocol { self }
    func selectDisplay(_ id: Int?) async throws {}
    func connect(profile: ConnectionProfile, password: String?, macSessionChoice: MacSessionChoice?) {
        continuation.yield(.frame(RemoteFrame(width: 200, height: 100, data: Data(count: 80000))))
        continuation.yield(.state(.connected))
    }
    func disconnect() {
        continuation.finish()
        disconnectSignal.finish()
    }
    func requestSpiceMouseMode(absolute: Bool) async { recorded.append(.mode(absolute)) }
    func sendSpiceRelative(mask: UInt8, dx: Int32, dy: Int32, wheel: Int32) async {
        recorded.append(.relative(mask, dx, dy, wheel))
    }
    func sendPointer(_ event: PointerEvent) {
        recorded.append(.pointer(event.action, event.button, CGPoint(x: event.x, y: event.y)))
    }
    func sendScroll(at point: CGPoint, stepsX: Int32, stepsY: Int32) { recorded.append(.scroll(point, stepsX, stepsY)) }
    func sendModifier(_ modifier: RemoteModifiers, down: Bool) async { recorded.append(.modifier(modifier, down)) }
    func sendKey(_ event: RemoteKeyEvent) { recorded.append(.key(event.key, event.modifiers)) }
    func setObserveMode(_ observing: Bool) { recorded.append(.observe(observing)) }
    func setClipboardSharing(_ enabled: Bool) async {}
    func sendClipboard(_ text: String, automatic: Bool) {}
    func requestClipboard() async -> Bool { false }
}

@MainActor
final class RemoteMouseTests: XCTestCase {
    let size = CGSize(width: 100, height: 100)

    private func connected(profile: ConnectionProfile = ConnectionProfile()) async throws -> (SessionViewModel, InputRecorder) {
        let recorder = InputRecorder()
        let model = SessionViewModel(profile: profile, service: recorder)
        model.start()
        let deadline = ContinuousClock.now + .seconds(3)
        while !model.state.isConnected && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(model.state.isConnected)
        model.setScaling(.fit)
        return (model, recorder)
    }

    private func verify(_ expected: [InputRecorder.Event], model: SessionViewModel, recorder: InputRecorder) async {
        model.stop()
        // The queue closes the transport only after flushing releases.
        for await _ in recorder.disconnected {}
        let recorded = await recorder.recorded
        XCTAssertEqual(recorded, expected)
    }

    func testSpiceMouseReleaseKey() {
        XCTAssertEqual(MouseReleaseKey.fallback, .rightOption)
        for key in [MouseReleaseKey.rightOption, .rightCommand, .rightControl] {
            var gesture = MouseReleaseGesture(key)
            XCTAssertFalse(gesture.matches(.flagsChanged, code: key.code, flags: key.flag))
            XCTAssertFalse(gesture.matches(.keyDown, code: 0, flags: key.flag))
            XCTAssertFalse(gesture.matches(.flagsChanged, code: key.code, flags: []))
            XCTAssertFalse(gesture.matches(.flagsChanged, code: key.code, flags: key.flag))
            XCTAssertTrue(gesture.matches(.flagsChanged, code: key.code, flags: []))
        }
        var option = MouseReleaseGesture(.rightOption)
        XCTAssertFalse(option.matches(.flagsChanged, code: 58, flags: .option))
        XCTAssertFalse(option.matches(.flagsChanged, code: 58, flags: []))
        XCTAssertFalse(option.matches(.keyDown, code: 53, flags: []))
        var escape = MouseReleaseGesture(.escape)
        XCTAssertTrue(escape.matches(.keyDown, code: 53, flags: []))
    }

    func testSpiceMouseCaptureAndRenegotiation() async throws {
        let profile = ConnectionProfile(name: "spice", host: "desktop.test", protocolKind: .spice)
        let (model, recorder) = try await connected(profile: profile)
        let mouse = model.mouseInput
        var captures = [Bool]()
        mouse.setSystemCapture = { captures.append($0); return true }
        func acknowledge(_ absolute: Bool) async {
            recorder.continuation.yield(.spiceMouseMode(absolute: absolute, canAbsolute: true, canRelative: true))
            let deadline = ContinuousClock.now + .seconds(2)
            while model.spiceMouseAbsolute != absolute && ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertEqual(model.spiceMouseAbsolute, absolute)
        }
        let center = CGPoint(x: 50, y: 50)
        await acknowledge(true)
        model.requestMouseMode(absolute: false)
        mouse.capture()
        XCTAssertFalse(model.mouseCaptured)
        await acknowledge(false)
        mouse.delta(25, 20)
        mouse.capture()
        XCTAssertTrue(model.mouseCaptured)
        mouse.up(0, at: center, size: size)
        mouse.delta(0.5, -0.5)
        mouse.delta(0.5, -0.5)
        mouse.down(0, control: false, at: center, size: size)
        mouse.delta(200, -300)
        mouse.cancel()
        mouse.cancel()
        mouse.delta(10, 10)
        mouse.capture()
        mouse.down(1, control: false, at: center, size: size)
        model.requestMouseMode(absolute: true)
        XCTAssertFalse(model.mouseCaptured)
        XCTAssertTrue(model.usesRelativeMouse)
        await acknowledge(true)
        mouse.move(at: center, size: size)
        XCTAssertEqual(captures, [true, false, true, false])
        await verify([.mode(false), .relative(0, 1, -1, 0), .relative(1, 0, 0, 0),
                      .relative(1, 200, -300, 0), .relative(0, 0, 0, 0),
                      .relative(4, 0, 0, 0), .relative(0, 0, 0, 0), .mode(true),
                      .pointer(.move, .left, CGPoint(x: 0.5, y: 0.5))], model: model, recorder: recorder)
    }

    func testTypedShortcutConsumesModifiersBeforeTheNextCharacter() async throws {
        let (model, recorder) = try await connected()
        model.toggleStickyModifier(.command)
        model.toggleStickyModifier(.shift)
        model.type("a你😀")
        XCTAssertTrue(model.keyboardModifiers.isEmpty)
        model.type("b")

        await verify([.modifier(.command, true), .modifier(.shift, true), .key(.text("a"), []),
                      .modifier(.command, false), .modifier(.shift, false),
                      .key(.text("你😀"), []), .key(.text("b"), [])],
                     model: model, recorder: recorder)
    }

    func testConfirmedDisconnectSendsOnlyTheChosenActionAfterRelease() async throws {
        var profile = ConnectionProfile(platform: .macos)
        profile.disconnectAction = .logOut
        let (model, recorder) = try await connected(profile: profile)
        model.mouseInput.down(0, control: false, at: CGPoint(x: 50, y: 50), size: size)
        XCTAssertTrue(model.requestDisconnectConfirmation())
        let request = try XCTUnwrap(model.disconnectRequest)
        XCTAssertTrue(model.confirmDisconnect(request))
        XCTAssertFalse(model.confirmDisconnect(request))
        let point = CGPoint(x: 0.5, y: 0.5)
        await verify([.pointer(.down, .left, point), .pointer(.up, .left, point),
                      .key(.text("q"), [.command, .option, .shift])], model: model, recorder: recorder)
    }

    func testDisconnectHotCornerAndWindowsAttention() async throws {
        var profile = ConnectionProfile(platform: .macos)
        profile.disconnectAction = .bottomRight
        let (mac, first) = try await connected(profile: profile)
        XCTAssertTrue(mac.requestDisconnectConfirmation())
        XCTAssertTrue(mac.confirmDisconnect(try XCTUnwrap(mac.disconnectRequest)))
        await verify([.pointer(.move, .left, CGPoint(x: 1, y: 1))], model: mac, recorder: first)

        profile.platform = .windows
        profile.disconnectAction = .ctrlAltDelete
        let (windows, second) = try await connected(profile: profile)
        XCTAssertTrue(windows.requestDisconnectConfirmation())
        XCTAssertTrue(windows.confirmDisconnect(try XCTUnwrap(windows.disconnectRequest)))
        await verify([.key(.deleteForward, [.control, .option])], model: windows, recorder: second)
    }

    func testCancelObserveAndRemoteCloseInvalidateConfirmedActions() async throws {
        var profile = ConnectionProfile(platform: .macos)
        profile.controls.autoReconnect = false
        profile.disconnectAction = .lockScreen
        let (model, recorder) = try await connected(profile: profile)
        XCTAssertTrue(model.requestDisconnectConfirmation())
        let cancelled = try XCTUnwrap(model.disconnectRequest)
        model.cancelDisconnectConfirmation()
        XCTAssertFalse(model.confirmDisconnect(cancelled))
        XCTAssertTrue(model.requestDisconnectConfirmation())
        let stale = try XCTUnwrap(model.disconnectRequest)
        model.toggleObserveMode()
        XCTAssertFalse(model.requestDisconnectConfirmation())
        XCTAssertFalse(model.confirmDisconnect(stale))
        model.toggleObserveMode()
        XCTAssertTrue(model.requestDisconnectConfirmation())
        let interrupted = try XCTUnwrap(model.disconnectRequest)
        recorder.continuation.yield(.state(.disconnected(reason: nil)))
        for await _ in recorder.disconnected {}
        XCTAssertFalse(model.confirmDisconnect(interrupted))
        await verify([.observe(true), .observe(false)], model: model, recorder: recorder)
    }

    func testAppKitWindowCoordinatesAndFocusLossRelease() async throws {
        let (model, recorder) = try await connected()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 150, height: 160),
                              styleMask: .borderless, backing: .buffered, defer: true)
        let view = RemoteMouseView(frame: CGRect(origin: CGPoint(x: 10, y: 20), size: size))
        view.model = model
        window.contentView?.addSubview(view)
        // In window coordinates (35, 90) is (25, 30) in the flipped surface.
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 35, y: 90),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1))
        view.mouseDown(with: event)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        view.removeFromSuperview()
        let target = CGPoint(x: 0.25, y: 0.1)
        await verify([.pointer(.down, .left, target), .pointer(.up, .left, target)], model: model, recorder: recorder)
    }

    func testMouseChordsAndOutsideReleaseUseFramebufferCoordinates() async throws {
        let (model, recorder) = try await connected()
        model.setCursorMode(.trackpad)
        let mouse = model.mouseInput
        let p = CGPoint(x: 25, y: 30)
        let target = CGPoint(x: 0.25, y: 0.1)
        mouse.down(0, control: false, at: CGPoint(x: 25, y: 15), size: size) // letterbox
        mouse.move(at: p, size: size)
        mouse.down(0, control: false, at: p, size: size)
        mouse.down(2, control: false, at: p, size: size)
        mouse.move(at: CGPoint(x: 80, y: 70), size: size, dragging: 0)
        mouse.up(0, at: CGPoint(x: 130, y: -8), size: size)
        let edge = CGPoint(x: 1, y: 0)
        await verify([.pointer(.move, .left, target), .pointer(.down, .left, target),
                      .pointer(.down, .middle, target), .pointer(.move, .left, CGPoint(x: 0.8, y: 0.9)),
                      .pointer(.up, .left, edge), .pointer(.up, .middle, edge)], model: model, recorder: recorder)
    }

    func testObserveReleasesRightButtonAndBlocksMouseWheelAndCommands() async throws {
        let (model, recorder) = try await connected()
        let mouse = model.mouseInput
        model.setScaling(.fill)
        let p = CGPoint(x: 20, y: 10)
        let target = CGPoint(x: 0.35, y: 0.1)
        let cmd = try XCTUnwrap(RemoteDesktopCommand.commands(for: .macos).first)
        mouse.down(0, control: true, at: p, size: size)
        mouse.down(1, control: false, at: p, size: size)
        mouse.up(0, at: p, size: size)
        model.toggleObserveMode()
        mouse.up(1, at: p, size: size)
        mouse.down(2, control: false, at: p, size: size)
        mouse.move(at: p, size: size)
        mouse.scroll(at: p, size: size, precise: false, delta: CGSize(width: 1, height: 2), began: false)
        model.sendCommand(cmd)
        model.toggleObserveMode()
        mouse.move(at: p, size: size, dragging: 2)
        model.toggleStickyModifier(.option)
        model.sendCommand(cmd)
        await verify([.pointer(.down, .right, target), .pointer(.move, .right, target), .pointer(.move, .right, target),
                      .pointer(.up, .right, target), .observe(true), .observe(false), .modifier(.option, true), .modifier(.option, false), .key(.arrowUp, .control)],
                     model: model, recorder: recorder)
    }

    func testRealModifiersSurroundPointerAndSurviveLockedClicks() async throws {
        let (model, recorder) = try await connected()
        model.setScaling(.stretch)
        let p = CGPoint(x: 50, y: 50)
        let target = CGPoint(x: 0.5, y: 0.5)
        model.toggleStickyModifier(.control)
        model.mouseInput.down(0, control: false, at: p, size: size)
        model.mouseInput.up(0, at: p, size: size)
        XCTAssertTrue(model.keyboardModifiers.isEmpty)
        model.toggleStickyModifier(.shift)
        model.toggleStickyModifier(.shift)
        model.sendKey(.tab)
        XCTAssertTrue(model.lockedModifiers.contains(.shift))
        model.toggleObserveMode()
        await verify([.modifier(.control, true), .pointer(.down, .left, target),
                      .pointer(.up, .left, target), .modifier(.control, false),
                      .modifier(.shift, true), .key(.tab, []), .modifier(.shift, false),
                      .observe(true)], model: model, recorder: recorder)
    }

    func testPressLiftAndSceneRelease() async throws {
        let (model, recorder) = try await connected()
        model.beginModifier(.option, at: 1)
        model.sendKey(.tab)
        XCTAssertTrue(model.keyboardModifiers.contains(.option))
        model.endModifier(.option, at: 1.1, tap: true)
        XCTAssertTrue(model.keyboardModifiers.isEmpty)
        model.beginModifier(.command, at: 2)
        model.handleScenePhase(.inactive)
        model.endModifier(.command, at: 3, tap: false)
        await verify([.modifier(.option, true), .key(.tab, []), .modifier(.option, false),
                      .modifier(.command, true), .modifier(.command, false)], model: model, recorder: recorder)
    }

    func testWheelConsumesOnlyAtGestureEnd() async throws {
        let (model, recorder) = try await connected()
        model.toggleStickyModifier(.control)
        model.scroll(by: CGSize(width: 0, height: 120))
        model.scroll(by: CGSize(width: 0, height: 120))
        XCTAssertTrue(model.keyboardModifiers.contains(.control))
        model.endScrollGesture()
        XCTAssertTrue(model.keyboardModifiers.isEmpty)
        model.stop()
        for await _ in recorder.disconnected {}
        let events = await recorder.recorded
        XCTAssertEqual(events.first, .modifier(.control, true))
        XCTAssertEqual(events.last, .modifier(.control, false))
        XCTAssertEqual(events.count, 4)
    }

    func testDiscreteAndPreciseWheelAtEventPosition() async throws {
        let (model, recorder) = try await connected()
        model.setScaling(.stretch)
        let mouse = model.mouseInput
        let p = CGPoint(x: 16, y: 74)
        let target = CGPoint(x: 0.16, y: 0.74)
        mouse.scroll(at: p, size: size, precise: false, delta: CGSize(width: 1, height: -2), began: false)
        mouse.scroll(at: p, size: size, precise: true, delta: CGSize(width: -12, height: 12), began: true)
        mouse.scroll(at: p, size: size, precise: true, delta: CGSize(width: -12, height: 12), began: false)
        await verify([.scroll(target, 1, -2), .scroll(target, -1, 1)], model: model, recorder: recorder)
    }
}
#endif
