import CoreVideo
import Foundation
import ScrctlGuiCanvas
import ScrctlGuiCore
import ScrctlGuiUI

@MainActor
public struct SunshineService: RemoteSessionService {
    let profile: ConnectionProfile
    let store: ConnectionStore
    var makeHost: @Sendable (String) throws -> any GsHostProtocol = { try GsHost(address: $0) }
    var open: @Sendable (GsConfig) throws -> GsSession = { try GsSession.open(config: $0) }

    public init(profile: ConnectionProfile, store: ConnectionStore) {
        self.profile = profile
        self.store = store
    }

    public func makeSession() -> any ScrctlGuiUI.RemoteSessionProtocol {
        SunshineRemoteSession(service: self)
    }

    func validate(_ requested: ConnectionProfile) throws -> SunshineEndpoint {
        guard requested.usesSunshine, requested.isValid, profile.id == requested.id,
              !profile.hasTunnel, profile.isValid, let endpoint = profile.sunshineEndpoint,
              requested.sunshineEndpoint == endpoint,
              let current = store.connection(id: profile.id), current.isValid,
              current.sunshineEndpoint == endpoint, current.sunshineStream == profile.sunshineStream,
              requested.sunshineStream == profile.sunshineStream else {
            throw RemoteSessionFailure(kind: .unknown, reason: String(localized: "This connection has changed. Open it again."))
        }
        return endpoint
    }
}

@MainActor
final class SunshineRemoteSession: SunshineSession, SunshineDesktopInput {
    let browser = SunshineBrowser()
    var resumeTarget: SunshineResumeTarget?
    private let service: SunshineService
    private let output: AsyncStream<RemoteSessionEvent>.Continuation
    nonisolated let events: AsyncStream<RemoteSessionEvent>
    private weak var renderer: RemoteCanvasRenderer?
    private var operation: Task<Void, Never>?
    private var host: (any GsHostProtocol)?
    private var listedIdentity: Data?
    private var active: GsSession?
    private var pictures: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var input = SunshineInput()
    private var gamepadSlots: Set<UInt8> = []
    private var absolute = true
    private var observing = true
    private var closed = false
    private var ready = false
    private var gate = SunshinePictureGate()
    private var awaitingPresentation: UInt64?

    init(service: SunshineService) {
        self.service = service
        let stream = AsyncStream.makeStream(of: RemoteSessionEvent.self)
        events = stream.stream
        output = stream.continuation
    }

    func bind(_ renderer: RemoteCanvasRenderer, synchronize: @escaping @MainActor (Bool, Bool) -> Void) {
        self.renderer = renderer
    }

    func connect(profile: ConnectionProfile, password: String?, macSessionChoice: MacSessionChoice?) async throws {
        try Task.checkCancellation()
        _ = try service.validate(profile)
        observing = profile.controls.startInObserveMode
        perform(.refresh)
    }

