import XCTest
@testable import ScrctlGuiUI

final class TCPReceiveSampleTests: XCTestCase {
    func testLivePauseSnapshotTakesPriorityOverLastModeEvent() {
        XCTAssertEqual(DiagnosticsUpdateState(mode: .live, livePaused: true), .draining)
        XCTAssertEqual(DiagnosticsUpdateState(mode: .onDemand, livePaused: false), .live)
        XCTAssertEqual(DiagnosticsUpdateState(mode: .onDemand, livePaused: nil), .onDemand)
        XCTAssertEqual(DiagnosticsUpdateState(mode: .live, livePaused: nil), .live)
        XCTAssertEqual(DiagnosticsUpdateState(mode: nil, livePaused: nil), .unknown)
    }

    func testBacklogUsesThisIntervalsReadSpeedAndRoundsUpToMilliseconds() {
        XCTAssertEqual(TCPReceiveSample(pendingBytes: 450_000, bytesPerSecond: 2_000_000).estimatedDrainMilliseconds, 225)
        XCTAssertEqual(TCPReceiveSample(pendingBytes: 1, bytesPerSecond: 2_000_000).estimatedDrainMilliseconds, 1)
    }

    func testEmptyQueueNeedsNoReadSpeedButMissingQueueIsUnknown() {
        XCTAssertEqual(TCPReceiveSample(pendingBytes: 0, bytesPerSecond: nil).estimatedDrainMilliseconds, 0)
        XCTAssertEqual(TCPReceiveSample(pendingBytes: 0, bytesPerSecond: 0).estimatedDrainMilliseconds, 0)
        XCTAssertNil(TCPReceiveSample(pendingBytes: nil, bytesPerSecond: 1_000).estimatedDrainMilliseconds)
    }

    func testBacklogWithoutValidReadSpeedIsUnknown() {
        let rates: [Double?] = [nil, 0, -1, .infinity, .nan]
        for rate in rates {
            XCTAssertNil(TCPReceiveSample(pendingBytes: 1, bytesPerSecond: rate).estimatedDrainMilliseconds)
        }
    }
}
