import ScrctlGuiUI
import XCTest
@testable import ScrctlGuiClient

private final class InputSink: SunshineInputSink {
    enum Event: Equatable {
        case position(UInt16, UInt16, UInt16, UInt16)
        case motion(Int16, Int16)
        case button(UInt8, Bool)
        case scroll(Int16, Int16)
        case key(UInt16, Bool, UInt8)
        case text(String)
        case release
    }
    var events: [Event] = []
    func mouseAbsolute(x: UInt16, y: UInt16, width: UInt16, height: UInt16) {
        events.append(.position(x, y, width, height))
    }
    func mouseRelative(dx: Int16, dy: Int16) { events.append(.motion(dx, dy)) }
    func mouseButton(button: UInt8, pressed: Bool) { events.append(.button(button, pressed)) }
    func scroll(vertical: Int16, horizontal: Int16) { events.append(.scroll(vertical, horizontal)) }
    func key(vk: UInt16, pressed: Bool, modifiers: UInt8) { events.append(.key(vk, pressed, modifiers)) }
    func text(text: String) { events.append(.text(text)) }
    func releaseInput() { events.append(.release) }
}

@MainActor
final class SunshineInputTests: XCTestCase {
    func testAbsolutePointerRejectsInvalidGeometryAndReleasesOutside() {
        let sink = InputSink()
        var input = SunshineInput()
        input.pointer(.init(action: .down, x: 0, y: 0), session: sink)
        input.width = 32769
        input.height = 1080
        input.pointer(.init(action: .down, x: 0, y: 0), session: sink)
        input.width = 1920
        for value in [Double.nan, .infinity, -0.1, 1.1] {
            input.pointer(.init(action: .down, x: 0, y: value), session: sink)
        }
        input.pointer(.init(action: .down, button: .right, x: 0.25, y: 0.5), session: sink)
        input.pointer(.init(action: .move, x: 1, y: 1), session: sink)
        input.pointer(.init(action: .up, button: .right, x: -1, y: 0), session: sink)
        XCTAssertEqual(sink.events, [.position(480, 540, 1920, 1080), .button(3, true),
                                     .position(1919, 1079, 1920, 1080), .button(3, false)])
    }

    func testRelativeMousePreservesSideButtonsAndDoesNotWarpOnWheel() {
        let sink = InputSink()
        var input = SunshineInput()
        input.width = 1280
        input.height = 720
        input.sideButton(4, down: true, session: sink)
        input.relative(mask: 5, dx: 0, dy: 0, wheel: 0, session: sink)
        input.relative(mask: 5, dx: 10, dy: -11, wheel: 2, session: sink)
        input.scroll(at: .zero, stepsX: 2, stepsY: -1, session: sink, absolute: false)
        input.relative(mask: 0, dx: .min, dy: .max, wheel: 0, session: sink)
        input.sideButton(4, down: false, session: sink)
        XCTAssertEqual(sink.events, [.button(4, true), .button(1, true), .button(3, true), .motion(10, -11),
                                     .scroll(-240, 0), .scroll(120, 240), .button(1, false), .button(3, false),
                                     .motion(.min, .max), .button(4, false)])
    }

    func testScrollUsesFrameCoordinatesAndSafeSignedWheelUnits() {
        let sink = InputSink()
        var input = SunshineInput()
        input.width = 1280
        input.height = 720
        input.scroll(at: CGPoint(x: 0.25, y: 0.25), stepsX: -1, stepsY: 1, session: sink)
        input.scroll(at: .zero, stepsX: .min, stepsY: .min, session: sink)
        XCTAssertEqual(sink.events, [.position(320, 180, 1280, 720), .scroll(-120, -120),
                                     .position(0, 0, 1280, 720), .scroll(.max, .min)])
    }

    func testHeldKeyAndModifierDoNotGetRetappedOrSurviveRelease() {
        let sink = InputSink()
        var input = SunshineInput()
        input.modifier(.shift, down: true, session: sink)
        input.physicalKey(0x57, down: true, session: sink)
        input.physicalKey(0x57, down: true, session: sink)
        input.key(.init(key: .text("w")), session: sink)
        input.physicalKey(0x44, down: true, session: sink)
        input.physicalKey(0x44, down: false, session: sink)
        input.release(session: sink)
        input.physicalKey(0x57, down: false, session: sink)
        input.modifier(.shift, down: false, session: sink)
        input.physicalKey(0x57, down: true, session: sink)
        input.physicalKey(0x57, down: false, session: sink)
        XCTAssertEqual(sink.events, [.key(0xA0, true, 1), .key(0x57, true, 1),
                                     .key(0x44, true, 1), .key(0x44, false, 1), .release,
                                     .key(0x57, true, 0), .key(0x57, false, 0)])
    }

    func testShiftedShortcutRestoresThePhysicalModifierMask() {
        let sink = InputSink()
        var input = SunshineInput()
        input.modifier(.control, down: true, session: sink)
        input.key(.init(key: .text("?")), session: sink)
        input.key(.init(key: .text("=")), session: sink)
        input.modifier(.control, down: false, session: sink)
        XCTAssertEqual(sink.events, [.key(0xA2, true, 2), .key(0xA0, true, 3),
                                     .key(0xBF, true, 3), .key(0xBF, false, 3), .key(0xA0, false, 2),
                                     .key(0xBB, true, 2), .key(0xBB, false, 2), .key(0xA2, false, 0)])
    }

    func testLargeIMECommitStaysWithinCoreLimitsWithoutSplittingUTF8() {
        let sink = InputSink()
        var input = SunshineInput()
        let start = String(repeating: "汉", count: 1365)
        input.key(.init(key: .text(start + "🎮按键")), session: sink)
        input.key(.init(key: .text("invalid\0text")), session: sink)
        XCTAssertEqual(sink.events, [.text(start), .text("🎮按键")])
    }

    func testShortcutsRespectHeldModifiersAndTextPreservesUnicode() {
        let sink = InputSink()
        var input = SunshineInput()
        input.modifier(.control, down: true, session: sink)
        input.key(.init(key: .deleteForward, modifiers: [.control, .option]), session: sink)
        input.key(.init(key: .text("c")), session: sink)
        input.modifier(.control, down: false, session: sink)
        input.key(.init(key: .text("d"), modifiers: .command), session: sink)
        input.key(.init(key: .text("中文 Café 👩🏽‍💻")), session: sink)
        input.key(.init(key: .function(0)), session: sink)
        input.key(.init(key: .function(12)), session: sink)
        XCTAssertEqual(sink.events, [.key(0xA2, true, 2), .key(0xA4, true, 6),
                                     .key(0x2E, true, 6), .key(0x2E, false, 6), .key(0xA4, false, 2),
                                     .key(0x43, true, 2), .key(0x43, false, 2), .key(0xA2, false, 0),
                                     .key(0x5B, true, 8), .key(0x44, true, 8), .key(0x44, false, 8),
                                     .key(0x5B, false, 0), .text("中文 Café 👩🏽‍💻"),
                                     .key(0x7B, true, 0), .key(0x7B, false, 0)])
    }
}