    func perform(_ action: SunshineAction) {
        guard !closed, operation == nil, active == nil else { return }
        let selected: SunshineCatalog?
        switch (browser.phase, action) {
        case (.choose(let catalog), .open(let id, let resume)) where catalog.allows(id: id, resume: resume):
            selected = catalog
            browser.phase = .opening
        case (.unpaired, .pair), (.choose, .pair), (.failed(_, true), .pair),
             (.loading, .refresh), (.failed, .refresh), (.choose, .refresh):
            selected = nil
            browser.phase = .loading
        default: return
        }

        operation = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer {
                operation = nil
                host = nil
            }
            var paired = false
            do {
                let endpoint = try service.validate(service.profile)
                let identity = try service.store.sunshineIdentity(for: service.profile)
                paired = identity != nil
                if let selected, case .open(let id, let resume) = action {
                    guard let identity, identity == listedIdentity else {
                        throw RemoteSessionFailure(kind: .unknown, reason: String(localized: "This connection has changed. Open it again."))
                    }
                    try await openStream(appID: id, resume: resume, catalog: selected,
                                         endpoint: endpoint, identity: identity)
                    return
                }
                listedIdentity = nil
                if case .refresh = action, identity == nil {
                    resumeTarget = nil
                    browser.phase = .unpaired
                    return
                }
                let remote = try await onWorker { [service] in try service.makeHost(endpoint.address) }
                try validate(identity)
                host = remote
                let credential: Data
                if case .pair = action {
                    let pin = try await onWorker { try remote.newPin() }
                    try validate(identity)
                    browser.phase = .pairing(pin: pin)
                    credential = try await onWorker { try remote.pair(pin: pin) }
                    try validate(identity)
                    try service.store.saveSunshineIdentity(credential, replacing: identity, for: service.profile)
                    paired = true
                    browser.phase = .loading
                } else if let identity {
                    credential = identity
                } else {
                    return
                }
                let result = try await onWorker { try remote.catalog(identity: credential) }
                try validate(credential)
                let catalog = SunshineCatalog(
                    name: result.name, fingerprint: result.fingerprint, currentGame: result.currentGame,
                    hevc: result.hevc, apps: result.apps.map { .init(id: $0.id, title: $0.title) }
                )
                if case .refresh = action, let target = resumeTarget, target.matches(catalog, identity: credential) {
                    browser.phase = .opening
                    try await openStream(appID: target.appID, resume: true, catalog: catalog,
                                         endpoint: endpoint, identity: credential)
                } else {
                    resumeTarget = nil
                    listedIdentity = credential
                    browser.phase = .choose(catalog)
                }
            } catch {
                guard !closed, !Task.isCancelled else { return }
                listedIdentity = nil
                resumeTarget = nil
                browser.phase = .failed(message: SunshineFailure.describe(error), paired: paired)
            }
        }
    }

    private func openStream(appID: UInt32, resume: Bool, catalog: SunshineCatalog,
                            endpoint: SunshineEndpoint, identity: Data) async throws {
        let stream = service.profile.sunshineStream
        let config = GsConfig(
            address: endpoint.address, identity: identity, appId: appID, resume: resume,
            width: stream.width, height: stream.height, fps: stream.fps,
            bitrateKbps: stream.bitrateKbps, preferHevc: stream.preferHEVC && catalog.hevc,
            audio: stream.audio, viewOnly: observing
        )
        listedIdentity = nil
        resumeTarget = SunshineResumeTarget(appID: appID, fingerprint: catalog.fingerprint, identity: identity)
        let opened = try await onWorker { [service] in try service.open(config) }
        guard !closed, !Task.isCancelled else {
            opened.disconnect()
            return
        }
        do {
            try validate(identity)
        } catch {
            opened.disconnect()
            throw error
        }
        receive(opened)
    }

    private func validate(_ identity: Data?) throws {
        try Task.checkCancellation()
        _ = try service.validate(service.profile)
        guard !closed, try service.store.sunshineIdentity(for: service.profile) == identity else {
            throw RemoteSessionFailure(kind: .unknown, reason: String(localized: "This connection has changed. Open it again."))
        }
    }

    private func receive(_ opened: GsSession) {
        active = opened
        output.yield(.inputSuspended(true))
        let (frames, sink) = AsyncStream.makeStream(of: SunshinePicture.self, bufferingPolicy: .bufferingNewest(1))
        pictures = Task { [weak self] in
            for await picture in frames {
                guard let self, !Task.isCancelled, active === opened else { return }
                present(picture)
            }
        }
        waitForPicture(seconds: 45)
        let receiver = SunshineReceiver(session: opened, frames: sink, audio: service.profile.sunshineStream.audio)
        receiver.start { [weak self] update in
            guard let self, active === opened else { return }
            switch update {
            case .closed(let reason):
                finish(reason)
            case .paused(let paused, let generation):
                gate.pause(paused, generation: generation)
                if paused {
                    if let pending = awaitingPresentation, pending < generation {
                        awaitingPresentation = nil
                        renderer?.afterNextPresentation(nil)
                    }
                    releaseGamepads(opened)
                    input.release(session: opened)
                    output.yield(.inputSuspended(true))
                    if ready { waitForPicture(seconds: 12) }
                } else if gate.canControl {
                    deadline?.cancel()
                    output.yield(.inputSuspended(false))
                }
            }
        }
    }

    private func present(_ picture: SunshinePicture) {
        guard gate.accepts(generation: picture.generation) else { return }
        guard renderer?.updateFullFrame(pixelBuffer: picture.pixel, visibleWidth: picture.width,
                                       visibleHeight: picture.height) == true else {
            finish(String(localized: "Could not display the Sunshine video."))
            return
        }
        if input.width != picture.width || input.height != picture.height {
            input.width = picture.width
            input.height = picture.height
            output.yield(.framebufferSize(width: input.width, height: input.height))
        }
        if !ready {
            ready = true
            output.yield(.spiceMouseMode(absolute: absolute, canAbsolute: true, canRelative: true))
            output.yield(.state(.connected))
        }
        let generation = picture.generation
        guard gate.needsPresentation(generation), awaitingPresentation != generation else { return }
        awaitingPresentation = generation
        #if targetEnvironment(simulator)
        // Simulator drawables lack the presentation callback.
        didPresent(generation)
        #else
        renderer?.afterNextPresentation({ [weak self] in
            self?.didPresent(generation)
        }, onTimeout: { [weak self] in
            guard let self, awaitingPresentation == generation else { return }
            finish(String(localized: "Could not display the Sunshine video."))
        })
        #endif
    }

    private func didPresent(_ generation: UInt64) {
        guard !closed, awaitingPresentation == generation else { return }
        awaitingPresentation = nil
        gate.present(generation: generation)
        if gate.canControl {
            deadline?.cancel()
            output.yield(.inputSuspended(false))
        }
    }

    private func waitForPicture(seconds: Int) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, !gate.canControl else { return }
            #if os(macOS)
            // Once the current picture has reached Metal, the canvas owns
            // presentation retries, including while its window is covered.
            if gate.hasCurrentPicture(awaitingPresentation: awaitingPresentation) { return }
            #endif
            finish(String(localized: "Sunshine did not send a usable picture. Check the host’s video settings."))
        }
    }

    private func finish(_ reason: String? = nil) {
        guard !closed else { return }
        closed = true
        if awaitingPresentation != nil {
            awaitingPresentation = nil
            renderer?.afterNextPresentation(nil)
        }
        deadline?.cancel()
        operation?.cancel()
        host?.cancel()
        listedIdentity = nil
        pictures?.cancel()
        if let active {
            releaseGamepads(active)
            input.release(session: active)
            active.disconnect()
        }
        active = nil
        if let reason {
            output.yield(.state(.disconnected(reason: reason.isEmpty ? nil : reason)))
        }
        output.finish()
    }

    func cancelSetup() {
        if active == nil { finish() }
    }

    func disconnect() async {
        let opening = resumeTarget == nil ? nil : operation
        finish()
        // A synchronous launch may return a handle after cancellation. Let its
        // worker close that handle before a foreground /resume can start.
        await opening?.value
    }

    private var inputTarget: GsSession? {
        !closed && ready && gate.canControl && !observing ? active : nil
    }

    func setObserveMode(_ observing: Bool) async {
        self.observing = observing
        guard let active else { return }
        if observing {
            releaseGamepads(active)
            input.release(session: active)
        }
        active.setViewOnly(enabled: observing)
    }

    func sendGamepad(_ state: GsGamepad) {
        guard state.index < 4, let active else { return }
        if state.connected {
            guard inputTarget != nil else { return }
            gamepadSlots.insert(state.index)
        } else if gamepadSlots.remove(state.index) == nil {
            return
        }
        active.gamepad(state: state)
    }

    private func releaseGamepads(_ session: GsSession) {
        for index in gamepadSlots.sorted() {
            session.gamepad(state: GsGamepad(index: index, connected: false, buttons: 0, leftTrigger: 0,
                                             rightTrigger: 0, leftX: 0, leftY: 0, rightX: 0, rightY: 0))
        }
        gamepadSlots.removeAll()
    }

    func releaseDesktopInput() async {
        if let active { input.release(session: active) }
    }

    func requestSpiceMouseMode(absolute: Bool) async {
        guard let session = inputTarget, absolute != self.absolute else { return }
        input.release(session: session)
        self.absolute = absolute
        output.yield(.spiceMouseMode(absolute: absolute, canAbsolute: true, canRelative: true))
    }

    func sendSpiceRelative(mask: UInt8, dx: Int32, dy: Int32, wheel: Int32) async {
        guard !absolute, let session = inputTarget else { return }
        input.relative(mask: mask, dx: dx, dy: dy, wheel: wheel, session: session)
    }

    func sendPointer(_ event: ScrctlGuiUI.PointerEvent) async {
        guard absolute, let session = inputTarget else { return }
        input.pointer(event, session: session)
    }

    func sendScroll(at point: CGPoint, stepsX: Int32, stepsY: Int32) async {
        guard let session = inputTarget else { return }
        input.scroll(at: point, stepsX: stepsX, stepsY: stepsY, session: session, absolute: absolute)
    }

    func sendModifier(_ modifier: RemoteModifiers, down: Bool) async {
        guard let session = inputTarget else { return }
        input.modifier(modifier, down: down, session: session)
    }

    func sendKey(_ event: RemoteKeyEvent) async {
        guard let session = inputTarget else { return }
        input.key(event, session: session)
    }

    func sendPhysicalKey(_ virtualKey: UInt16, down: Bool) async {
        guard let session = inputTarget else { return }
        input.physicalKey(virtualKey, down: down, session: session)
    }

    func sendSideButton(_ button: UInt8, down: Bool) async {
        guard let session = inputTarget else { return }
        input.sideButton(button, down: down, session: session)
    }

    func sendClipboard(_ text: String, automatic: Bool) async throws { throw RemoteTransferError.unsupported }
    func setClipboardSharing(_ enabled: Bool) async throws { if enabled { throw RemoteTransferError.unsupported } }
    func requestClipboard() async throws -> Bool { false }
    func selectDisplay(_ id: Int?) async throws { throw RemoteTransferError.unsupported }
}

/// Host calls may wait for the user to enter a PIN. Keep them off both the
/// main actor and Swift's cooperative pool, so cancellation remains responsive.
private func onWorker<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(with: Result(catching: operation))
        }
    }
}
