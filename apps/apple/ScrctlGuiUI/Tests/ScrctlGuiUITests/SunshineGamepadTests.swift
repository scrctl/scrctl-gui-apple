import GameController
import struct ScrctlGuiCore.GsGamepad
import XCTest
@testable import ScrctlGuiUI

final class SunshineGamepadTests: XCTestCase {
    func testExtendedGamepadButtonsAndAxes() throws {
        let controller = GCController.withExtendedGamepad()
        let pad = try XCTUnwrap(controller.extendedGamepad)
        let buttons: [(GCControllerButtonInput, UInt32)] = [
            (pad.buttonMenu, 0x0010), (try XCTUnwrap(pad.buttonOptions), 0x0020),
            (try XCTUnwrap(pad.leftThumbstickButton), 0x0040), (try XCTUnwrap(pad.rightThumbstickButton), 0x0080),
            (pad.leftShoulder, 0x0100), (pad.rightShoulder, 0x0200),
            (pad.buttonA, 0x1000), (pad.buttonB, 0x2000), (pad.buttonX, 0x4000), (pad.buttonY, 0x8000)
        ]
        for (button, mask) in buttons {
            button.setValue(1)
            XCTAssertEqual(SunshineGamepad.read(pad, index: 0).buttons, mask)
            button.setValue(0)
        }
        pad.dpad.setValueForXAxis(-1, yAxis: 1)
        pad.buttonY.setValue(1)
        XCTAssertEqual(SunshineGamepad.read(pad, index: 3).buttons, 0x8005)
        pad.dpad.setValueForXAxis(1, yAxis: -1)
        pad.leftThumbstick.setValueForXAxis(-1, yAxis: 0)
        pad.rightThumbstick.setValueForXAxis(0, yAxis: 1)
        pad.leftTrigger.setValue(0.5)
        pad.rightTrigger.setValue(1)
        XCTAssertEqual(SunshineGamepad.read(pad, index: 3),
                       GsGamepad(index: 3, connected: true, buttons: 0x800A, leftTrigger: 128, rightTrigger: 255,
                                 leftX: -32767, leftY: 0, rightX: 0, rightY: 32767))
    }

    func testDeadZoneRescalesRadiallyAndRejectsInvalidSamples() {
        let quiet = SunshineGamepad.stick(0.06, -0.07)
        XCTAssertEqual(quiet.x, 0)
        XCTAssertEqual(quiet.y, 0)
        let angled = SunshineGamepad.stick(0.3, -0.4)
        XCTAssertEqual(angled.x, 8490, accuracy: 1)
        XCTAssertEqual(angled.y, -11320, accuracy: 1)
        XCTAssertEqual(SunshineGamepad.stick(1.2, -1.6).x, 32767)
        XCTAssertEqual(SunshineGamepad.stick(1.2, -1.6).y, -32767)
        XCTAssertEqual(SunshineGamepad.stick(.nan, 1).y, 0)
        XCTAssertEqual(SunshineGamepad.stick(1, .infinity).x, 0)
        XCTAssertEqual([-.infinity, -1, 0.01, 0.5, 1, 2, .nan].map(SunshineGamepad.trigger), [0, 0, 0, 128, 255, 255, 0])
    }

    func testHotPlugAndFourStableSlotsWithWaitingController() {
        var seats = SunshineGamepadSlots<Int>()
        XCTAssertEqual(seats.reconcile([8, 9, 10, 11, 12]).map(\.index), [0, 1, 2, 3])
        XCTAssertEqual(seats.devices, [8, 9, 10, 11])
        XCTAssertTrue(seats.reconcile([12, 10, 9, 8, 11]).isEmpty)
        XCTAssertEqual(seats.reconcile([11, 12, 10, 8]), [
            SunshineGamepad.neutral(1, connected: false), SunshineGamepad.neutral(1, connected: true)
        ])
        XCTAssertEqual(seats.devices, [8, 12, 10, 11])
        XCTAssertNil(seats.change(SunshineGamepad.neutral(1, connected: true), from: 9))
        XCTAssertEqual(seats.disconnect(), (0...3).map { SunshineGamepad.neutral($0, connected: false) })
        XCTAssertTrue(seats.disconnect().isEmpty)
        XCTAssertEqual(seats.reconcile([10, 12, 11]).map(\.index), [1, 2, 3])
        XCTAssertEqual(seats.devices, [nil, 12, 10, 11])
        XCTAssertEqual(seats.reconcile([10, 8, 12, 11]).map(\.index), [0])
    }

    func testEveryPadMustReturnToNeutralIndependentlyAfterFocusChanges() {
        var seats = SunshineGamepadSlots<Int>()
        _ = seats.reconcile([11, 22])
        let rest = SunshineGamepad.neutral(0, connected: true)
        var held = rest
        held.buttons = 0x1000
        held.leftX = -2000
        held.rightTrigger = 1
        XCTAssertNil(seats.change(rest, from: 11))
        XCTAssertEqual(seats.change(held, from: 11), held)
        XCTAssertNil(seats.change(held, from: 11))
        _ = seats.disconnect()
        XCTAssertNil(seats.change(rest, from: 11))
        _ = seats.reconcile([22, 11])
        XCTAssertNil(seats.change(held, from: 11))
        held.buttons = 0
        XCTAssertNil(seats.change(held, from: 11))
        held.leftX = 0
        XCTAssertNil(seats.change(held, from: 11))
        var other = SunshineGamepad.neutral(1, connected: true)
        XCTAssertNil(seats.change(other, from: 22))
        other.rightY = 1000
        XCTAssertEqual(seats.change(other, from: 22), other)
        XCTAssertNil(seats.change(rest, from: 11))
        XCTAssertEqual(seats.change(held, from: 11), held)
        XCTAssertEqual(seats.change(rest, from: 11), rest)
    }
}
