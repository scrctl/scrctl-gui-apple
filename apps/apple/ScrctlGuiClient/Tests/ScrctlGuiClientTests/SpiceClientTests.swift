import AVFAudio
import CoreGraphics
import ScrctlGuiCore
import ScrctlGuiUI
@testable import ScrctlGuiClient
import XCTest

final class SpiceClientTests: XCTestCase {
    func testProxmoxRetriesRejectedHandshakeOnceWithoutReplayingPassword() async throws {
        let issuer = ConsoleFixture()
        let transport = UniFfiRemoteSession()
        _ = try await transport.connectProxmox(password: "first", openConsole: { await issuer.issue($0) }) { file in
            if file === issuer.first { throw SessionFailure.Session(kind: .authenticationFailed, reason: "expired") }
            return RemoteSession(noHandle: .init())
        }
        let credentials = await issuer.credentials
        XCTAssertEqual(credentials, ["first", nil])
    }

    func testProxmoxOnlyRetriesAuthenticationAndStopsAfterSecondRejection() async throws {
        for kind in [SessionFailureKind.authenticationFailed, .network, .invalidInput, .`protocol`, .closed] {
            let issuer = ConsoleFixture()
            do {
                _ = try await UniFfiRemoteSession().connectProxmox(
                    password: nil, openConsole: { await issuer.issue($0) }
                ) { _ in throw SessionFailure.Session(kind: kind, reason: "failure") }
                XCTFail("Handshake should have failed")
            } catch SessionFailure.Session(let actual, _) {
                XCTAssertNotEqual(kind, .authenticationFailed)
                XCTAssertEqual(actual, kind)
            } catch {
                XCTAssertEqual(kind, .authenticationFailed)
                XCTAssertFalse(error is RemoteSessionFailure)
            }
            let count = await issuer.credentials.count
            XCTAssertEqual(count, kind == .authenticationFailed ? 2 : 1)
        }
    }

    func testProxmoxRefreshSurfacesExpiredLoginAndStopsOnDisconnect() async throws {
        for disconnect in [false, true] {
            let transport = UniFfiRemoteSession()
            let issuer = ConsoleFixture()
            do {
                _ = try await transport.connectProxmox(password: "first", openConsole: { credential in
                    let file = await issuer.issue(credential)
                    if credential == nil { throw RemoteSessionFailure(kind: .authenticationFailed, reason: "login") }
                    return file
                }) { _ in
                    if disconnect { await transport.disconnect() }
                    throw SessionFailure.Session(kind: .authenticationFailed, reason: "expired")
                }
                XCTFail("Unexpected connection")
            } catch is CancellationError {
                XCTAssertTrue(disconnect)
            } catch let error as RemoteSessionFailure {
                XCTAssertFalse(disconnect)
                XCTAssertEqual(error.kind, .authenticationFailed)
            }
            let count = await issuer.credentials.count
            XCTAssertEqual(count, disconnect ? 1 : 2)
        }
    }

    func testSpicePCMIsLittleEndianInterleavedAndBounded() throws {
        let raw = Data([0, 128, 255, 127, 0, 0, 0, 64])
        let pcm = try XCTUnwrap(SpicePlayback.decode(raw, rate: 48_000, channels: 2))
        XCTAssertEqual(pcm.frameLength, 2)
        let channels = try XCTUnwrap(pcm.floatChannelData)
        XCTAssertEqual(channels[0][0], -1)
        XCTAssertEqual(channels[1][0], Float(32767) / 32768)
        XCTAssertEqual(channels[0][1], 0)
        XCTAssertEqual(channels[1][1], 0.5)
        XCTAssertNil(SpicePlayback.decode(Data([0]), rate: 48_000, channels: 1))
        XCTAssertNil(SpicePlayback.decode(raw, rate: 0, channels: 1))
        XCTAssertNil(SpicePlayback.decode(raw, rate: 48_000, channels: 0))
        XCTAssertNil(SpicePlayback.decode(Data(count: 4_002), rate: 8_000, channels: 1))
        var budget = SpicePlayback.Budget()
        XCTAssertTrue(budget.reserve(12_000, rate: 48_000))
        XCTAssertFalse(budget.reserve(1, rate: 48_000))
        budget.release(12_000)
        for _ in 0..<16 { XCTAssertTrue(budget.reserve(1, rate: 48_000)) }
        XCTAssertFalse(budget.reserve(1, rate: 48_000))
    }

