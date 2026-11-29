import Foundation
import ScrctlGuiCanvas
import XCTest
@testable import ScrctlGuiUI

final class RemoteFrameBatchTests: XCTestCase {
    func testOverflowUsesLatestSnapshotWithoutLosingDisjointDamage() {
        let first = patch(sequence: 1)
        let batch = RemoteFrameBatch(first)
        for sequence in UInt64(2)...8 {
            XCTAssertTrue(batch.append(patch(sequence: sequence), snapshot: {
                XCTFail("Should keep the incremental patches while there is room")
                return nil
            }))
        }
        let full = RemoteFrame(width: 2, height: 1, data: Data([9, 8, 0, 255, 7, 6, 0, 255]), sequence: 9)
        XCTAssertTrue(batch.append(patch(sequence: 9), snapshot: { full }))
        XCTAssertTrue(batch.append(patch(sequence: 10), snapshot: { nil }))
        let delivered = batch.take()
        XCTAssertEqual(delivered.map(\.sequence), [9, 10])
        XCTAssertNil(delivered.first?.region)
        XCTAssertEqual(delivered.first?.data, full.data)
        XCTAssertFalse(batch.append(patch(sequence: 11), snapshot: { nil }))
        XCTAssertTrue(batch.take().isEmpty)
    }

    func testGeometryChangeStartsAnotherDelivery() {
        let batch = RemoteFrameBatch(patch(sequence: 1))
        let resized = RemoteFrame(width: 4, height: 1, data: Data(count: 16), sequence: 2)
        XCTAssertFalse(batch.append(resized, snapshot: { nil }))
        XCTAssertEqual(batch.take().map(\.sequence), [1])
    }

    private func patch(sequence: UInt64) -> RemoteFrame {
        RemoteFrame(width: 2, height: 1, region: RemoteRegion(x: 0, y: 0, width: 1, height: 1),
                    data: Data(count: 4), sequence: sequence)
    }
}
