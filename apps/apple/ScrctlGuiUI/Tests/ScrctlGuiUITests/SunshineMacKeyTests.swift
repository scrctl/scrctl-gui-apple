#if os(macOS)
import Carbon.HIToolbox
import XCTest
@testable import ScrctlGuiUI

@MainActor
final class SunshineMacKeyTests: XCTestCase {
    func testPhysicalKeysFollowPositionsInsteadOfTextLayout() {
        let mappings: [(Int, UInt16)] = [
            (kVK_ANSI_W, 0x57), (kVK_ANSI_A, 0x41), (kVK_ANSI_S, 0x53), (kVK_ANSI_D, 0x44),
            (kVK_ANSI_1, 0x31), (kVK_ANSI_Keypad1, 0x61), (kVK_ANSI_Quote, 0xDE),
            (kVK_Space, 0x20), (kVK_LeftArrow, 0x25), (kVK_F11, 0x7A), (kVK_F20, 0x83)
        ]
        for (mac, windows) in mappings {
            XCTAssertEqual(SunshineMouseView.virtualKey(UInt16(mac)), windows)
        }
        for code in [kVK_Command, kVK_Shift, kVK_RightOption, kVK_Control, kVK_Function] {
            XCTAssertNil(SunshineMouseView.virtualKey(UInt16(code)))
        }
    }
}
#endif
