import GameController
import struct ScrctlGuiCore.GsGamepad

/// XInput uses the same stick orientation as GameController, with positive Y pointing up.
enum SunshineGamepad {
    static func read(_ pad: GCExtendedGamepad, index: UInt8) -> GsGamepad {
        var buttons: UInt32 = 0
        if pad.dpad.up.isPressed { buttons |= 0x0001 }
        if pad.dpad.down.isPressed { buttons |= 0x0002 }
        if pad.dpad.left.isPressed { buttons |= 0x0004 }
        if pad.dpad.right.isPressed { buttons |= 0x0008 }
        if pad.buttonMenu.isPressed { buttons |= 0x0010 }
        if pad.buttonOptions?.isPressed == true { buttons |= 0x0020 }
        if pad.leftThumbstickButton?.isPressed == true { buttons |= 0x0040 }
        if pad.rightThumbstickButton?.isPressed == true { buttons |= 0x0080 }
        if pad.leftShoulder.isPressed { buttons |= 0x0100 }
        if pad.rightShoulder.isPressed { buttons |= 0x0200 }
        if pad.buttonA.isPressed { buttons |= 0x1000 }
        if pad.buttonB.isPressed { buttons |= 0x2000 }
        if pad.buttonX.isPressed { buttons |= 0x4000 }
        if pad.buttonY.isPressed { buttons |= 0x8000 }
        let left = stick(pad.leftThumbstick.xAxis.value, pad.leftThumbstick.yAxis.value)
        let right = stick(pad.rightThumbstick.xAxis.value, pad.rightThumbstick.yAxis.value)
        return GsGamepad(index: index, connected: true, buttons: buttons,
                         leftTrigger: trigger(pad.leftTrigger.value), rightTrigger: trigger(pad.rightTrigger.value),
                         leftX: left.x, leftY: left.y, rightX: right.x, rightY: right.y)
    }

    static func neutral(_ index: UInt8, connected: Bool) -> GsGamepad {
        GsGamepad(index: index, connected: connected, buttons: 0,
                  leftTrigger: 0, rightTrigger: 0, leftX: 0, leftY: 0, rightX: 0, rightY: 0)
    }

    static func stick(_ x: Float, _ y: Float) -> (x: Int16, y: Int16) {
        guard x.isFinite, y.isFinite else { return (0, 0) }
        let x = max(-1, min(1, x)), y = max(-1, min(1, y))
        let radius = min(1, (x * x + y * y).squareRoot())
        // A radial dead zone keeps the stick angle intact. Rescale the remaining travel.
        let deadZone: Float = 0.12
        guard radius > deadZone else { return (0, 0) }
        let scale = 32767 * (radius - deadZone) / ((1 - deadZone) * radius)
        return (Int16((x * scale).rounded()), Int16((y * scale).rounded()))
    }

    static func trigger(_ value: Float) -> UInt8 {
        guard value.isFinite, value > 0.02 else { return 0 }
        return UInt8((min(1, value) * 255).rounded())
    }
}

/// Assignment is independent of GCController.playerIndex and enumeration order.
/// Dropping one controller must not change any other player's slot.
struct SunshineGamepadSlots<ID: Hashable> {
    private(set) var devices = [ID?](repeating: nil, count: 4)
    private var previous = [GsGamepad?](repeating: nil, count: 4)

    private var connected = false

    mutating func disconnect() -> [GsGamepad] {
        guard connected else { return [] }
        connected = false
        return reset()
    }

    mutating func reset() -> [GsGamepad] {
        previous = Array(repeating: nil, count: devices.count)
        return devices.indices.compactMap { devices[$0] == nil ? nil : SunshineGamepad.neutral(UInt8($0), connected: connected) }
    }

    mutating func reconcile(_ available: [ID]) -> [GsGamepad] {
        var events: [GsGamepad] = []
        for i in devices.indices {
            guard let id = devices[i], !available.contains(id) else { continue }
            devices[i] = nil
            previous[i] = nil
            if connected { events.append(SunshineGamepad.neutral(UInt8(i), connected: false)) }
        }
        for id in available {
            guard !devices.contains(id), let i = devices.firstIndex(of: nil) else { continue }
            devices[i] = id
            if connected { events.append(SunshineGamepad.neutral(UInt8(i), connected: true)) }
        }
        if !connected {
            connected = true
            for i in devices.indices where devices[i] != nil {
                events.append(SunshineGamepad.neutral(UInt8(i), connected: true))
            }
        }
        return events
    }

    /// The first sample after attachment or a focus change must be at rest.
    /// A held button on one controller never blocks the other players.
    mutating func change(_ state: GsGamepad, from id: ID) -> GsGamepad? {
        let i = Int(state.index)
        guard connected, devices.indices.contains(i), devices[i] == id, state.connected else { return nil }
        guard let last = previous[i] else {
            if state == SunshineGamepad.neutral(state.index, connected: true) { previous[i] = state }
            return nil
        }
        guard last != state else { return nil }
        previous[i] = state
        return state
    }
}
