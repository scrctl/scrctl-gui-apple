#if os(macOS)
import GameController
import ScrctlGuiCanvas
import struct ScrctlGuiCore.GsGamepad
import XCTest
@testable import ScrctlGuiUI

@MainActor
private final class SunshineDesktopRecorder: RemoteSessionService, SunshineSession, SunshineDesktopInput {
    enum Event: Equatable {
        case pointer(CGPoint)
        case key(UInt16, Bool)
        case side(UInt8, Bool)
        case gamepad(GsGamepad)
        case release
        case observe(Bool)
    }
    let browser = SunshineBrowser()
    let (events, output) = AsyncStream<RemoteSessionEvent>.makeStream()
    private(set) var disconnected = false
    private(set) var recorded: [Event] = []

    func makeSession() -> any RemoteSessionProtocol { self }
    func bind(_ renderer: RemoteCanvasRenderer, synchronize: @escaping @MainActor (Bool, Bool) -> Void) {}
    func perform(_ action: SunshineAction) {}
    func connect(profile: ConnectionProfile, password: String?, macSessionChoice: MacSessionChoice?) async {
        output.yield(.framebufferSize(width: 200, height: 100))
        output.yield(.state(.connected))
    }
    func disconnect() async {
        output.finish()
        disconnected = true
    }
    func setObserveMode(_ observing: Bool) async { recorded.append(.observe(observing)) }
    func sendPhysicalKey(_ virtualKey: UInt16, down: Bool) async { recorded.append(.key(virtualKey, down)) }
    func sendSideButton(_ button: UInt8, down: Bool) async { recorded.append(.side(button, down)) }
    func sendGamepad(_ state: GsGamepad) { recorded.append(.gamepad(state)) }
    func releaseDesktopInput() async { recorded.append(.release) }
    func sendPointer(_ event: PointerEvent) async { recorded.append(.pointer(CGPoint(x: event.x, y: event.y))) }
    func sendKey(_ event: RemoteKeyEvent) async { XCTFail("Unexpected synthetic keystroke") }
    func sendClipboard(_ text: String, automatic: Bool) async { XCTFail("Unexpected clipboard upload") }
    func requestClipboard() async -> Bool {
        XCTFail("Unexpected clipboard fetch")
        return false
    }
    func setClipboardSharing(_ enabled: Bool) async { XCTAssertFalse(enabled) }
    func selectDisplay(_ id: Int?) async {}
}

@MainActor
private final class TestGamepadSurface: SunshineGamepadSurface {
    let gamepadModel: SessionViewModel?
    var hasGamepadFocus = true

    init(_ model: SessionViewModel) {
        gamepadModel = model
    }
}

@MainActor
final class SunshineDesktopInputTests: XCTestCase {
    private func connected(observe: Bool = false) async -> (SessionViewModel, SunshineDesktopRecorder) {
        let service = SunshineDesktopRecorder()
        let profile = ConnectionProfile(name: "Stream", host: "desktop.test", port: 47989, protocolKind: .sunshine)
            .normalized().forSession(observeOnly: observe)
        let model = SessionViewModel(profile: profile, service: service)
        model.start()
        await waitFor { model.state.isConnected }
        model.setScaling(.fit)
        return (model, service)
    }

    private func waitFor(_ ready: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(ready())
    }

