import CoreVideo
import Foundation
import os
import XCTest
@testable import ScrctlGuiClient

final class SunshineMediaTests: XCTestCase {
    func testSunshinePrimesBeforePlaybackAndAgainOnlyAfterDraining() {
        var budget = SpicePlayback.Budget(mode: .sunshine)
        for _ in 0..<15 {
            XCTAssertTrue(budget.reserve(240, rate: 48_000))
            XCTAssertFalse(budget.ready)
        }
        XCTAssertTrue(budget.reserve(240, rate: 48_000))
        XCTAssertTrue(budget.ready)
        for _ in 0..<15 { budget.release(240) }
        XCTAssertTrue(budget.ready)
        XCTAssertTrue(budget.reserve(240, rate: 48_000))
        XCTAssertTrue(budget.ready)
        budget.release(240)
        budget.release(240)
        XCTAssertFalse(budget.ready)
        XCTAssertTrue(budget.reserve(240, rate: 48_000))
        XCTAssertFalse(budget.ready)
    }

    func testSunshineUsesFrameDurationAndKeepsBurstHeadroom() {
        var budget = SpicePlayback.Budget(mode: .sunshine)
        XCTAssertTrue(budget.reserve(3_840, rate: 48_000))
        XCTAssertTrue(budget.ready)
        for _ in 0..<20 { XCTAssertTrue(budget.reserve(240, rate: 48_000)) }
        XCTAssertFalse(budget.reserve(4_800, rate: 48_000))
        XCTAssertEqual(budget.frames, 8_640)
    }

    func testShortBlocksCannotDeadlockAndSpiceStillStartsImmediately() {
        var budget = SpicePlayback.Budget(mode: .sunshine)
        for _ in 0..<32 { XCTAssertTrue(budget.reserve(1, rate: 48_000)) }
        XCTAssertTrue(budget.ready)
        XCTAssertFalse(budget.reserve(1, rate: 48_000))
        var spice = SpicePlayback.Budget()
        XCTAssertTrue(spice.reserve(1, rate: 48_000))
        XCTAssertTrue(spice.ready)
    }

    // Two synthetic red 160x96 frames, libx264 / libx265 ultrafast zerolatency
    // with AUD and repeat-headers. Removed encoder strings (SEI) for brevity.
    private static let avc = (
        idr: Data(base64Encoded: "AAAAAQkQAAABZ0LAFNoKNsBEAAADAAQAAAMB4jxQqoAAAAFozjyAAAABZYiEBShGKAAKSMcAARwY4AAq5ScnJycnJycnJ111111111111111111111111111111111111111111111111114")!,
        delta: Data(base64Encoded: "AAAAAQkwAAABQZogFaB7")!
    )
    private static let hevc = (
        idr: Data(base64Encoded: "AAAAAUYBEAAAAUABDAH//wFgAAADAJAAAAMAAAMAPLoCQAAAAUIBAQFgAAADAJAAAAMAAAMAPKAUIGFlukpMLwFoCAAAAwAIAAADAeBAAAABRAHAcYMSAAABKAGsFNloeOke7fzBln//K7vQ/tJVwGjI23+DoN8GEAplu8/o05tXxuk5+A==")!,
        delta: Data(base64Encoded: "AAAAAUYBMAAAAQIB0Al4gK7bUPqsmkDlDQRWeCg=")!
    )

    func testMixedStartCodesPaddingAndMultiSlice() throws {
        let bytes = Data([0, 0, 0, 0, 1, 0x67, 7, 0, 0, 1, 0x68, 8,
                          0, 0, 0, 1, 0x65, 0x80, 0, 0, 3, 1, 0, 0, 1, 0x65, 2, 0, 0])
        let picture = try SunshineMediaPicture(bytes, hevc: false)
        XCTAssertTrue(picture.randomAccess)
        XCTAssertEqual(picture.parameters, [7: Data([0x67, 7]), 8: Data([0x68, 8])])
        XCTAssertEqual(picture.slices, Data([0, 0, 0, 6, 0x65, 0x80, 0, 0, 3, 1, 0, 0, 0, 2, 0x65, 2]))
    }

