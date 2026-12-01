import Foundation
import Metal
import ScrctlGuiCanvas
import XCTest
@testable import ScrctlGuiUI

final class RemoteFrameBatchTests: XCTestCase {
    @MainActor
    func testSoftwarePatchAfterMetalFramePreservesOtherPixelsAndLeasedSurface() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 2, height: 1, mipmapped: false)
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let original = Data([1, 2, 3, 255, 4, 5, 6, 255])
        original.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, 2, 1), mipmapLevel: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: 8)
        }
        final class Lease: Sendable {}
        let surface = RemoteCanvasTexture(texture: texture, lease: Lease())
        let renderer = RemoteCanvasRenderer()
        XCTAssertTrue(renderer.updateFullFrame(texture: surface))
        XCTAssertEqual(RemoteFrame(texture: surface, sequence: 12).data, original)
        renderer.update(region: RemoteRegion(x: 1, y: 0, width: 1, height: 1),
                        width: 2, height: 1, pixels: Data([7, 8, 9, 255]))
        let snapshot = try XCTUnwrap(renderer.snapshot()?.dataProvider?.data)
        XCTAssertEqual(snapshot as Data, Data([1, 2, 3, 255, 7, 8, 9, 255]))
        XCTAssertEqual(surface.pixels(), original)
    }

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
