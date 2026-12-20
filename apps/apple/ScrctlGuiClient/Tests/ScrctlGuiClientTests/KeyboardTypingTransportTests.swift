import Foundation
@testable import ScrctlGuiClient
@testable import ScrctlGuiUI
import XCTest

final class KeyboardTypingTransportTests: XCTestCase {
    func testHPSpecialKeyRecords() {
        let editing: [(RemoteKey, UInt8)] = [
            (.tab, 48), (.escape, 53), (.backspace, 51), (.returnKey, 36),
            (.deleteForward, 117), (.insert, 114), (.home, 115), (.end, 119),
            (.pageUp, 116), (.pageDown, 121), (.arrowLeft, 123), (.arrowRight, 124),
            (.arrowUp, 126), (.arrowDown, 125),
        ]
        let functions: [UInt8] = [122,120,99,118,96,97,98,100,101,109,103,111]
        for (key, code) in editing + functions.enumerated().map({ (RemoteKey.function($0.offset + 1), $0.element) }) {
            XCTAssertEqual(MobileHPInput.key(.init(key: key)), [
                Data([2,1,0,code,0,0,0,0]), Data([2,0,0,code,0,0,0,0]),
            ])
        }
        XCTAssertTrue(MobileHPInput.key(.init(key: .function(13))).isEmpty)
    }

    func testHPCommitUsesUtf8LengthAndRejectsPartialText() {
        XCTAssertEqual(HPTextRecord.encode("A中🍎"), Data([6,0,0,0,0,0,0,8]) + Data("A中🍎".utf8))
        XCTAssertNil(HPTextRecord.encode(""))
        XCTAssertNil(HPTextRecord.encode("A\0B"))
        XCTAssertNil(HPTextRecord.encode(String(repeating: "中", count: 1363)))
    }

    func testMobileHPKeepsDragButtonsAndClampsToLastPixel() throws {
        var input = MobileHPInput(width: 3840, height: 2160)
        XCTAssertNil(input.pointer(.init(action: .down, x: .nan, y: 0)))
        XCTAssertEqual(input.buttons, 0)
        _ = input.pointer(.init(action: .down, button: .right, x: 0, y: 0))
        let drag = input.pointer(.init(action: .move, x: 1, y: 1), dx: -40, dy: 33)
        XCTAssertEqual(drag, Data([1,4,14,255,8,111,224,32]))
        _ = input.pointer(.init(action: .up, button: .right, x: 1, y: 1))
        XCTAssertEqual(input.buttons, 0)
    }

    func testHPMouseBetweenModifierEdges() {
        var input = MobileHPInput(width: 1920, height: 1080)
        for (flag, code): (RemoteModifiers, UInt8) in [(.control,59), (.shift,56), (.command,55), (.option,58)] {
            XCTAssertEqual(MobileHPInput.modifier(flag, down: true), Data([2,1,0,code,0,0,0,0]))
            XCTAssertEqual(input.pointer(.init(action: .down, x: 0, y: 0))?[1], 1)
            XCTAssertEqual(input.pointer(.init(action: .up, x: 0, y: 0))?[1], 0)
            XCTAssertEqual(MobileHPInput.modifier(flag, down: false), Data([2,0,0,code,0,0,0,0]))
        }
        XCTAssertEqual(MobileHPInput.key(.init(key: .text("A")), held: .shift).count, 2)
    }

    func testMobileHPKeyChordsAndUnsupportedCommits() {
        let chord = MobileHPInput.key(.init(key: .text("A"), modifiers: .command))
        XCTAssertEqual(chord.map { $0[3] }, [56,55,0,0,55,56])
        XCTAssertEqual(chord.map { $0[1] }, [1,1,1,0,0,0])
        XCTAssertTrue(MobileHPInput.key(.init(key: .text("a文"))).isEmpty)
        for scalar in 32...126 {
            XCTAssertFalse(MobileHPInput.key(.init(key: .text(String(UnicodeScalar(scalar)!)))).isEmpty)
        }
    }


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
                try key(0xffe3, down: true)
                XCTAssertEqual(try peer.read(6), Data([5, 1, 0, 0, 0, 0]))
                XCTAssertEqual(try peer.read(6), Data([5, 0, 0, 0, 0, 0]))
                try key(0xffe3, down: false)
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
        await client.sendModifier(.control, down: true)
        await client.sendPointer(.init(action: .down, x: 0, y: 0))
        await client.sendPointer(.init(action: .up, x: 0, y: 0))
        await client.sendModifier(.control, down: false)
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
