import Foundation
import ScrctlGuiClient
@testable import ScrctlGuiUI
import XCTest

final class KeyboardTypingTransportTests: XCTestCase {
    func testStandardRFBOrderedStrokesWithShiftAndNoClipboardMessage() async throws {
        let listener = try LoopbackListener()
        let peer = Task.detached {
            try listener.accept { peer in
                try peer.handshake()
                func key(_ symbol: UInt32, down: Bool) throws {
                    var expected = Data([4, down ? 1 : 0, 0, 0])
                    withUnsafeBytes(of: symbol.bigEndian) { expected.append(contentsOf: $0) }
                    XCTAssertEqual(try peer.read(8), expected)
                }
                for symbol: UInt32 in [0x61, 0x41, 0x21, 0xff0d, 0xff09, 0x01004e2d, 0x0101f642] {
                    let shift = symbol == 0x41 || symbol == 0x21
                    if shift { try key(0xffe1, down: true) }
                    try key(symbol, down: true)
                    try key(symbol, down: false)
                    if shift { try key(0xffe1, down: false) }
                }
                try key(0xff1b, down: true)
                try key(0xff1b, down: false)
                peer.expectEOF()
            }
        }
        let client = UniFfiRemoteSession()
        let profile = ConnectionProfile(name: "Loopback", host: "127.0.0.1", port: listener.port,
                                        controls: ControlPreferences(sharedClipboard: false))
        try await client.connect(profile: profile, password: "fixture", macSessionChoice: nil)
        let (result, signal) = AsyncStream<Bool>.makeStream()
        let batch = RemoteTypingBatch(
            plan: try KeyboardTypingPlan("aA!\r\n\t中🙂"),
            isCurrent: { true },
            finish: { success in signal.yield(success); signal.finish() }
        )
        await client.sendTyping(batch)
        await client.sendKey(RemoteKeyEvent(key: .escape))
        let timeout = Task {
            try await Task.sleep(for: .seconds(4))
            signal.yield(false)
            signal.finish()
        }
        for await success in result { XCTAssertTrue(success) }
        timeout.cancel()
        await client.disconnect()
        try await peer.value
    }
}
