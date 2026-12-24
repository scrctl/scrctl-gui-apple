import Foundation
import XCTest
import ScrctlGuiUI
@testable import ScrctlGuiClient

final class HPStallMonitorTests: XCTestCase {
    func testMotionRequiresSustainedChangesAndProbesOnce() {
        let start = ContinuousClock.now
        var monitor = HPStallMonitor()
        for i in 0...12 {
            XCTAssertEqual(monitor.moved(to: Data([UInt8(i)]),
                                         now: start + .milliseconds(300 * i)), i == 5)
        }
    }

    func testIdleAndUnchangedCoordinatesDoNotProbe() {
        var monitor = HPStallMonitor()
        let start = ContinuousClock.now
        for i in 0...20 {
            XCTAssertFalse(monitor.moved(to: Data([UInt8(i / 4)]), now: start + .seconds(i)))
        }
    }

    func testRecoveryPreservesScaleAndAvoidsPaddedOldFrame() throws {
        for name in ["1280x2464", "640x1232@2", "1248x624@2"] {
            let target = try XCTUnwrap(MacDisplaySize(rawValue: name))
            let next = try XCTUnwrap(HPStallMonitor.recoveryMode(target: target, current: target.pixels))
            XCTAssertEqual(next.scale, target.scale)
            XCTAssertEqual(next.pixels.width + next.pixels.height, target.pixels.width + target.pixels.height - 64)
            XCTAssertNil(next.visibleSize(codedWidth: target.pixels.width, codedHeight: target.pixels.height, dynamic: false))
            XCTAssertEqual(HPStallMonitor.recoveryMode(target: target, current: next.pixels), target)
        }
    }
}
