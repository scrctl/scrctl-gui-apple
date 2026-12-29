import XCTest
@testable import ScrctlGuiUI

final class SunshineHIDTests: XCTestCase {
    func testUsesPhysicalPositionsForMovementNavigationAndFunctionKeys() {
        var keyboard = SunshineHIDKeyboard()
        for (usage, vk): (Int, UInt16) in [
            (0x1A, 0x57), (0x04, 0x41), (0x16, 0x53), (0x07, 0x44), // WASD
            (0x27, 0x30), (0x29, 0x1B), (0x31, 0xDC), (0x35, 0xC0), // 0, Esc, backslash, grave
            (0x4C, 0x2E), (0x4F, 0x27), (0x50, 0x25), (0x51, 0x28), (0x52, 0x26),
            (0x3A, 0x70), (0x45, 0x7B), (0x68, 0x7C), (0x73, 0x87),
            (0x59, 0x61), (0x61, 0x69), (0x62, 0x60), (0x64, 0xE2)
        ] {
            XCTAssertEqual(keyboard.change(usage, down: true), .key(vk, down: true))
            XCTAssertEqual(keyboard.change(usage, down: true), .consumed)
            XCTAssertEqual(keyboard.change(usage, down: false), .key(vk, down: false))
        }
        XCTAssertNil(keyboard.change(0x80, down: true)) // Local volume
        XCTAssertTrue(keyboard.isEmpty)
    }

    func testMultipleKeysSharingOneVirtualKey() {
        var keyboard = SunshineHIDKeyboard()
        XCTAssertEqual(keyboard.change(0x28, down: true), .key(0x0D, down: true))
        XCTAssertEqual(keyboard.change(0x58, down: true), .consumed)
        XCTAssertEqual(keyboard.change(0x28, down: false), .consumed)
        XCTAssertEqual(keyboard.change(0x58, down: false), .key(0x0D, down: false))
        XCTAssertTrue(keyboard.isEmpty)
    }

    func testModifiersStayDownUntilBothSidesLiftAndResetOnLossOfFocus() {
        var keyboard = SunshineHIDKeyboard()
        XCTAssertEqual(keyboard.change(0xE0, down: true), .modifiers(.control))
        XCTAssertEqual(keyboard.change(0xE1, down: true), .modifiers([.shift, .control]))
        XCTAssertEqual(keyboard.change(0xE5, down: true), .modifiers([.shift, .control]))
        XCTAssertEqual(keyboard.change(0xE1, down: false), .modifiers([.shift, .control]))
        XCTAssertEqual(keyboard.change(0xE5, down: false), .modifiers(.control))
        XCTAssertFalse(keyboard.isEmpty)
        keyboard = SunshineHIDKeyboard()
        XCTAssertEqual(keyboard.change(0xE6, down: true), .modifiers(.option))
        XCTAssertEqual(keyboard.change(0xE7, down: true), .modifiers([.option, .command]))
    }

    func testMouseButtonChangesAreReportedOnceIncludingSideButtons() {
        var buttons = SunshinePointerButtons()
        var events: [Int] = []
        func send(_ button: UInt8, _ down: Bool) { events.append(Int(button) * (down ? 1 : -1)) }
        buttons.update(mask: 0b00011, send: send)
        buttons.update(mask: 0b00011, send: send)
        buttons.update(mask: 0b11101, send: send)
        buttons.update(mask: 0, send: send)
        XCTAssertEqual(events, [1, 3, -3, 2, 4, 5, -1, -2, -4, -5])
        XCTAssertTrue(buttons.isEmpty)
    }
}
