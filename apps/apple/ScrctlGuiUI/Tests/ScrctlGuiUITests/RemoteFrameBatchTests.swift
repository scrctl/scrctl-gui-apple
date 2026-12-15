import Foundation
import Metal
@testable import ScrctlGuiCanvas
import XCTest
@testable import ScrctlGuiUI

final class RemoteFrameBatchTests: XCTestCase {
    @MainActor
    func testSoftwarePatchAfterMetalFramePreservesOtherPixelsAndLeasedSurface() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 2, height: 2, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let alignment = device.minimumLinearTextureAlignment(for: .bgra8Unorm)
        guard alignment > 0 else { throw XCTSkip("Buffer-backed Metal textures unavailable") }
        let stride = ((8 + alignment - 1) / alignment) * alignment
        let buffer = try XCTUnwrap(device.makeBuffer(length: stride * 2, options: .storageModeShared))
        let texture = try XCTUnwrap(buffer.makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: stride))
        let original = Data([1, 2, 3, 255, 4, 5, 6, 255, 10, 11, 12, 255, 13, 14, 15, 255])
        original.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: 8)
        }
        final class Lease: Sendable {}
        let surface = RemoteCanvasTexture(texture: texture, lease: Lease())
        let renderer = RemoteCanvasRenderer()
        XCTAssertTrue(renderer.updateFullFrame(texture: surface))
        XCTAssertEqual(RemoteFrame(texture: surface, sequence: 12).data, original)
        let baselineRevision = renderer.frameRevision
        renderer.update(region: RemoteRegion(x: 1, y: 0, width: 1, height: 2),
                        width: 2, height: 2, bytesPerRow: 8,
                        pixels: Data([7, 8, 9, 255, 0, 0, 0, 0, 16, 17, 18, 255, 0, 0, 0, 0]))
        XCTAssertEqual(renderer.frameRevision, baselineRevision + 1)
        renderer.update(region: RemoteRegion(x: 1, y: 1, width: 1, height: 1),
                        width: 2, height: 2, pixels: Data([19, 20, 21, 255]))
        XCTAssertEqual(renderer.frameRevision, baselineRevision + 2)
        let snapshot = try XCTUnwrap(renderer.snapshot()?.dataProvider?.data)
        XCTAssertEqual(snapshot as Data, Data([1, 2, 3, 255, 7, 8, 9, 255, 10, 11, 12, 255, 19, 20, 21, 255]))
        XCTAssertNotNil(renderer.thumbnail(maxDimension: 1))
        XCTAssertEqual(try XCTUnwrap(renderer.thumbnail(maxDimension: 2)?.dataProvider?.data) as Data,
                       snapshot as Data)
        XCTAssertEqual(surface.pixels(), original)
        renderer.updateFullFrame(width: 2, height: 2, pixels: original)
        XCTAssertEqual(try XCTUnwrap(renderer.snapshot()?.dataProvider?.data) as Data, original)
        renderer.reset()
        XCTAssertNil(renderer.snapshot())
    }

    @MainActor
    func testCompositeTargetSurvivesSameSizeDirectAndCPUFramesUntilResizeOrReset() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        final class Lease: Sendable {}

        func surface(width: Int, height: Int, pixel: UInt8) throws -> RemoteCanvasTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            descriptor.storageMode = .shared
            let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            Data(repeating: pixel, count: width * height * 4).withUnsafeBytes {
                texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                withBytes: $0.baseAddress!, bytesPerRow: width * 4)
            }
            return RemoteCanvasTexture(texture: texture, lease: Lease())
        }

        func patch(_ renderer: RemoteCanvasRenderer, width: Int) {
            renderer.update(region: RemoteRegion(x: 1, y: 0, width: 1, height: 1),
                            width: width, height: 1, pixels: Data([9, 8, 7, 255]))
        }

        let renderer = RemoteCanvasRenderer()
        XCTAssertTrue(renderer.updateFullFrame(texture: try surface(width: 2, height: 1, pixel: 6)))
        patch(renderer, width: 2)
        let originalTarget = try XCTUnwrap(renderer.compositeTarget)

        // Switch immediately while the first composition may still be in flight.
        renderer.updateFullFrame(width: 2, height: 1, pixels: Data(repeating: 1, count: 8))
        XCTAssertEqual(try XCTUnwrap(renderer.snapshot()?.dataProvider?.data) as Data,
                       Data(repeating: 1, count: 8))
        XCTAssertTrue(renderer.compositeTarget === originalTarget)
        for pixel in [UInt8(2), 3, 4] {
            XCTAssertTrue(renderer.updateFullFrame(texture: try surface(width: 2, height: 1, pixel: pixel)))
            patch(renderer, width: 2)
            XCTAssertTrue(renderer.compositeTarget === originalTarget)
        }

        XCTAssertEqual(try XCTUnwrap(renderer.snapshot()?.dataProvider?.data) as Data,
                       Data([4, 4, 4, 4, 9, 8, 7, 255]))
        XCTAssertTrue(renderer.updateFullFrame(texture: try surface(width: 3, height: 1, pixel: 5)))
        XCTAssertNil(renderer.compositeTarget)
        patch(renderer, width: 3)
        XCTAssertFalse(renderer.compositeTarget === originalTarget)
        renderer.reset()
        XCTAssertNil(renderer.compositeTarget)
    }

    func testOverflowUsesLatestSnapshotWithoutLosingDisjointDamage() {
        func patch(sequence: UInt64) -> RemoteFrame {
            RemoteFrame(width: 9, height: 1, region: RemoteRegion(x: Int((sequence - 1) % 9), y: 0, width: 1, height: 1),
                        data: Data(count: 4), sequence: sequence)
        }
        let first = patch(sequence: 1)
        let batch = RemoteFrameBatch(first)
        for sequence in UInt64(2)...8 {
            XCTAssertTrue(batch.append(patch(sequence: sequence), snapshot: {
                XCTFail("Should keep the incremental patches while there is room")
                return nil
            }))
        }
        let full = RemoteFrame(width: 9, height: 1, data: Data(repeating: 9, count: 36), sequence: 9)
        XCTAssertTrue(batch.append(patch(sequence: 9), snapshot: { full }))
        XCTAssertTrue(batch.append(patch(sequence: 10), snapshot: { nil }))
        let delivered = batch.take()
        XCTAssertEqual(delivered.map(\.sequence), [9, 10])
        XCTAssertNil(delivered.first?.region)
        XCTAssertEqual(delivered.first?.data, full.data)
        XCTAssertFalse(batch.append(patch(sequence: 11), snapshot: { nil }))
        XCTAssertTrue(batch.take().isEmpty)
    }

    func testCoveredPatchesDoNotForceSnapshotsOrRemovePartialOverlaps() {
        let batch = RemoteFrameBatch(RemoteFrame(width: 4, height: 1, data: Data(count: 16), sequence: 1))
        func add(_ sequence: UInt64, _ x: Int, _ width: Int) {
            let next = RemoteFrame(width: 4, height: 1, region: RemoteRegion(x: x, y: 0, width: width, height: 1),
                                   data: Data(count: width * 4), sequence: sequence)
            XCTAssertTrue(batch.append(next) {
                XCTFail("Covered patches should not need a snapshot")
                return nil
            })
        }
        add(2, 0, 2)
        for n in UInt64(3)...18 { add(n, 2, 1) }
        add(19, 1, 3)
        XCTAssertEqual(batch.take().map(\.sequence), [1, 2, 19])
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
