import CoreGraphics
import CryptoKit
import Foundation
@testable import ScrctlGuiCanvas
import XCTest

final class FramePresentationMeterTests: XCTestCase {
    func testFramebufferWaitsForAllReadersAndPatchBlitsOnTheSameTexture() {
        let access = FramebufferGPUAccess()
        XCTAssertTrue(access.isIdle)
        let finishHost = access.begin()
        let finishMirror = access.begin()
        let finishPatch = access.begin()
        finishMirror()
        XCTAssertFalse(access.isIdle)
        finishPatch()
        XCTAssertFalse(access.isIdle)

        let replacement = FramebufferGPUAccess()
        XCTAssertTrue(replacement.isIdle)
        let finishNewDraw = replacement.begin()
        finishHost()
        XCTAssertTrue(access.isIdle)
        XCTAssertFalse(replacement.isIdle)
        finishNewDraw()
        XCTAssertTrue(replacement.isIdle)
    }

    private let bounds = CGRect(x: 0, y: 0, width: 4, height: 4)

    @MainActor
    func testOutOfOrderCallbacksArePairedAndCountedInSubmissionOrder() throws {
        let meter = FramePresentationMeter()
        meter.sequence = 1
        let first = try XCTUnwrap(meter.beginSample(revision: 1, bounds: bounds))
        meter.sequence = 3
        let second = try XCTUnwrap(meter.beginSample(revision: 3, bounds: bounds))
        meter.finishPresentation(second.token, at: 3)
        meter.finishHash(second.token, fingerprint: fingerprint(3))
        XCTAssertNil(meter.count)
        meter.finishHash(first.token, fingerprint: fingerprint(1))
        meter.finishPresentation(first.token, at: 1)
        XCTAssertEqual(meter.count, 2)
        XCTAssertEqual(meter.replaced, 1)

        let repeated = try XCTUnwrap(meter.beginSample(revision: 3, bounds: bounds))
        XCTAssertFalse(repeated.needsHash)
        meter.finishPresentation(repeated.token, at: 4)
        XCTAssertEqual(meter.count, 2)
    }

    @MainActor
    func testHashPressureLeavesReplacementObservationsIntact() throws {
        let meter = FramePresentationMeter()
        var pending: [FramePresentationMeter.SampleToken] = []
        for sequence in UInt64(1)...4 {
            meter.sequence = sequence
            pending.append(try XCTUnwrap(meter.beginSample(revision: sequence, bounds: bounds)).token)
        }
        meter.sequence = 5
        let missedHash = try XCTUnwrap(meter.beginSample(revision: 5, bounds: bounds))
        XCTAssertFalse(missedHash.needsHash)
        meter.finishPresentation(missedHash.token, at: 5)
        for (index, token) in pending.enumerated() {
            meter.finishPresentation(token, at: Double(index + 1))
            meter.finishHash(token, fingerprint: fingerprint(UInt8(index)))
        }
        XCTAssertEqual(meter.replaced, 0)
        XCTAssertNil(meter.count)
    }

    @MainActor
    func testResetRejectsOldCallbacksAndAbandonedDrawDoesNotBlockLaterPresentation() throws {
        let meter = FramePresentationMeter()
        meter.sequence = 7
        let stale = try XCTUnwrap(meter.beginSample(revision: 7, bounds: bounds))
        meter.resetFrame()
        meter.finishHash(stale.token, fingerprint: fingerprint(7))
        meter.finishPresentation(stale.token, at: 7)
        XCTAssertNil(meter.count)

        meter.sequence = 1
        let first = try XCTUnwrap(meter.beginSample(revision: 1, bounds: bounds))
        meter.finishHash(first.token, fingerprint: fingerprint(1))
        meter.finishPresentation(first.token, at: 1)
        meter.sequence = 2
        let discarded = try XCTUnwrap(meter.beginSample(revision: 2, bounds: bounds))
        meter.sequence = 3
        let third = try XCTUnwrap(meter.beginSample(revision: 3, bounds: bounds))
        meter.finishHash(third.token, fingerprint: fingerprint(3))
        meter.finishPresentation(third.token, at: 3)
        XCTAssertEqual(meter.count, 1)
        meter.expire(discarded.token)
        XCTAssertEqual(meter.count, 2)
        XCTAssertEqual(meter.replaced, 1)
    }

    @MainActor
    func testIntervalsUseDistinctPresentationsAcrossWindowsAndIgnoreIdlePauses() throws {
        let meter = FramePresentationMeter()
        XCTAssertNil(meter.takeIntervals())
        try present(meter, value: 1, at: 1)
        try present(meter, value: 2, at: 1.1)
        try present(meter, value: 2, at: 1.19)
        let first = try XCTUnwrap(meter.takeIntervals())
        XCTAssertEqual(first.longCount, 0)
        XCTAssertEqual(first.maximumMilliseconds, 100)

        // The identical redraw at 1.19 did not restart the interval.
        try present(meter, value: 3, at: 1.25)
        let second = try XCTUnwrap(meter.takeIntervals())
        XCTAssertEqual(second.longCount, 1)
        XCTAssertEqual(second.maximumMilliseconds, 150)

        try present(meter, value: 4, at: 1.75)
        try present(meter, value: 5, at: 1.9)
        try present(meter, value: 6, at: 2.401)
        let third = try XCTUnwrap(meter.takeIntervals())
        XCTAssertEqual(third.longCount, 2)
        XCTAssertEqual(third.maximumMilliseconds, 500)
        let idle = try XCTUnwrap(meter.takeIntervals())
        XCTAssertEqual(idle.longCount, 0)
        XCTAssertNil(idle.maximumMilliseconds)
        meter.resetFrame()
        try present(meter, value: 7, at: 2.6)
        XCTAssertNil(meter.takeIntervals()?.maximumMilliseconds)
    }

    @MainActor
    func testIntervalsRequirePresentationAndAnUnbrokenFingerprintHistory() throws {
        let meter = FramePresentationMeter()
        try present(meter, value: 1, at: 1)
        let dropped = try XCTUnwrap(meter.beginSample(revision: 2, bounds: bounds))
        meter.finishHash(dropped.token, fingerprint: fingerprint(2))
        meter.expire(dropped.token)
        try present(meter, value: 3, at: 1.2)
        XCTAssertEqual(meter.takeIntervals()?.maximumMilliseconds, 200)

        let unknown = try XCTUnwrap(meter.beginSample(revision: 4, bounds: bounds))
        meter.finishPresentation(unknown.token, at: 1.25)
        meter.finishHash(unknown.token, fingerprint: nil)
        try present(meter, value: 5, at: 1.4)
        XCTAssertNil(meter.takeIntervals())
    }

    @MainActor
    private func present(_ meter: FramePresentationMeter, value: UInt8, at time: TimeInterval) throws {
        let sample = try XCTUnwrap(meter.beginSample(revision: UInt64(value), bounds: bounds))
        if sample.needsHash { meter.finishHash(sample.token, fingerprint: fingerprint(value)) }
        meter.finishPresentation(sample.token, at: time)
    }

    private func fingerprint(_ value: UInt8) -> FramePresentationMeter.Fingerprint {
        .init(width: 4, height: 4, digest: SHA256.hash(data: Data([value])))
    }
}
