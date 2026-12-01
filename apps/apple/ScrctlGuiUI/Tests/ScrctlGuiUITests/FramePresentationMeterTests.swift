import CoreGraphics
import CryptoKit
import Foundation
@testable import ScrctlGuiCanvas
import XCTest

final class FramePresentationMeterTests: XCTestCase {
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

    private func fingerprint(_ value: UInt8) -> FramePresentationMeter.Fingerprint {
        .init(width: 4, height: 4, digest: SHA256.hash(data: Data([value])))
    }
}
