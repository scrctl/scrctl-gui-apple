import XCTest
@testable import ScrctlGuiUI

final class GestureMotionTests: XCTestCase {
    func testVelocityAndPreferenceChanges() throws {
        let name = "GestureMotionTests." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { prefs.removePersistentDomain(forName: name) }
        var scroll = GestureMotion()
        func gain(_ time: Double, _ began: Bool = false) -> CGFloat {
            scroll.gain(for: CGSize(width: -20, height: 0), at: time, began: began, defaults: prefs)
        }
        XCTAssertEqual(gain(0, true), 1.3)
        XCTAssertEqual(gain(0.08), 1.3)
        XCTAssertEqual(gain(0.09), 2.6)
        XCTAssertEqual(gain(1), 1.3)
        prefs.set(false, forKey: GestureMotion.accelerationKey)
        prefs.set("fast", forKey: GestureMotion.speedKey)
        XCTAssertEqual(gain(1.01, true), 2)
        XCTAssertEqual(gain(1.02), 2)
        prefs.set("slow", forKey: GestureMotion.speedKey)
        XCTAssertEqual(gain(1.03, true), 0.75)
        var pointer = GestureMotion(pointer: true)
        let delta = CGSize(width: 20, height: 0)
        XCTAssertEqual(pointer.gain(for: delta, at: 0, began: true, defaults: prefs), 1)
        XCTAssertEqual(pointer.gain(for: delta, at: 0.01, began: false, defaults: prefs), 1)
        prefs.set("fast", forKey: GestureMotion.pointerSpeedKey)
        prefs.set(true, forKey: GestureMotion.pointerAccelerationKey)
        XCTAssertEqual(pointer.gain(for: delta, at: 1, began: true, defaults: prefs), 1.6)
        XCTAssertEqual(pointer.gain(for: delta, at: 1.01, began: false, defaults: prefs), 3.2)
        XCTAssertEqual(gain(1.04), 0.75)
    }
}
