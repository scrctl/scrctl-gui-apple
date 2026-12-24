import Foundation
import ScrctlGuiUI

public struct MobileHPInput {
    var width = 0
    var height = 0
    var buttons: UInt8 = 0

    mutating func pointer(_ event: PointerEvent, dx: Int32 = 0, dy: Int32 = 0) -> Data? {
        guard !event.isRelative, event.x.isFinite, event.y.isFinite,
              (1...3840).contains(width), (1...3840).contains(height), min(width, height) <= 2160 else { return nil }
        let mask = UInt8(1 << (event.button.rawValue - 1))
        switch event.action {
        case .down: buttons |= mask
        case .up: buttons &= ~mask
        case .move: break
        }
        let x = min(Int(max(0, min(event.x, 1)) * Double(width)), width - 1)
        let y = min(Int(max(0, min(event.y, 1)) * Double(height)), height - 1)
        func wheel(_ value: Int32) -> UInt8 { UInt8(bitPattern: Int8(max(-32, min(value, 32)))) }
        return Data([1, buttons, UInt8(x >> 8), UInt8(truncatingIfNeeded: x),
                     UInt8(y >> 8), UInt8(truncatingIfNeeded: y), wheel(dx), wheel(dy)])
    }

    private static let plain = Array("abcdefghijklmnopqrstuvwxyz0123456789 -=[]\\;',./`")
    private static let shifted = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ)!@#$%^&*( _+{}|:\"<>?~")
    private static let keys: [UInt8] = [
        0,11,8,2,14,3,5,4,34,38,40,37,46,45,31,35,12,15,1,17,32,9,13,7,16,6,
        29,18,19,20,21,23,22,26,28,25,49,27,24,33,30,42,41,39,43,47,44,50,
    ]

    static let flags: [(RemoteModifiers, UInt8)] = [(.control,59), (.option,58), (.shift,56), (.command,55)]

    public static func modifier(_ flag: RemoteModifiers, down: Bool) -> Data? {
        guard let code = flags.first(where: { $0.0 == flag })?.1 else { return nil }
        return Data([2, down ? 1 : 0, 0, code, 0, 0, 0, 0])
    }

    public static func key(_ event: RemoteKeyEvent, held: RemoteModifiers = []) -> [Data] {
        let modifiers = event.modifiers
        let code: UInt8
        switch event.key {
        case .text(let text):
            guard text.unicodeScalars.allSatisfy(\.isASCII) else { return [] }
            return text.flatMap { character -> [Data] in
                if character == "\n" || character == "\r" || character == "\r\n" { return chord(36, modifiers) }
                if character == "\t" { return chord(48, modifiers) }
                if let index = plain.firstIndex(of: character) { return chord(keys[index], modifiers) }
                if let index = shifted.firstIndex(of: character) { return chord(keys[index], modifiers.union(.shift).subtracting(held)) }
                return []
            }
        case .escape: code = 53
        case .tab: code = 48
        case .returnKey: code = 36
        case .backspace: code = 51
        case .deleteForward: code = 117
        case .insert: code = 114
        case .arrowLeft: code = 123
        case .arrowRight: code = 124
        case .arrowDown: code = 125
        case .arrowUp: code = 126
        case .home: code = 115
        case .end: code = 119
        case .pageUp: code = 116
        case .pageDown: code = 121
        case .function(let number):
            let codes: [UInt8] = [122,120,99,118,96,97,98,100,101,109,103,111]
            guard (1...codes.count).contains(number) else { return [] }
            code = codes[number - 1]
        }
        return chord(code, modifiers)
    }

    private static func chord(_ code: UInt8, _ mods: RemoteModifiers) -> [Data] {
        let held = flags.compactMap { mods.contains($0.0) ? $0.1 : nil } + [code]
        return held.map { Data([2,1,0,$0,0,0,0,0]) } + held.reversed().map { Data([2,0,0,$0,0,0,0,0]) }
    }
}