    func testSpiceUploadSendsOnlyBasenameAndWaitsForGuest() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("文件.txt")
        let sink = UploadFixture()
        try Data(count: 65_537).write(to: file)
        try await SpiceUpload.send(file, id: 1, to: sink) { _ in }
        try Data().write(to: file)
        try await SpiceUpload.send(file, id: 2, to: sink) { _ in }
        do {
            try await SpiceUpload.send(file, id: 3, to: sink) { _ in }
            XCTFail("Unconfirmed transfer reported success")
        } catch {}
        let link = folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        for invalid in [link, folder] {
            do {
                try await SpiceUpload.send(invalid, id: 4, to: sink) { _ in }
                XCTFail("Expected a regular file")
            } catch {}
        }
        let calls = await sink.calls
        XCTAssertEqual(calls, ["1 文件.txt 65537", "1 chunk 65536", "1 chunk 1", "1 finish",
                               "2 文件.txt 0", "2 finish", "3 文件.txt 0", "3 finish", "3 cancel"])
    }

    func testViewerFileOpenedByURLOrPickerRequiresLocalBoundedVV() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("pve-spice (1).VV")
        let data = Data("[virt-viewer]\ntype=spice\nhost=vm.invalid\ntls-port=6301\npassword=sample\n".utf8)
        try data.write(to: file)
        let request = try SpiceFileRequest.read(file)
        XCTAssertEqual(request.profile.host, "vm.invalid")
        XCTAssertFalse(request.profile.controls.autoReconnect)
        XCTAssertNotEqual(request.id, try SpiceFileRequest.read(file).id)
        XCTAssertThrowsError(try SpiceFileRequest.read(URL(string: "https://vm.invalid/test.vv")!))
        let link = directory.appendingPathComponent("link.vv")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try SpiceFileRequest.read(link))
        let text = directory.appendingPathComponent("config.txt")
        try data.write(to: text)
        XCTAssertThrowsError(try SpiceFileRequest.read(text))
        try (data + Data(repeating: 0x20, count: 256 * 1024)).write(to: file)
        XCTAssertThrowsError(try SpiceFileRequest.read(file))
    }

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

    func testLegacyInlineTunnelCannotBypassSpiceRouting() async {
        let profile = ConnectionProfile(name: "spice", host: "desktop.invalid", protocolKind: .spice,
                                        ssh: SSHProfile(enabled: true, username: "example"))
        do {
            try await UniFfiRemoteSession().connect(profile: profile, password: nil, macSessionChoice: nil)
            XCTFail("A configured tunnel must not be bypassed")
        } catch {
            XCTAssertEqual(error.localizedDescription,
                           NSLocalizedString("Choose a shared tunnel for SPICE in the connection editor.", comment: ""))
        }
    }
}

private actor UploadFixture: SpiceUploadSink {
    private(set) var calls: [String] = []
    func startSpiceUpload(id: UInt32, name: String, size: UInt64) {
        calls.append("\(id) \(name) \(size)")
    }
    func writeSpiceUpload(id: UInt32, chunk: Data) {
        calls.append("\(id) chunk \(chunk.count)")
    }
    func finishSpiceUpload(id: UInt32) throws {
        calls.append("\(id) finish")
        if id == 3 { throw CocoaError(.fileWriteUnknown) }
    }
    func cancelSpiceUpload(id: UInt32) {
        calls.append("\(id) cancel")
    }
}

private actor ConsoleFixture {
    nonisolated let first = SpiceViewerFile(noHandle: .init())
    private(set) var credentials: [String?] = []

    func issue(_ password: String?) -> SpiceViewerFile {
        credentials.append(password)
        return credentials.count == 1 ? first : SpiceViewerFile(noHandle: .init())
    }
}
