import GameController
import struct ScrctlGuiCore.GsGamepad

@MainActor
protocol SunshineGamepadSurface: AnyObject {
    var gamepadModel: SessionViewModel? { get }
    var hasGamepadFocus: Bool { get }
}

/// Discard input queued by a previous window or before a pause. Unplug events
/// still drain through the same serial input queue, before observe or close.
@MainActor
final class SunshineGamepadLease {
    var active = true

    func deliver(_ state: GsGamepad, to session: any RemoteSessionProtocol) {
        guard active || !state.connected else { return }
        (session as? any SunshineSession)?.sendGamepad(state)
    }
}

extension SessionViewModel {
    var acceptsGamepads: Bool {
        profile.usesSunshine && acceptsInput && frameSize != nil &&
            !showingDisconnectRequest && typingPreview == nil
    }
}

/// GameController has one handler per physical profile, shared by every scene.
/// Only a real focus transition may transfer the controller to another window.
@MainActor
final class SunshineGamepadRouter: NSObject {
    static let shared = SunshineGamepadRouter()
    private weak var surface: (any SunshineGamepadSurface)?
    private weak var model: SessionViewModel?
    private let controllers: () -> [GCController]
    private let notifications: NotificationCenter
    private var profiles: [ObjectIdentifier: (pad: GCExtendedGamepad, token: UUID)] = [:]
    private var slots = SunshineGamepadSlots<ObjectIdentifier>()
    private var lease: SunshineGamepadLease?

    init(controllers: @escaping () -> [GCController] = GCController.controllers,
         notifications: NotificationCenter = .default) {
        self.controllers = controllers
        self.notifications = notifications
    }

    func focus(_ candidate: any SunshineGamepadSurface) {
        guard candidate.hasGamepadFocus else {
            blur(candidate)
            return
        }
        if surface !== candidate {
            if model !== candidate.gamepadModel { stop() }
            surface = candidate
        }
        if let model = candidate.gamepadModel { update(model) }
    }

    func blur(_ candidate: any SunshineGamepadSurface) {
        guard surface === candidate else { return }
        pause()
        surface = nil
    }

    func suspend(_ candidate: SessionViewModel) {
        if model === candidate { stop() }
    }

    func update(_ candidate: SessionViewModel) {
        if model === candidate {
            guard candidate.state.isConnected, !candidate.isObserving, !candidate.inputSuspended,
                  candidate.inputQueue != nil else {
                stop()
                return
            }
            guard surface?.hasGamepadFocus == true, candidate.acceptsGamepads else {
                pause()
                return
            }
            if lease?.active == false {
                lease = SunshineGamepadLease()
                enumerate()
            }
            return
        }
        guard let surface, surface.gamepadModel === candidate, surface.hasGamepadFocus,
              candidate.acceptsGamepads, candidate.inputQueue != nil else { return }
        stop()
        model = candidate
        lease = SunshineGamepadLease()
        for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            notifications.addObserver(self, selector: #selector(controllersChanged(_:)), name: name, object: nil)
        }
        enumerate()
    }

    // Keep the host slots alive. Only the neutral reports may outlive this focus period.
    private func pause() {
        guard let lease, lease.active else { return }
        clearHandlers()
        let release = SunshineGamepadLease()
        for state in slots.reset() { model?.inputQueue?.events.yield(.gamepad(state, release)) }
    }

    private func clearHandlers() {
        lease?.active = false
        for profile in profiles.values { profile.pad.valueChangedHandler = nil }
        profiles.removeAll()
    }

    private func stop() {
        guard let lease else { return }
        clearHandlers()
        notifications.removeObserver(self)
        for state in slots.disconnect() { model?.inputQueue?.events.yield(.gamepad(state, lease)) }
        self.lease = nil
        model = nil
    }

    @objc nonisolated private func controllersChanged(_ notification: Notification) {
        let removed = notification.name == .GCControllerDidDisconnect
            ? (notification.object as? GCController).map(ObjectIdentifier.init) : nil
        DispatchQueue.main.async { [weak self] in self?.enumerate(removing: removed) }
    }

    private func enumerate(removing removed: ObjectIdentifier? = nil) {
        guard let lease, let model else { return }
        guard lease.active, model.acceptsGamepads, surface?.hasGamepadFocus == true else {
            pause()
            // Hardware removal still matters in the background. Defer new pads until focus.
            if let removed {
                let kept = slots.devices.compactMap { $0 }.filter { $0 != removed }
                for state in slots.reconcile(kept) { model.inputQueue?.events.yield(.gamepad(state, lease)) }
            }
            return
        }
        let available = controllers().filter { $0.extendedGamepad != nil }
        // A fast unplug/replug may have completed before the notification reaches
        // this queue. Retire the old handler and require a new neutral sample.
        if let removed, let old = profiles.removeValue(forKey: removed) {
            old.pad.valueChangedHandler = nil
            let kept = slots.devices.compactMap { $0 }.filter { $0 != removed }
            for state in slots.reconcile(kept) { model.inputQueue?.events.yield(.gamepad(state, lease)) }
        }
        let events = slots.reconcile(available.map(ObjectIdentifier.init))
        for (id, profile) in profiles where !slots.devices.contains(id) {
            profile.pad.valueChangedHandler = nil
            profiles.removeValue(forKey: id)
        }
        for state in events { model.inputQueue?.events.yield(.gamepad(state, lease)) }
        for controller in available {
            let id = ObjectIdentifier(controller)
            guard profiles[id] == nil, let slot = slots.devices.firstIndex(of: id),
                  let pad = controller.extendedGamepad else { continue }
            let token = UUID()
            profiles[id] = (pad, token)
            let index = UInt8(slot)
            pad.valueChangedHandler = { [weak self, weak lease] pad, _ in
                // Sample before dispatch so a quick press/release produces two distinct reports.
                let state = SunshineGamepad.read(pad, index: index)
                DispatchQueue.main.async { [weak self, weak lease] in
                    guard let self, let lease, lease === self.lease, self.profiles[id]?.token == token else { return }
                    self.receive(state, from: id)
                }
            }
            receive(SunshineGamepad.read(pad, index: index), from: id)
        }
    }

    private func receive(_ sample: GsGamepad, from id: ObjectIdentifier) {
        guard let lease, let model else { return }
        guard lease.active, model.acceptsGamepads, surface?.hasGamepadFocus == true else {
            pause()
            return
        }
        if let state = slots.change(sample, from: id) { model.inputQueue?.events.yield(.gamepad(state, lease)) }
    }
}
