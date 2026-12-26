#if os(macOS)
import CoreVideo
import Metal
import VideoToolbox
@testable import ScrctlGuiCanvas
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

    func testInterruptedOutputIsNotARecoveryFrame() throws {
        // VideoToolbox can deliver a placeholder even when status is noErr.
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA,
                                           nil, &buffer), kCVReturnSuccess)
        let pixel = try XCTUnwrap(buffer)
        XCTAssertNil(HEVCSDRDecoder.usableImage(pixel, flags: .frameInterrupted))
        XCTAssertNil(HEVCSDRDecoder.usableImage(pixel, flags: [.frameDropped, .imageBufferModifiable]))
        XCTAssertTrue(HEVCSDRDecoder.usableImage(pixel, flags: []) === pixel)
        XCTAssertTrue(HEVCSDRDecoder.usableImage(pixel, flags: [.asynchronous, .imageBufferModifiable]) === pixel)
        XCTAssertNil(HEVCSDRDecoder.usableImage(nil, flags: []))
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

    func testSilentLostMarkerReleasesPredictionAndRejectsLateTail() throws {
        let decoder = HEVCRTPDecoder(payloadType: 100, ssrc: 7)
        let frame = aggregate([vps, sps, pps, idr])
        XCTAssertNotNil(try decoder.decode(authenticatedRTP: packet(1, 1, frame)))
        XCTAssertNil(decoder.pictureLossRequest())
        decoder.expireIncompletePicture()
        XCTAssertFalse(decoder.awaitingDesktop)
        for time in UInt8(2)...4 {
            let seq = UInt16(time) * 3 - 4
            let first = Data([98, 1, 0x94]) + idr.dropFirst(2).prefix(6)
            let last = Data([98, 1, 0x54]) + idr.dropFirst(8)
            XCTAssertNil(try decoder.decode(authenticatedRTP: packet(seq, time, first, end: false)))
            XCTAssertTrue(decoder.waitingForMarker)
            decoder.expireIncompletePicture()
            XCTAssertFalse(decoder.waitingForMarker)
            XCTAssertTrue(decoder.awaitingDesktop)
            XCTAssertNotNil(decoder.pictureLossRequest())
            XCTAssertNil(try decoder.decode(authenticatedRTP: packet(seq + 1, time, last)))
            XCTAssertTrue(decoder.awaitingDesktop)
            XCTAssertNotNil(try decoder.decode(authenticatedRTP: packet(seq + 2, time + 10, idr)))
            XCTAssertNil(decoder.pictureLossRequest())
            XCTAssertFalse(decoder.awaitingDesktop)
        }
    }

    func testGapRebuildsSessionEvenWhenParameterSetsAreUnchanged() throws {
        let decoder = HEVCRTPDecoder(payloadType: 100, ssrc: 7)
        let frame = aggregate([vps, sps, pps, idr])
        XCTAssertNotNil(try decoder.decode(authenticatedRTP: packet(1, 1, frame)))
        let original = try XCTUnwrap(decoder.decoder)
        XCTAssertNotNil(try decoder.decode(authenticatedRTP: packet(2, 2, idr)))
        XCTAssertTrue(decoder.decoder === original)
        XCTAssertNotNil(try decoder.decode(authenticatedRTP: packet(4, 4, idr)))
        XCTAssertFalse(decoder.decoder === original)
        let first = Data([98, 1, 0x94]) + idr.dropFirst(2).prefix(6)
        XCTAssertNil(try decoder.decode(authenticatedRTP: packet(5, 5, first, end: false)))
        decoder.expireIncompletePicture()
        XCTAssertNil(decoder.decoder)
        XCTAssertNil(try decoder.decode(authenticatedRTP: packet(6, 6, Data([2, 1, 128]))))
        XCTAssertNil(decoder.decoder)
        XCTAssertNotNil(try decoder.decode(authenticatedRTP: packet(7, 7, idr)))
    }

    func testLossBeforeIDRAndWithinPicture() throws {
        let decoder = HEVCRTPDecoder(payloadType: 100, ssrc: 7)
        let frame = aggregate([vps, sps, pps, idr])
        XCTAssertNotNil(try decoder.decode(authenticatedRTP: packet(1, 1, frame)))
        XCTAssertNotNil(try decoder.decode(authenticatedRTP: packet(3, 3, frame)))
        let start = Data([98, 1, 0x94]) + idr.dropFirst(2).prefix(6)
        XCTAssertNil(try decoder.decode(authenticatedRTP: packet(4, 4, start, end: false)))
        XCTAssertNil(try decoder.decode(authenticatedRTP: packet(6, 4, idr)))
        var laterSlice = idr
        laterSlice[2] &= 0x7f
        XCTAssertNil(try decoder.decode(authenticatedRTP: packet(8, 5, laterSlice)))
        XCTAssertNotNil(try decoder.decode(authenticatedRTP: packet(9, 6, idr)))
    }

    @MainActor
    func testCodedPaddingIsRemovedFromBothEdges() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 1088, kCVPixelFormatType_32BGRA, nil, &pixel), kCVReturnSuccess)
        let image = try XCTUnwrap(pixel)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(image, []), kCVReturnSuccess)
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(image))
        let stride = CVPixelBufferGetBytesPerRow(image)
        for row in 0..<1088 {
            memset(base.advanced(by: row * stride), (4..<1084).contains(row) ? 255 : 0, stride)
        }
        CVPixelBufferUnlockBaseAddress(image, [])
        let renderer = RemoteCanvasRenderer()
        XCTAssertFalse(renderer.updateFullFrame(pixelBuffer: image, visibleHeight: 1089))
        XCTAssertTrue(renderer.updateFullFrame(pixelBuffer: image, visibleHeight: 1080))
        let snapshot = try XCTUnwrap(renderer.snapshot())
        XCTAssertEqual(snapshot.height, 1080)
        let data = try XCTUnwrap(snapshot.dataProvider?.data)
        let bytes = try XCTUnwrap(CFDataGetBytePtr(data))
        XCTAssertEqual(bytes[0], 255)
        XCTAssertEqual(bytes[1079 * snapshot.bytesPerRow], 255)
    }

    func testPictureLossFeedbackRetriesAndRearms() {
        var feedback = PictureLossFeedback()
        let request = Data([4, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertNil(feedback.next(awaiting: true, now: 0))
        XCTAssertNil(feedback.next(awaiting: false, now: 1))
        XCTAssertEqual(feedback.next(awaiting: true, now: 2), request)
        XCTAssertNil(feedback.next(awaiting: true, now: 500_000_001))
        XCTAssertEqual(feedback.next(awaiting: true, now: 500_000_002), request)
        XCTAssertEqual(feedback.next(awaiting: true, now: 1_000_000_002), request)
        XCTAssertNil(feedback.next(awaiting: true, now: 2_000_000_002))
        XCTAssertNil(feedback.next(awaiting: false, now: 2_000_000_003))
        XCTAssertEqual(feedback.next(awaiting: true, now: 2_000_000_004), request)
    }

    @MainActor
    func testSparseStripPixelsAndRecoveryAtFragmentedIDR() throws {
        // Solid white and black 3840x544 IDRs generated with libx265.
        let config = ["QAEMAf//AWAAAAMAkAAAAwAAAwB4lZgJ", "QgEBAWAAAAMAkAAAAwAAAwB4oAHgIAiFllZpJMrwFoCAAAADAIAAAAyE", "RAHBcrRiQA=="]
        let white = Data(base64Encoded: """
            KAGvHRJ4rx06cuHDiPcBW6rxen7HAB/RMpQVoiaSAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAAD
            AAADAAADAAADAAADAAADA1qpccoFGIEngAAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAA
            AwAAAwAAAwAAAwFxkw2UIAAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAA
            AwAAB8yHAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAABAQAAA
            AwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAL2AAAAMAAAMAAAMA
            AAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMABCQAAAMAAAMAAAMAAAMAAAMAAAMA
            AAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAJeAAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMA
            AAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAxoAAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMCTg==
            """, options: .ignoreUnknownCharacters)!
        let black = Data(base64Encoded: """
            KAGvHRJ4rx06cuHDiPcBW//yTv7HAB/RMpQVoiaSAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAAD
            AAADAAADAAADAAADAAADA1qpccoFGIEngAAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAA
            AwAAAwAAAwAAAwFxkw2UIAAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAA
            AwAAB8yHAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAABAQAAA
            AwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAL2AAAAMAAAMAAAMA
            AAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMABCQAAAMAAAMAAAMAAAMAAAMAAAMA
            AAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAJeAAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMA
            AAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAxoAAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMCTg==
            """, options: .ignoreUnknownCharacters)!
        let decoder = HEVCRTPDecoder(payloadType: 100, ssrc: 7, packetization: .fourStrips4K)
        var seq = [UInt16](repeating: 0, count: 4)
        func strip(_ lane: Int, _ ts: UInt8, _ order: UInt8, _ image: Data) throws -> CVPixelBuffer? {
            func feed(_ body: Data, last: Bool) throws -> CVPixelBuffer? {
                var rtp = packet(seq[lane], ts, body, end: last)
                seq[lane] &+= 1
                rtp[11] += UInt8(lane)
                return try decoder.decode(authenticatedRTP: rtp)
            }
            let ap = aggregate(config.map { Data(base64Encoded: $0)! })
            XCTAssertNil(try feed(Data([96, 1, 0, order]) + ap.dropFirst(2), last: false))
            XCTAssertNil(try feed(Data([98, 1, 0x94, 0, order]) + image[2..<190], last: false))
            return try feed(Data([98, 1, 0x54, 0, order]) + image.dropFirst(190), last: true)
        }
        func rows(_ pixel: CVPixelBuffer) throws -> [Bool] {
            XCTAssertEqual(CVPixelBufferGetHeight(pixel), 2160)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(pixel, .readOnly), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel))
            let stride = CVPixelBufferGetBytesPerRow(pixel)
            return [0, 543, 544, 1087, 1088, 1631, 1632, 2159].map {
                base.load(fromByteOffset: $0 * stride, as: UInt8.self) > 128
            }
        }
        for lane in 0..<3 { XCTAssertNil(try strip(lane, 1, UInt8(lane), white)) }
        let original = try XCTUnwrap(strip(3, 1, 3, white))
        let renderer = RemoteCanvasRenderer()
        if MTLCreateSystemDefaultDevice()?.hasUnifiedMemory == true {
            let mapped = try XCTUnwrap(renderer.videoTexture(original))
            XCTAssertEqual(mapped.texture.width, 3840)
            XCTAssertEqual(mapped.texture.height, 2160)
            XCTAssertTrue(renderer.updateFullFrame(pixelBuffer: original))
        }
        XCTAssertNil(try strip(1, 2, 4, black))
        XCTAssertTrue(decoder.hasPendingDesktop)
        XCTAssertFalse(decoder.awaitingDesktop)
        let changed = try XCTUnwrap(decoder.flushDesktop())
        XCTAssertEqual(try rows(changed), [true, true, false, false, true, true, true, true])
        XCTAssertNil(decoder.flushDesktop())
        XCTAssertEqual(try rows(original), Array(repeating: true, count: 8))
        if MTLCreateSystemDefaultDevice()?.hasUnifiedMemory == true {
            XCTAssertTrue(renderer.updateFullFrame(pixelBuffer: changed))
            let snapshot = try XCTUnwrap(renderer.snapshot())
            let data = try XCTUnwrap(snapshot.dataProvider?.data)
            let bytes = try XCTUnwrap(CFDataGetBytePtr(data))
            XCTAssertGreaterThan(bytes[543 * snapshot.bytesPerRow], 128)
            XCTAssertLessThan(bytes[544 * snapshot.bytesPerRow], 128)
            XCTAssertGreaterThan(bytes[1088 * snapshot.bytesPerRow], 128)
            renderer.reset()
        }

        // Simulate a whole lost picture (#5). The next IDR has a complete
        // parameter packet and both fragments. Retain that IDR only, never
        // stale strips, then require the three remaining lanes.
        seq[2] &+= 3
        for lane in 0..<3 {
            XCTAssertNil(try strip(lane, 3, UInt8(lane + 6), black))
            XCTAssertFalse(decoder.hasPendingDesktop)
            XCTAssertTrue(decoder.awaitingDesktop)
        }
        let recovered = try XCTUnwrap(strip(3, 3, 9, black))
        XCTAssertFalse(decoder.awaitingDesktop)
        XCTAssertEqual(try rows(recovered), Array(repeating: false, count: 8))
        XCTAssertNil(decoder.pictureLossRequest())

        // Three silent losses. One expired tail arrives late, the other
        // two disappear. Recover only from a fresh, complete set of strips.
        for round in 0..<3 {
            let ts = UInt8(4 + 2 * round)
            let order = UInt8(10 + 5 * round)
            let lane = round + 1
            let image = round == 1 ? black : white
            var first = packet(seq[lane], ts, Data([98, 1, 0x94, 0, order]) + image[2..<190], end: false)
            first[11] += UInt8(lane)
            seq[lane] &+= 1
            XCTAssertNil(try decoder.decode(authenticatedRTP: first))
            XCTAssertTrue(decoder.waitingForMarker)
            decoder.expireIncompletePicture()
            XCTAssertTrue(decoder.awaitingDesktop)
            XCTAssertNotNil(decoder.pictureLossRequest())
            if round == 0 {
                var last = packet(seq[lane], ts, Data([98, 1, 0x54, 0, order]) + image.dropFirst(190))
                last[11] += UInt8(lane)
                XCTAssertNil(try decoder.decode(authenticatedRTP: last))
            }
            seq[lane] &+= 1
            for slot in 0..<3 {
                XCTAssertNil(try strip(slot, ts + 1, order + UInt8(slot) + 1, image))
                XCTAssertNil(decoder.flushDesktop())
                XCTAssertTrue(decoder.awaitingDesktop)
            }
            let desktop = try XCTUnwrap(strip(3, ts + 1, order + 4, image))
            XCTAssertEqual(try rows(desktop), Array(repeating: round != 1, count: 8))
            XCTAssertNil(decoder.pictureLossRequest())
            XCTAssertFalse(decoder.awaitingDesktop)
        }
    }

    func testSparseDesktopPreservesPredictionAcrossWrap() {
        var order = StripSequence()
        for lane in 0..<4 {
            let step = order.accept(lane: lane, timestamp: 42, sequence: .max, last: true,
                                    markerOrder: 65532 + UInt16(lane))
            XCTAssertTrue(step.accept)
            XCTAssertFalse(step.reset)
            XCTAssertEqual(step.newDesktop, lane == 0)
            XCTAssertEqual(step.picture, UInt32(lane))
        }
        let onlyTop = order.accept(lane: 0, timestamp: 43, sequence: 0, last: true, markerOrder: 0)
        XCTAssertTrue(onlyTop.accept && onlyTop.newDesktop && !onlyTop.reset)
        let middle = order.accept(lane: 1, timestamp: 44, sequence: 0, last: false, markerOrder: nil)
        XCTAssertTrue(middle.accept && middle.newDesktop && !middle.reset)
        let end = order.accept(lane: 1, timestamp: 44, sequence: 1, last: true, markerOrder: 1)
        XCTAssertTrue(end.accept && !end.newDesktop && !end.reset)
        XCTAssertEqual(middle.picture, end.picture)
        let bottom = order.accept(lane: 3, timestamp: 44, sequence: 0, last: true, markerOrder: 2)
        XCTAssertTrue(bottom.accept && !bottom.reset)
        let missing = order.accept(lane: 0, timestamp: 45, sequence: 1, last: true, markerOrder: 4)
        XCTAssertTrue(missing.reset)
        XCTAssertEqual(order.failure, .markerOrder(lane: 0, delta: 1))
    }

    func testStripSequenceRejectsMixedFragmentsAndGaps() {
        var order = StripSequence()
        XCTAssertTrue(order.accept(lane: 0, timestamp: 1, sequence: 1, last: false, markerOrder: nil).accept)
        let lost = order.accept(lane: 0, timestamp: 1, sequence: 3, last: true, markerOrder: 0)
        XCTAssertFalse(lost.accept)
        XCTAssertTrue(lost.reset)
        XCTAssertEqual(order.failure, .rtp(lane: 0, delta: 1))
        XCTAssertTrue(order.accept(lane: 2, timestamp: 2, sequence: 1, last: false, markerOrder: nil).accept)
        XCTAssertTrue(order.accept(lane: 3, timestamp: 2, sequence: 1, last: true, markerOrder: 1).reset)
        XCTAssertEqual(order.failure, .interruptedStrip(previous: 2, next: 3))
        XCTAssertFalse(order.accept(lane: 1, timestamp: 2, sequence: 1, last: true, markerOrder: 2).accept)
        XCTAssertEqual(order.failure, .laneOrder(previous: 3, next: 1))
        XCTAssertTrue(order.accept(lane: 1, timestamp: 3, sequence: 2, last: false, markerOrder: nil).accept)
        XCTAssertTrue(order.accept(lane: 1, timestamp: 4, sequence: 3, last: true, markerOrder: 3).reset)
        XCTAssertFalse(order.accept(lane: 0, timestamp: 5, sequence: 4, last: true, markerOrder: nil).accept)
    }

    func testRecoveryTracePreservesFirstFailureOnly() {
        var trace = RecoveryTrace()
        trace.record(.formatChange)
        XCTAssertNil(trace.transition(wasReady: false, ready: true, now: 0))
        trace.record(.rtp(lane: 2, delta: 14))
        trace.record(.payload)
        let event = trace.transition(wasReady: true, ready: false, now: 1_000)
        XCTAssertTrue(event?.contains("rtp(lane: 2, delta: 14)") == true)
        trace.record(.noPicture)
        XCTAssertNil(trace.transition(wasReady: false, ready: false, now: 2_000))
        let recovered = trace.transition(wasReady: false, ready: true, now: 63_001_000)
        XCTAssertTrue(recovered?.contains("complete_us=63000") == true)
        XCTAssertNil(trace.transition(wasReady: true, ready: true, now: 64_000_000))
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