    func testMalformedInput() {
        for bytes: [UInt8] in [[], [0, 0, 1], [1, 0, 0, 1, 0x65, 0x80], [0, 0, 1, 0x65],
                               [0, 0, 1, 0, 0, 1, 0x65, 1], [0, 0, 1, 0xE5, 3],
                               [0, 0, 1, 0x65, 3, 0, 0, 1, 0x41, 4]] {
            XCTAssertThrowsError(try SunshineMediaPicture(Data(bytes), hevc: false))
        }
        XCTAssertThrowsError(try SunshineMediaPicture(Data([0, 0, 1, 40, 0, 0x80]), hevc: true))
    }

    func testH264DecodesAndRecoversAfterEviction() throws { try verifyPictures(hevc: false) }
    func testHEVCDecodesAndRecoversAfterEviction() throws { try verifyPictures(hevc: true) }

    private func verifyPictures(hevc: Bool) throws {
        let decoder = SunshineMediaDecoder(hevc: hevc)
        let (idr, delta) = hevc ? Self.hevc : Self.avc
        let now = ContinuousClock.now
        func verifyRed(_ result: SunshineMediaDecoder.Result) throws {
            guard case .frame(let image) = result else { return XCTFail("Expected a decoded pixel buffer") }
            XCTAssertEqual(CVPixelBufferGetWidth(image), 160)
            XCTAssertEqual(CVPixelBufferGetHeight(image), 96)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(image), kCVPixelFormatType_32BGRA)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(image, .readOnly), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let pixel = try XCTUnwrap(CVPixelBufferGetBaseAddress(image)).assumingMemoryBound(to: UInt8.self)
            XCTAssertLessThan(pixel[0], 15)
            XCTAssertLessThan(pixel[1], 15)
            XCTAssertGreaterThan(pixel[2], 240)
        }
        guard case .requestIDR = decoder.decode(delta, ptsUs: 0, keyframe: true, now: now) else {
            return XCTFail("An incorrect sync hint cannot create a missing reference")
        }
        try verifyRed(decoder.decode(idr, ptsUs: 16_667, keyframe: false, now: now))
        try verifyRed(decoder.decode(delta, ptsUs: 33_334, keyframe: false, now: now))
        guard case .requestIDR = decoder.decode(delta, ptsUs: 66_668, keyframe: false, discontinuity: true, now: now),
              case .waiting = decoder.decode(delta, ptsUs: 83_335, keyframe: false, now: now),
              case .requestIDR = decoder.decode(delta, ptsUs: 333_340, keyframe: false, now: now + .milliseconds(300))
        else { return XCTFail("Request a new reference and rate-limit retries") }
        let picture = try SunshineMediaPicture(idr, hevc: hevc)
        let headerlessIDR = Data([0, 0, 1]) + picture.slices.dropFirst(4)
        try verifyRed(decoder.decode(headerlessIDR, ptsUs: 350_007, keyframe: true))
    }

    func testSlowConsumerDropsBacklogAndRequestsReference() throws {
        let blocked = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let requested = DispatchSemaphore(value: 0), recovered = DispatchSemaphore(value: 0)
        let frames = OSAllocatedUnfairLock(initialState: 0)
        let media = SunshineMedia(hevc: false, requestIDR: { requested.signal() }, onFrame: { _, generation in
            let first = frames.withLock { $0 += 1; return $0 == 1 }
            if first {
                XCTAssertEqual(generation, 0)
                blocked.signal()
                _ = resume.wait(timeout: .now() + 5)
            } else {
                XCTAssertEqual(generation, 1)
                recovered.signal()
            }
        })
        defer { media.stop() }
        media.video(data: Self.avc.idr, ptsUs: 0, keyframe: true)
        XCTAssertEqual(blocked.wait(timeout: .now() + 3), .success)
        for index in 1...64 {
            media.video(data: Self.avc.delta, ptsUs: UInt64(index * 16_667), keyframe: false)
        }
        resume.signal()
        XCTAssertEqual(requested.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(frames.withLock { $0 }, 1)
        let idr = try SunshineMediaPicture(Self.avc.idr, hevc: false)
        let headerlessIDR = Data([0, 0, 1]) + idr.slices.dropFirst(4)
        media.video(data: headerlessIDR, ptsUs: 1_100_000, keyframe: true, generation: 1)
        XCTAssertEqual(recovered.wait(timeout: .now() + 3), .success)
        media.stop()
        media.video(data: Self.avc.idr, ptsUs: 1_116_667, keyframe: true)
        XCTAssertEqual(recovered.wait(timeout: .now() + 0.05), .timedOut)
    }

    func testByteBudgetBreaksReferenceChainEvenDuringStartup() {
        var queue = SunshineMedia.VideoQueue()
        let packet = Data(count: 1_048_577)
        for pts in 0..<16 {
            _ = queue.enqueue(packet, ptsUs: UInt64(pts), keyframe: false, generation: 1)
        }
        let newest = queue.next()
        XCTAssertEqual(newest?.ptsUs, 15)
        XCTAssertEqual(newest?.discontinuity, true)
        XCTAssertNil(queue.next())
    }

    func testFailureCallbackAndConcurrentStop() {
        let failed = DispatchSemaphore(value: 0)
        let media = SunshineMedia(hevc: false, requestIDR: {}, onFrame: { _, _ in
            XCTFail("Malformed data cannot produce a video frame")
        }, onFailure: { failed.signal() })
        for pts in 0..<3 {
            media.video(data: Data(), ptsUs: UInt64(pts), keyframe: true)
        }
        XCTAssertEqual(failed.wait(timeout: .now() + 2), .success)
        DispatchQueue.concurrentPerform(iterations: 32) { index in
            media.stop()
            media.video(data: Data(), ptsUs: UInt64(index), keyframe: true)
            media.audio(pcm: Data(count: 4))
        }
        XCTAssertEqual(failed.wait(timeout: .now() + 0.05), .timedOut)
    }

    func testColdStartBoundAndGenerationChange() {
        var queue = SunshineMedia.VideoQueue()
        for pts in 0..<16 {
            XCTAssertEqual(queue.enqueue(Self.avc.delta, ptsUs: UInt64(pts), keyframe: false, generation: 4), pts == 0)
        }
        XCTAssertFalse(queue.shouldPresent())
        for pts in 0..<14 {
            let frame = queue.next()
            XCTAssertEqual(frame?.ptsUs, UInt64(pts))
            XCTAssertEqual(frame?.discontinuity, false)
        }
        XCTAssertTrue(queue.shouldPresent())
        XCTAssertFalse(queue.enqueue(Self.avc.idr, ptsUs: 20, keyframe: true, generation: 5))
        let new = queue.next()
        XCTAssertEqual(new?.generation, 5)
        XCTAssertEqual(new?.discontinuity, true)
        XCTAssertNil(queue.next())
        for pts in 21...24 {
            _ = queue.enqueue(Self.avc.delta, ptsUs: UInt64(pts), keyframe: false, generation: 5)
        }
        XCTAssertEqual(queue.next()?.discontinuity, true)
        XCTAssertNil(queue.next())
        queue.stop()
        XCTAssertFalse(queue.enqueue(Self.avc.idr, ptsUs: 30, keyframe: true, generation: 6))
        XCTAssertNil(queue.next())
    }

    func testRepeatedUndecodableKeyframesTerminate() {
        let decoder = SunshineMediaDecoder(hevc: false)
        let now = ContinuousClock.now
        guard case .requestIDR = decoder.decode(Data(), ptsUs: 0, keyframe: true, now: now),
              case .waiting = decoder.decode(Data(), ptsUs: 1, keyframe: true, now: now),
              case .failed = decoder.decode(Data(), ptsUs: 2, keyframe: true, now: now)
        else { return XCTFail("Repeated bad keyframes must not leave the session hanging") }
    }
}