    func testGamepadsRouteOnlyToFocusedSessionAndReleaseBeforeObserveOrClose() async throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try XCTUnwrap(controller.extendedGamepad)
        let router = SunshineGamepadRouter(controllers: { [controller] })
        let (first, a) = await connected()
        let (second, b) = await connected()
        defer {
            first.stop()
            second.stop()
        }
        first.gamepads = router
        second.gamepads = router
        let left = TestGamepadSurface(first), right = TestGamepadSurface(second)
        let connected = SunshineGamepad.neutral(0, connected: true)
        let disconnected = SunshineGamepad.neutral(0, connected: false)
        var pressed = connected
        pressed.buttons = 0x1000
        func button(_ down: Bool) {
            pad.buttonA.setValue(down ? 1 : 0)
            pad.valueChangedHandler?(pad, pad.buttonA)
        }
        router.focus(left)
        await waitFor { a.recorded.last == .gamepad(connected) }
        button(true)
        await waitFor { a.recorded.last == .gamepad(pressed) }
        let staleHandler = pad.valueChangedHandler
        router.focus(right)
        router.blur(left)
        router.update(first)
        await waitFor { a.recorded.last == .gamepad(disconnected) && b.recorded.last == .gamepad(connected) }
        staleHandler?(pad, pad.buttonA)
        button(true)
        second.sendPhysicalKey(0x41, down: true)
        await waitFor { b.recorded.last == .key(0x41, true) }
        XCTAssertEqual(b.recorded, [.gamepad(connected), .key(0x41, true)])
        button(false)
        button(true)
        await waitFor { b.recorded.last == .gamepad(pressed) }
        second.toggleObserveMode()
        await waitFor { b.recorded.last == .observe(true) }
        XCTAssertNil(pad.valueChangedHandler)
        let history = b.recorded.filter { if case .gamepad = $0 { true } else { false } }
        XCTAssertEqual(history, [.gamepad(connected), .gamepad(pressed), .gamepad(disconnected)])
        second.toggleObserveMode()
        await waitFor { b.recorded.last == .gamepad(connected) }
        second.stop()
        await waitFor { b.disconnected }
        XCTAssertTrue(b.recorded.contains(.observe(false)))
        XCTAssertEqual(b.recorded.filter { $0 == .gamepad(disconnected) }.count, 2)
        XCTAssertEqual(a.recorded, [.gamepad(connected), .gamepad(pressed), .gamepad(disconnected)])
        XCTAssertNil(pad.valueChangedHandler)
    }

    func testHotPlugReplacesHandlerEvenIfControllerReturnedBeforeEnumeration() async throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try XCTUnwrap(controller.extendedGamepad)
        let center = NotificationCenter()
        var available: [GCController] = []
        let router = SunshineGamepadRouter(controllers: { available }, notifications: center)
        let (model, service) = await connected()
        defer { model.stop() }
        model.gamepads = router
        let surface = TestGamepadSurface(model)
        let plugged = SunshineDesktopRecorder.Event.gamepad(SunshineGamepad.neutral(0, connected: true))
        let unplugged = SunshineDesktopRecorder.Event.gamepad(SunshineGamepad.neutral(0, connected: false))
        router.focus(surface)
        XCTAssertTrue(service.recorded.isEmpty)
        available = [controller]
        center.post(name: .GCControllerDidConnect, object: controller)
        await waitFor { service.recorded == [plugged] }
        let oldHandler = try XCTUnwrap(pad.valueChangedHandler)
        center.post(name: .GCControllerDidDisconnect, object: controller)
        center.post(name: .GCControllerDidConnect, object: controller)
        await waitFor { service.recorded == [plugged, unplugged, plugged] }
        let stale = GCController.withExtendedGamepad()
        let stalePad = try XCTUnwrap(stale.extendedGamepad)
        stalePad.buttonX.setValue(1)
        oldHandler(stalePad, stalePad.buttonX)
        available = []
        center.post(name: .GCControllerDidDisconnect, object: controller)
        await waitFor { service.recorded.last == unplugged }
        XCTAssertEqual(service.recorded, [plugged, unplugged, plugged, unplugged])
        XCTAssertNil(pad.valueChangedHandler)
        router.blur(surface)
    }

    func testBlurNeutralizesHeldPadAndTracksUnplugWithoutBackgroundAttach() async throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try XCTUnwrap(controller.extendedGamepad)
        let center = NotificationCenter()
        let router = SunshineGamepadRouter(controllers: { [controller] }, notifications: center)
        let (model, service) = await connected()
        defer { model.stop() }
        model.gamepads = router
        let surface = TestGamepadSurface(model)
        let neutral = SunshineGamepad.neutral(0, connected: true)
        var held = neutral
        held.leftTrigger = 255
        router.focus(surface)
        await waitFor { service.recorded == [.gamepad(neutral)] }
        func trigger(_ value: Float) {
            pad.leftTrigger.setValue(value)
            pad.valueChangedHandler?(pad, pad.leftTrigger)
        }
        trigger(1)
        await waitFor { service.recorded.last == .gamepad(held) }
        router.blur(surface)
        model.handleScenePhase(.inactive)
        await waitFor { service.recorded.last == .gamepad(neutral) }
        XCTAssertNil(pad.valueChangedHandler)
        model.handleScenePhase(.active)
        router.focus(surface)
        trigger(1)
        trigger(0)
        trigger(1)
        await waitFor { service.recorded.last == .gamepad(held) }
        let reports = service.recorded.filter { if case .gamepad = $0 { true } else { false } }
        XCTAssertEqual(reports, [.gamepad(neutral), .gamepad(held), .gamepad(neutral), .gamepad(held)])
        router.blur(surface)
        center.post(name: .GCControllerDidDisconnect, object: controller)
        center.post(name: .GCControllerDidConnect, object: controller)
        let unplug = SunshineDesktopRecorder.Event.gamepad(SunshineGamepad.neutral(0, connected: false))
        await waitFor { service.recorded.last == unplug }
        XCTAssertNil(pad.valueChangedHandler)
        router.focus(surface)
        await waitFor { service.recorded.last == .gamepad(neutral) }
        XCTAssertEqual(Array(service.recorded.suffix(3)), [.gamepad(neutral), unplug, .gamepad(neutral)])
    }

    func testGamepadPauseFocusAndSceneLossInvalidateQueuedEvents() async throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try XCTUnwrap(controller.extendedGamepad)
        let router = SunshineGamepadRouter(controllers: { [controller] })
        let (model, service) = await connected()
        defer { model.stop() }
        model.gamepads = router
        let surface = TestGamepadSurface(model)
        let up = SunshineDesktopRecorder.Event.gamepad(SunshineGamepad.neutral(0, connected: true))
        let down = SunshineDesktopRecorder.Event.gamepad(SunshineGamepad.neutral(0, connected: false))
        router.focus(surface)
        await waitFor { service.recorded.last == up }
        pad.buttonA.setValue(1)
        pad.valueChangedHandler?(pad, pad.buttonA)
        surface.hasGamepadFocus = false
        router.blur(surface)
        await waitFor { service.recorded.count >= 2 }
        XCTAssertEqual(service.recorded, [up, up])
        XCTAssertNil(pad.valueChangedHandler)
        surface.hasGamepadFocus = true
        router.focus(surface)
        await waitFor { service.recorded.last == up }
        service.output.yield(.inputSuspended(true))
        await waitFor { model.inputSuspended && service.recorded.contains(down) && pad.valueChangedHandler == nil }
        service.output.yield(.inputSuspended(false))
        await waitFor { !model.inputSuspended && service.recorded.last == up }
        model.handleScenePhase(.inactive)
        XCTAssertNil(pad.valueChangedHandler)
        model.handleScenePhase(.active)
        await waitFor { service.recorded.filter { $0 == up }.count == 4 }
        let history = service.recorded.filter { if case .gamepad = $0 { true } else { false } }
        XCTAssertEqual(history, [up, up, down, up, up])
    }

    func testObserveGatesHardwareAndReleasesBeforeModeChange() async {
        let (model, service) = await connected(observe: true)
        XCTAssertFalse(model.shouldWatchClipboard)
        XCTAssertFalse(model.supportsFileTransfer)
        XCTAssertTrue(model.isObserving)
        let size = CGSize(width: 100, height: 100)
        let point = CGPoint(x: 25, y: 50)
        model.sendPhysicalKey(0x57, down: true)
        model.mouseInput.down(3, control: false, at: point, size: size)
        model.toggleObserveMode()
        model.sendPhysicalKey(0x41, down: true)
        model.mouseInput.down(3, control: false, at: CGPoint(x: 25, y: 10), size: size) // letterbox
        model.mouseInput.down(3, control: false, at: point, size: size)
        model.toggleObserveMode()
        model.sendPhysicalKey(0x41, down: false)
        model.mouseInput.up(3, at: point, size: size)
        model.stop()
        await waitFor { service.disconnected }
        XCTAssertEqual(service.recorded, [
            .observe(false), .key(0x41, true), .pointer(CGPoint(x: 0.25, y: 0.5)), .side(4, true),
            .release, .observe(true), .release
        ])
    }

    func testFocusLossAndInterruptedVideoReleaseWithoutChangingPreference() async {
        let (model, service) = await connected()
        model.sendPhysicalKey(0x57, down: true)
        model.handleScenePhase(.inactive)
        model.sendPhysicalKey(0x44, down: true)
        model.handleScenePhase(.active)
        model.sendSideButton(5, down: true)
        service.output.yield(.inputSuspended(true))
        await waitFor { model.inputSuspended }
        XCTAssertFalse(model.isObserving)
        model.sendSideButton(4, down: true)
        model.sendPhysicalKey(0x41, down: true)
        service.output.yield(.inputSuspended(false))
        await waitFor { !model.inputSuspended }
        model.sendPhysicalKey(0x53, down: true)
        model.sendPhysicalKey(0x53, down: false)
        model.stop()
        await waitFor { service.disconnected }
        XCTAssertEqual(service.recorded, [
            .key(0x57, true), .release, .side(5, true), .release, .key(0x53, true), .key(0x53, false), .release
        ])
    }
}
#endif
