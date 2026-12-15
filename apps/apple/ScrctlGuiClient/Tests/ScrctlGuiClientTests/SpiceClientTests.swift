import CoreGraphics
import ScrctlGuiUI
@testable import ScrctlGuiClient
import XCTest

final class SpiceClientTests: XCTestCase {
    func testFileCreatesOnlyAnEphemeralProfile() throws {
        let file = "[virt-viewer]\ntype=spice\nhost=desktop.invalid\ntls-port=6301\npassword=sample-secret\n"
        let request = try SpiceFileRequest(contents: Data(file.utf8))
        XCTAssertTrue(request.profile.usesSpice)
        XCTAssertEqual(request.profile.host, "desktop.invalid")
        XCTAssertEqual(request.profile.connectionPort, 6301)
        XCTAssertFalse(request.profile.controls.sharedClipboard)
        XCTAssertNil(request.profile.controls.spiceSharedClipboard)
        XCTAssertTrue(UniFfiSessionService(viewer: request).usesTemporarySpiceFile)
        XCTAssertFalse(UniFfiSessionService().usesTemporarySpiceFile)
        let saved = try JSONEncoder().encode(request.profile)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("sample-secret"))
        XCTAssertThrowsError(try SpiceFileRequest(contents: Data(file.replacingOccurrences(of: "tls-port", with: "port").utf8)))
    }

    func testLocalDisplayClipsDamageAndMapsBothCoordinateDirections() throws {
        let region = try XCTUnwrap(SpiceDisplayRegion(
            .init(id: 2, x: 1024, y: 80, width: 800, height: 600, flags: 0),
            surfaceWidth: 1824, surfaceHeight: 768
        ))
        XCTAssertEqual(region.point(.zero).0, 1024)
        XCTAssertEqual(region.point(.zero).1, 80)
        XCTAssertEqual(region.point(CGPoint(x: 1, y: 1)).0, 1823)
        XCTAssertEqual(region.point(CGPoint(x: 1, y: 1)).1, 679)
        XCTAssertEqual(region.cursor(x: 1424, y: 380), CGPoint(x: 0.5, y: 0.5))
        XCTAssertNil(region.cursor(x: 1023, y: 80))
        XCTAssertNil(region.clip(.init(x: 0, y: 0, width: 1024, height: 768)))
        let patch = try XCTUnwrap(region.clip(.init(x: 1010, y: 90, width: 90, height: 620)))
        XCTAssertEqual(patch.source.x, 1024)
        XCTAssertEqual(patch.target.x, 0)
        XCTAssertEqual(patch.target.y, 10)
        XCTAssertEqual(patch.target.width, 76)
        XCTAssertEqual(patch.target.height, 590)
    }

    func testInvalidDisplayCannotEscapePrimarySurface() {
        XCTAssertNil(SpiceDisplayRegion(.init(id: 1, x: 65000, y: 0, width: 900, height: 200, flags: 0),
                                        surfaceWidth: 65535, surfaceHeight: 768))
        XCTAssertNil(SpiceDisplayRegion(.init(id: 1, x: 0, y: 0, width: 0, height: 200, flags: 0),
                                        surfaceWidth: 1024, surfaceHeight: 768))
    }

    func testSpiceTunnelIsRejectedBeforeTransportSetup() async {
        let profile = ConnectionProfile(name: "spice", host: "desktop.invalid", protocolKind: .spice,
                                        ssh: SSHProfile(enabled: true, username: "example"))
        do {
            try await UniFfiRemoteSession().connect(profile: profile, password: nil, macSessionChoice: nil)
            XCTFail("A configured tunnel must not be bypassed")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("SPICE"))
        }
    }
}
