import CoreGraphics
import XCTest
@testable import ScrctlGuiUI

final class TCPReceiveSampleTests: XCTestCase {
    @MainActor func testTrafficRateResets() {
        XCTAssertNil(TrafficPanel.rate(10, nil, 1))
        XCTAssertNil(TrafficPanel.rate(2, 3, 1))
        XCTAssertNil(TrafficPanel.rate(10, 2, 0))
        XCTAssertEqual(TrafficPanel.rate(10, 2, 0.5), 16)
    }

    func testManualPanelCornerOverridesAutomaticPlacementAndFitsAfterRotation() {
        func point(_ position: DiagnosticsPanelLayout.Position, _ width: CGFloat = 360) -> CGPoint {
            DiagnosticsPanelLayout.origin(
                panel: CGSize(width: 160, height: 100), in: CGSize(width: width, height: 600),
                image: nil, position: position
            )
        }
        XCTAssertEqual(point(.topLeft), .zero)
        XCTAssertEqual(point(.topRight), CGPoint(x: 200, y: 0))
        XCTAssertEqual(point(.bottomLeft), CGPoint(x: 0, y: 500))
        XCTAssertEqual(point(.bottomRight), CGPoint(x: 200, y: 500))
        XCTAssertEqual(point(.bottomRight, 140), CGPoint(x: 0, y: 500))
    }

    func testPanelPrefersLetterboxSpaceAndFallsBackToLeastOverlap() {
        let viewport = CGSize(width: 360, height: 600)
        let panel = CGSize(width: 160, height: 100)
        func origin(_ image: CGRect?) -> CGPoint {
            DiagnosticsPanelLayout.origin(panel: panel, in: viewport, image: image)
        }
        XCTAssertEqual(origin(nil), .zero)
        XCTAssertEqual(origin(CGRect(origin: .zero, size: viewport)), .zero)
        XCTAssertEqual(origin(CGRect(x: 0, y: 120, width: 360, height: 360)), .zero)
        XCTAssertEqual(origin(CGRect(x: 0, y: 0, width: 360, height: 450)), CGPoint(x: 0, y: 500))
        XCTAssertEqual(origin(CGRect(x: 0, y: 0, width: 190, height: 600)), CGPoint(x: 200, y: 0))
        XCTAssertEqual(origin(CGRect(x: 0, y: 0, width: 340, height: 550)), CGPoint(x: 200, y: 500))
    }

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
