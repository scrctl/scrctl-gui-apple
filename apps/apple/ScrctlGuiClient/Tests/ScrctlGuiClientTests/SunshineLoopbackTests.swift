import CoreGraphics
import Foundation
import XCTest
import ScrctlGuiCore
@testable import ScrctlGuiClient
@testable import ScrctlGuiUI

/// Only the lab's PIN is fixed. Pairing, mutual TLS and catalog lookup use the generated client.
private final class SunshineLabHost: GsHost, @unchecked Sendable {
    override func newPin() throws -> String { "1234" }
}

@MainActor
final class SunshineLoopbackTests: XCTestCase {
    private enum LabFailure: Error {
        case unexpectedEndpoint
        case unexpectedCatalog
        case session(String)
        case timeout(String)
    }

    /// Requires a fresh tools/sunshine-lab host with ENet, its test chart and PIN 1234.
    func testPairLaunchReadBackAndResume() async throws {
        guard let value = ProcessInfo.processInfo.environment["SCRCTL_SUNSHINE_LAB_PORT"],
              let port = Int(value), String(port) == value, (1029...65514).contains(port) else {
            throw XCTSkip("Set SCRCTL_SUNSHINE_LAB_PORT to a fresh loopback lab's HTTP port (1029...65514).")
        }
        let address = "127.0.0.1:\(port)"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ConnectionStore(fileURL: folder.appendingPathComponent("library.json"), seedDemoData: false)
        var credential: Data?
        var writes = 0
        store.sunshineSecrets = SunshineSecrets(
            read: { _ in credential },
            write: { _, value in
                credential = value
                writes += 1
            },
            remove: { _ in credential = nil }
        )
        var profile = ConnectionProfile(name: "Lab", host: "127.0.0.1", port: port,
                                        protocolKind: .sunshine, platform: .windows).normalized()
        profile.controls.keepScreenAwake = false
        profile.controls.startInObserveMode = true
        profile.sunshineStream.lowBandwidth = true
        profile.sunshineStream.preferHEVC = true
        store.add(profile)
        var service = SunshineService(profile: profile, store: store)
        service.makeHost = { requested in
            guard requested == address else { throw LabFailure.unexpectedEndpoint }
            return try SunshineLabHost(address: address)
        }
        service.open = { config in
            guard config.address == address else { throw LabFailure.unexpectedEndpoint }
            return try GsSession.open(config: config)
        }

        var fingerprint: String?
        for resume in [false, true] {
            let model = SessionViewModel(profile: profile, service: service, connectionStore: store)
            model.recoveryTiming.enabled = true
            model.start()
            defer { model.stop() }
            if !resume {
                try await waitFor("pairing prompt", model: model) {
                    if case .unpaired = model.sunshineBrowser?.phase { true } else { false }
                }
                model.performSunshineAction(.pair)
            }
            try await waitFor("application catalog", model: model) {
                if case .choose = model.sunshineBrowser?.phase { true } else { false }
            }
            guard case .choose(let catalog) = model.sunshineBrowser?.phase,
                  catalog.name == "Scrctl lab", catalog.apps.count == 1,
                  let app = catalog.apps.first, app.id == 1, app.title == "Test Pattern",
                  catalog.currentGame == (resume ? app.id : 0) else { throw LabFailure.unexpectedCatalog }
            XCTAssertFalse(catalog.hevc)
            XCTAssertFalse(catalog.fingerprint.isEmpty)
            if let fingerprint { XCTAssertEqual(catalog.fingerprint, fingerprint) }
            fingerprint = catalog.fingerprint
            XCTAssertEqual(writes, 1)
            XCTAssertFalse(credential?.isEmpty ?? true)
            model.performSunshineAction(.open(id: app.id, resume: resume))
            try await checkChart(model)
            if resume {
                // Reuse this scene and let its iOS lifecycle recover the running app.
                // No PIN, refresh or application selection is supplied on the third stream.
                let released = { [weak browser = model.sunshineBrowser] in browser == nil }
                model.handleScenePhase(.background)
                try await waitFor("background teardown", model: model, until: released)
                model.handleScenePhase(.inactive)
                XCTAssertFalse(model.state.isTerminal)
                XCTAssertNil(model.sunshineBrowser)
                model.handleScenePhase(.active)
                try await checkChart(model)
                XCTAssertTrue(model.isObserving)
                XCTAssertEqual(writes, 1)
            }

            let tornDown = { [weak browser = model.sunshineBrowser] in browser == nil }
            model.disconnect()
            XCTAssertTrue(model.state.isTerminal)
            try await waitFor("session teardown", model: model, until: tornDown)
        }
    }

    private func checkChart(_ model: SessionViewModel) async throws {
        try await waitFor("first decoded frame", model: model) { model.state.isConnected }
        XCTAssertEqual(model.frameSize, CGSize(width: 1280, height: 720))
        var colors = Set<Background>()
        try await waitFor("navy and green frames with a white center", model: model) {
            if let image = model.renderer.snapshot(), let color = self.background(image) { colors.insert(color) }
            return colors == [.navy, .green]
        }
    }

    private func waitFor(_ step: String, model: SessionViewModel, until satisfied: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !satisfied() {
            if case .failed(let message, _) = model.sunshineBrowser?.phase { throw LabFailure.session(message) }
            if let message = model.failureMessage { throw LabFailure.session(message) }
            guard ContinuousClock.now < deadline else { throw LabFailure.timeout(step) }
            try await Task.sleep(for: .milliseconds(60))
        }
    }

    private enum Background { case navy, green }

    /// Sample the canvas texture after VideoToolbox decode and upload. No window or input required.
    private func background(_ image: CGImage) -> Background? {
        guard image.width == 1280, image.height == 720,
              let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let data = context.data else { return nil }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        let center = 4 * 32 + 4 * 4
        guard pixels[center] > 220, pixels[center + 1] > 220, pixels[center + 2] > 220,
              pixels[0] < 50 else { return nil }
        if pixels[1] < 50, pixels[2] > 80 { return .navy }
        if pixels[1] > 80, pixels[2] < 50 { return .green }
        return nil
    }
}
