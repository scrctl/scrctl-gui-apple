#if os(macOS)
import CoreVideo
import Metal
import ScrctlGuiCanvas
import XCTest

final class HEVCRTPDecoderTests: XCTestCase {
    // Single red frame from libx265, 8-bit SDR. No recording or session material.
    private let vps = Data(base64Encoded: "QAEMAf//AWAAAAMAkAAAAwAAAwAelZgJ")!
    private let sps = Data(base64Encoded: "QgEBAWAAAAMAkAAAAwAAAwAeoBAgSWWVmkkyvAWgIAAAAwAgAAADAyE=")!
    private let pps = Data(base64Encoded: "RAHBcrQiQA==")!
    private let idr = Data(base64Encoded: "KAGvHYD3z4D/8cwfyl4XM5WuvrNYhqAAaAAG9A==")!

    private func packet(_ sequence: UInt16, _ timestamp: UInt8, _ data: Data, end: Bool = true) -> Data {
        Data([0x80, end ? 0xe4 : 100, UInt8(sequence >> 8), UInt8(truncatingIfNeeded: sequence),
              0, 0, 0, timestamp, 0, 0, 0, 7]) + data
    }

    private func aggregate(_ units: [Data]) -> Data {
        var result = Data([96, 1])
        for unit in units {
            result.append(contentsOf: [0, UInt8(unit.count)])
            result.append(unit)
        }
        return result
    }

    @MainActor
    func testInBandConfigurationAndSizeChange() throws {
        let decoder = HEVCRTPDecoder(payloadType: 100, ssrc: 7)
        XCTAssertNil(decoder.hardwareAccelerated)
        XCTAssertNil(try decoder.decode(authenticatedRTP: packet(65534, 1, idr)))
        XCTAssertNil(try decoder.decode(authenticatedRTP: packet(65535, 2, aggregate([vps, sps, pps]))))
        let first = try XCTUnwrap(decoder.decode(authenticatedRTP: packet(0, 3, idr)))
        XCTAssertEqual(CVPixelBufferGetWidth(first), 128)
        XCTAssertEqual(CVPixelBufferGetHeight(first), 72)
        let sps2 = Data(base64Encoded: "QgEBAWAAAAMAkAAAAwAAAwAeoBggcfeWVmkkyvAWgIAAAAMAgAAADIQ=")!
        let idr2 = Data(base64Encoded: "KAGvHYD3z4D/8cwfyl4XM5WuvrNYbXjwApwHeLSA")!
        let next = packet(1, 4, aggregate([vps, sps2, pps, idr2]))
        let second = try XCTUnwrap(decoder.decode(authenticatedRTP: next))
        XCTAssertEqual(CVPixelBufferGetWidth(second), 192)
        XCTAssertEqual(CVPixelBufferGetHeight(second), 108)
        XCTAssertNil(try decoder.decode(authenticatedRTP: next))
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        let renderer = RemoteCanvasRenderer()
        XCTAssertTrue(renderer.updateFullFrame(pixelBuffer: first))
        XCTAssertEqual(renderer.snapshot()?.width, 128)
        XCTAssertTrue(renderer.updateFullFrame(pixelBuffer: second))
        let snapshot = try XCTUnwrap(renderer.snapshot())
        XCTAssertEqual(snapshot.width, 192)
        XCTAssertEqual(snapshot.height, 108)
        let pixels = try XCTUnwrap(snapshot.dataProvider?.data)
        let bgra = try XCTUnwrap(CFDataGetBytePtr(pixels))
        XCTAssertLessThan(bgra[0], 16)
        XCTAssertLessThan(bgra[1], 16)
        XCTAssertGreaterThan(bgra[2], 235)
    }

    func testFragmentedKeyframeAndDuplicate() throws {
        let decoder = HEVCRTPDecoder(payloadType: 100, ssrc: 7)
        let config = packet(1, 1, aggregate([vps, sps, pps]), end: false)
        let first = packet(2, 1, Data([98, 1, 0x94]) + idr[2..<12], end: false)
        let last = packet(3, 1, Data([98, 1, 0x54]) + idr.dropFirst(12))
        XCTAssertNil(try decoder.decode(authenticatedRTP: config))
        XCTAssertNil(try decoder.decode(authenticatedRTP: first))
        XCTAssertNil(try decoder.decode(authenticatedRTP: first))
        let image = try XCTUnwrap(decoder.decode(authenticatedRTP: last))
        XCTAssertEqual(CVPixelBufferGetWidth(image), 128)
    }

    func testAppleScreenSharingFieldIsPerPacketNotPerNAL() throws {
        let decoder = HEVCRTPDecoder(payloadType: 100, ssrc: 7, packetization: .appleScreenSharing)
        let ap = Data([96, 1, 0, 9]) + aggregate([vps, sps, pps]).dropFirst(2)
        let first = Data([98, 1, 0x94, 0, 10]) + idr[2..<12]
        let last = Data([98, 1, 0x54, 0, 10]) + idr.dropFirst(12)
        XCTAssertNil(try decoder.decode(authenticatedRTP: packet(1, 1, ap, end: false)))
        XCTAssertNil(try decoder.decode(authenticatedRTP: packet(2, 1, first, end: false)))
        let frame = try XCTUnwrap(decoder.decode(authenticatedRTP: packet(3, 1, last)))
        XCTAssertEqual(CVPixelBufferGetWidth(frame), 128)
        XCTAssertEqual(CVPixelBufferGetHeight(frame), 72)
    }

    func testAppleRejectsTruncatedFUAndWaitsForRandomAccess() throws {
        let decoder = HEVCRTPDecoder(payloadType: 100, ssrc: 7, packetization: .appleScreenSharing)
        let ap = Data([96, 1, 0, 1]) + aggregate([vps, sps, pps]).dropFirst(2)
        XCTAssertNil(try decoder.decode(authenticatedRTP: packet(1, 1, ap)))
        let truncated = Data([98, 1, 0x94, 0, 2])
        XCTAssertNil(try decoder.decode(authenticatedRTP: packet(2, 2, truncated)))
        let single = Data(idr.prefix(2)) + Data([0, 3]) + idr.dropFirst(2)
        let image = try XCTUnwrap(decoder.decode(authenticatedRTP: packet(3, 3, single)))
        XCTAssertEqual(CVPixelBufferGetHeight(image), 72)
    }

    func testDamagedAggregateCannotConfigureDecoder() throws {
        let decoder = HEVCRTPDecoder(payloadType: 100, ssrc: 7)
        let bad = aggregate([vps, sps, pps]) + Data([0, 9, 1])
        XCTAssertNil(try decoder.decode(authenticatedRTP: packet(1, 1, bad)))
        XCTAssertNil(try decoder.decode(authenticatedRTP: packet(2, 2, idr)))
        let config = packet(3, 3, aggregate([vps, sps, pps]), end: false)
        XCTAssertNil(try decoder.decode(authenticatedRTP: config))
        XCTAssertNil(try decoder.decode(authenticatedRTP: packet(5, 3, idr)))
        XCTAssertNil(try decoder.decode(authenticatedRTP: packet(6, 4, idr)))
        let valid = packet(7, 5, aggregate([vps, sps, pps, idr]))
        XCTAssertNotNil(try decoder.decode(authenticatedRTP: valid))
    }
}
#endif
