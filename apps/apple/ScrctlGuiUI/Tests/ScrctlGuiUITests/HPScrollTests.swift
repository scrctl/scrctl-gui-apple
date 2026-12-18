import XCTest
@testable import ScrctlGuiUI

final class HPScrollTests: XCTestCase {
    func testVelocityAndPreferenceChanges() throws {
        let name = "HPScrollTests." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { prefs.removePersistentDomain(forName: name) }
        var scroll = HPScroll()
        func gain(_ time: Double, _ began: Bool = false) -> CGFloat {
            scroll.gain(for: CGSize(width: -20, height: 0), at: time, began: began, defaults: prefs)
        }
        XCTAssertEqual(gain(0, true), 1.3)
        XCTAssertEqual(gain(0.08), 1.3)
        XCTAssertEqual(gain(0.09), 2.6)
        XCTAssertEqual(gain(1), 1.3)
        prefs.set(false, forKey: HPScroll.accelerationKey)
        prefs.set("fast", forKey: HPScroll.speedKey)
        XCTAssertEqual(gain(1.01, true), 2)
        XCTAssertEqual(gain(1.02), 2)
        prefs.set("slow", forKey: HPScroll.speedKey)
        XCTAssertEqual(gain(1.03, true), 0.75)
    }
}
