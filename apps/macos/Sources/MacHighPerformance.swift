import SwiftUI
import ScrctlGuiCanvas
import ScrctlGuiUI
import ScrctlGuiClient
import CoreVideo
import ScrctlGuiCore

extension HighPerformanceTarget {
    @MainActor
    init?(profile: ConnectionProfile, store: ConnectionStore, observeOnly: Bool = false, saved: Bool = true) {
        guard profile.isValid, profile.usesMacHighPerformance else { return nil }
        let revision = store.hpTunnelRevision(profile.tunnelID)
        guard profile.tunnelID == nil || revision != nil else { return nil }
        self.init(user: profile.username, host: profile.host, size: (profile.macDisplaySize ?? .fit).rawValue,
                  id: profile.id, profileID: saved ? profile.id : nil, tunnelID: profile.tunnelID,
                  tunnelRevision: revision, controlOnConnect: !observeOnly && !profile.controls.startInObserveMode,
                  shareClipboard: profile.controls.hpSharedClipboard == true,
                  keepAwake: profile.controls.keepScreenAwake, fitWindow: profile.followsHPWindow, bandwidth: profile.hpBandwidth)
    }

    @MainActor
    func checkedProfile(_ store: ConnectionStore) -> ConnectionProfile? {
        if let profileID {
            guard let current = store.connection(id: profileID)?.normalized(), current.usesMacHighPerformance,
                  current.isValid, current.host == host, current.username == user, current.tunnelID == tunnelID,
                  store.hpTunnelRevision(tunnelID) == tunnelRevision else { return nil }
            return current
        }
        var temporary = ConnectionProfile(id: id, name: host, host: host, protocolKind: .macHighPerformance,
                                          username: user)
        temporary.tunnelID = tunnelID
        temporary.hpFitWindow = fitWindow
        temporary.macDisplaySize = MacDisplaySize(rawValue: size)
        return temporary.normalized()
    }

    static var supported: Bool {
        #if arch(arm64)
        true
        #else
        false
        #endif
    }
}

/// The decoder owns the buffer until it yields it. The canvas only reads it.
private struct DecodedPicture: @unchecked Sendable {
    let pixel: CVPixelBuffer
    let stream: UInt64
}
private typealias VideoSequence = HPVideoSequence<DecodedPicture>

@MainActor
@Observable
private final class HighPerformancePlayer: DesktopNativeCanvasSession, HPTextTarget, HPPictureTarget {
    func refreshPicture() -> Bool {
        session?.submit(record: Data([10, 0, 0, 0, 0, 0, 0, 0])) == true
    }

    var localIME = false {
        didSet { surface?.localIME = localIME }
    }

    func hpReportedKbps() async -> UInt16? { session?.reportedKbps() }

    func trafficBytes() async -> (UInt64, UInt64)? {
        guard let totals = session?.trafficTotals() else { return nil }
        return (totals.received, totals.sent)
    }

    func pasteCommit(_ text: String) -> Bool {
        guard localIME, foregroundControl, surface?.idle == true, let record = HPTextRecord.encode(text) else { return false }
        return session?.submit(record: record) == true
    }

    private let target: HighPerformanceTarget
    private let store: ConnectionStore
    @ObservationIgnored private var renderer: RemoteCanvasRenderer!
    private var shareOnControl = false
    @ObservationIgnored private var synchronize: (@MainActor (Bool, Bool) -> Void)?
    private let output: AsyncStream<RemoteSessionEvent>.Continuation
    nonisolated let events: AsyncStream<RemoteSessionEvent>

    init(target: HighPerformanceTarget, store: ConnectionStore) {
        self.target = target
        self.store = store
        let stream = AsyncStream.makeStream(of: RemoteSessionEvent.self)
        events = stream.stream
        output = stream.continuation
    }
    var running = false
    var visible = false
    private var streamReady = false
    private var displayed = false
    var failure = false {
        didSet {
            guard failure else { return }
            let message: String
            if interrupted {
                message = String(localized: "Video did not recover. Reconnect to continue.")
            } else if displayed {
                message = String(localized: "Mac screen sharing ended before the video stream could continue.")
            } else if streamReady {
                message = String(localized: "Connected to the Mac, but no complete HEVC frame was displayed.")
            } else {
                message = String(localized: "Could not start Mac screen sharing. Check the address, account and Screen Sharing settings.")
            }
            output.yield(.state(.disconnected(reason: message)))
            output.finish()
        }
    }
    var interrupted = false
    private let transfers = UniFfiRemoteSession()
    private var serviceTask: Task<Void, Never>?

    func uploadFiles(_ urls: [URL]) async {
        guard foregroundControl else { return }
        await transfers.uploadFiles(urls)
    }

    func download(remotePath: String) async {
        await transfers.download(remotePath: remotePath)
    }

    func beginDragOut() async -> [ScrctlGuiUI.RemoteFile] {
        await transfers.beginDragOut()
    }

    func download(remotePath: String, toDirectory directory: URL) async throws -> URL {
        try await transfers.download(remotePath: remotePath, toDirectory: directory)
    }

    private var session: HpSession?
    var canControl = false
    var controlling = false {
        didSet {
            if visible {
                synchronize?(!controlling, sharing)
                Task { [transfers, controlling] in await transfers.observeHPServices(!controlling) }
            }
        }
    }
    private(set) var controlSuspended = false

    @ObservationIgnored private weak var surface: HPInputSurface.Surface?

    private var clipboard = HPClipboard()
    private var clipboardTask: Task<Void, Never>?
    var sharing: Bool { clipboard.enabled }

    private var foregroundControl: Bool {
        visible && controlling && !interrupted && surface?.window?.isKeyWindow == true && NSApp.isActive
    }

    func resign(_ window: NSWindow?) {
        guard window != nil, window === surface?.window || window === pausedWindow else { return }
        setSharing(false)
        cancelContinuity(.inactive)
    }

    func setSharing(_ enabled: Bool) {
        guard enabled != sharing else { return }
        defer { synchronize?(!controlling, sharing) }
        clipboardTask?.cancel()
        clipboardTask = nil
        if !enabled {
            write(clipboard.disable())
            return
        }
        guard foregroundControl else { return }
        // Never offer the pre-existing pasteboard automatically.
        write(clipboard.enable(at: NSPasteboard.general.changeCount))
        guard sharing else { return }
        clipboardTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                guard let self, self.sharing else { return }
                self.sendPasteboard()
            }
        }
    }

    func sendPasteboard(explicit: Bool = false) {
        guard sharing, foregroundControl else { return }
        let board = NSPasteboard.general
        let count = board.changeCount
        guard clipboard.changed(to: count) || explicit else { return }
        let excluded = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                        "org.nspasteboard.AutoGeneratedType"]
        guard let types = board.types, !types.contains(where: { excluded.contains($0.rawValue) }),
              let text = board.string(forType: .string), let record = clipboard.textRecord(text, explicit: explicit),
              board.changeCount == count, foregroundControl else { return }
        write(record)
    }

    func requestPasteboard() {
        guard foregroundControl, let record = clipboard.requestRecord() else { return }
        write(record)
    }

    private func receiveClipboard(_ token: UInt32, _ text: String?) {
        guard clipboard.accepts(token), foregroundControl else { return }
        guard let text else { sendPasteboard(); return }
        let board = NSPasteboard.general
        // A pending local copy wins over a racing remote change.
        guard board.changeCount == clipboard.changeCount else { sendPasteboard(); return }
        board.clearContents()
        board.setString(text, forType: .string)
        _ = clipboard.changed(to: board.changeCount)
    }

    func attach(_ view: HPInputSurface.Surface) {
        surface = view
        view.acceptsEvent = { [weak self] event in
            guard let self else { return false }
            return self.requestedMode == nil && self.controlling && !self.interrupted && event.timestamp >= self.recoveredAfter
        }
    }

    @ObservationIgnored private weak var pausedWindow: NSWindow?
    private var pause: HPControlPause?
    private var pauseTimer: Task<Void, Never>?
    private var waitingForPresentation = false
    private var recoveredAfter: TimeInterval = 0
    private let trace = ProcessInfo.processInfo.environment["SCRCTL_HP_RECOVERY_TRACE"] == "1"

    private var inputIdle: Bool {
        NSEvent.pressedMouseButtons == 0 &&
            NSEvent.modifierFlags.intersection([.shift, .option, .control, .command]).isEmpty
    }

    private func clearPause() {
        pauseTimer?.cancel()
        pauseTimer = nil
        pause = nil
        pausedWindow = nil
    }

    private func clearPresentation() {
        waitingForPresentation = false
        renderer.afterNextPresentation(nil)
    }

    enum PauseExit: String {
        case repeated, noSurface, inactive, busy, timeout, stopped
    }

    func cancelContinuity(_ reason: PauseExit) {
        guard controlling && interrupted else { return }
        if trace {
            FileHandle.standardError.write(Data("HP control manual=\(reason.rawValue)\n".utf8))
        }
        controlling = false
        controlSuspended = true
        clearPause()
    }

    private func interruptControl(start: UInt64?, consecutive: Bool) {
        setSharing(false)
        guard running else { return }
        let alreadyPaused = pause != nil
        clearPause()
        clearPresentation()
        interrupted = true
        guard controlling else { return }
        let window = surface?.window
        let now = DispatchTime.now().uptimeNanoseconds
        let single = consecutive && !alreadyPaused
        let idle = surface?.idle == true && inputIdle
        let focused = window?.isKeyWindow == true && NSApp.isActive
        let eligible = HPControlPause(start: start, consecutive: single, idle: idle, focused: focused, now: now)
        // Always release, even for a one-frame outage. Never queue input.
        write(HPInputRecord.release)
        guard running else { return }
        guard let eligible else {
            if !single { cancelContinuity(.repeated) }
            else if window == nil { cancelContinuity(.noSurface) }
            else if !focused { cancelContinuity(.inactive) }
            else if !idle { cancelContinuity(.busy) }
            else { cancelContinuity(.timeout) }
            return
        }
        pausedWindow = window
        pause = eligible
        pauseTimer = Task { [weak self] in
            let left = eligible.remaining(at: DispatchTime.now().uptimeNanoseconds)
            do { try await Task.sleep(nanoseconds: left) } catch { return }
            guard !Task.isCancelled else { return }
            self?.cancelContinuity(.timeout)
        }
    }

    private func didPresentRecovery() {
        guard running, waitingForPresentation, interrupted else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if let pause {
            if pause.remaining(at: now) == 0 {
                cancelContinuity(.timeout)
            } else if pausedWindow?.isKeyWindow != true || !NSApp.isActive {
                cancelContinuity(.inactive)
            } else if !inputIdle {
                cancelContinuity(.busy)
            } else {
                recoveredAfter = ProcessInfo.processInfo.systemUptime
                if trace {
                    let ms = (now &- pause.started) / 1_000_000
                    FileHandle.standardError.write(Data("HP control presented_ms=\(ms)\n".utf8))
                }
            }
        }
        clearPause()
        clearPresentation()
        interrupted = false
    }

    func toggleControl() {
        if controlling && interrupted { cancelContinuity(.stopped); return }
        guard canControl, visible, !interrupted else { return }
        if controlling {
            setSharing(false)
            send(HPInputRecord.release)
        }
        controlling = canControl && !controlling
        controlSuspended = false
    }

    func send(_ record: Data) {
        guard controlling, !interrupted else { return }
        write(record)
    }

    private func write(_ record: Data) {
        guard let session else { return }
        // Never skip a key/button release when the input queue is full.
        if !session.submit(record: record) { stop(); failure = true }
    }
    private var consumer: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    private var windowFit: MacDisplaySize?
    private var requestedMode: MacDisplaySize?
    private var lastRequested: MacDisplaySize?
    private var queuedMode: MacDisplaySize?
    private var resizeTask: Task<Void, Never>?
    private var resizeTimeout: Task<Void, Never>?

    func canvasResized(_ size: CGSize) {
        guard let windowFit, size.width > 0, size.height > 0 else { return }
        let factor = CGFloat(windowFit.scale)
        queuedMode = windowFit.resolved(pixels: CGSize(width: size.width * factor, height: size.height * factor))
        scheduleResize()
    }

    private func scheduleResize() {
        resizeTask?.cancel()
        resizeTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            guard let self, visible, requestedMode == nil, let next = queuedMode else { return }
            if interrupted || !inputIdle || surface?.idle == false {
                scheduleResize()
                return
            }
            queuedMode = nil
            let (w,h) = next.pixels
            guard next != lastRequested else { return }
            lastRequested = next
            guard w != geometry.width || h != geometry.height else { return }
            requestedMode = next
            write(HPInputRecord.release)
            write(Data([9,0,UInt8(w >> 8),UInt8(truncatingIfNeeded: w),
                        UInt8(h >> 8),UInt8(truncatingIfNeeded: h),0,0]))
            resizeTimeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(18)) } catch { return }
                guard let self, requestedMode != nil else { return }
                stop()
                failure = true
            }
        }
    }

    private var geometry = HPInputGeometry("720p")

    func start(_ target: HighPerformanceTarget, password: String, route: NetworkRoute?) {
        guard let choice = MacDisplaySize(rawValue: target.size) else { failure = true; return }
        let screen = NSApp.keyWindow?.screen ?? NSScreen.main
        let pixels = screen.map { $0.convertRectToBacking($0.visibleFrame).size } ?? CGSize(width: 1920, height: 1080)
        let dynamic = target.fitWindow == true
        windowFit = dynamic ? MacDisplaySize.fit.withScale(choice.scale) : nil
        let mode = (windowFit ?? choice).resolved(pixels: pixels)
        lastRequested = mode
        geometry = HPInputGeometry(width: mode.pixels.width, height: mode.pixels.height)
        guard !running, HighPerformanceTarget.supported, ConnectionProfile.validMacHost(target.host),
              ConnectionProfile.validMacAccount(target.user), HPLaunchRequests.validPassword(password),
              (target.tunnelID == nil) == (route == nil),
              let active = try? HpSession.openVia(host: target.host, size: mode.request(dynamic: dynamic),
                                               username: target.user, password: password, route: route)
        else { failure = true; return }
        active.setBandwidthPreference(value: target.bandwidth ?? 0)
        session = active
        canControl = true
        failure = false
        interrupted = false
        controlSuspended = false
        running = true
        let (frames, continuation) = AsyncStream<VideoSequence.Update>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let feedback: @Sendable (Data) -> Void = { [weak self, weak active] request in
            Task { @MainActor in
                guard let self, let active, self.session === active else { return }
                self.write(request)
            }
        }
        let receive: @Sendable (UInt32, String?) -> Void = { [weak self, weak active] token, text in
            Task { @MainActor in
                guard let self, let active, self.session === active else { return }
                self.receiveClipboard(token, text)
            }
        }
        let onReady: @Sendable () -> Void = { [weak self, weak active] in
            Task { @MainActor in
                guard let self, let active, self.session === active else { return }
                self.streamReady = true
            }
        }
        DispatchQueue(label: "org.scrctl.hp.decode", qos: .userInitiated).async {
            defer { continuation.finish() }
            var sequence = VideoSequence()
            consumeHPVideo(active, size: mode, feedback: feedback, onReady: onReady, clipboard: receive) { pixel, stream in
                guard let update = pixel.map({ sequence.publish(DecodedPicture(pixel: $0, stream: stream)) }) ?? sequence.interrupt()
                else { return true }
                if case .terminated = continuation.yield(update) { return false }
                return true
            }
        }
        consumer = Task { [weak self] in
            var displayedStream: UInt64?
            var current = mode
            var lastEpoch: UInt64 = 0
            for await picture in frames {
                guard !Task.isCancelled, let self else { return }
                if picture.epoch != lastEpoch {
                    interruptControl(start: picture.interruptedAt, consecutive: picture.epoch == (lastEpoch &+ 1))
                    lastEpoch = picture.epoch
                    guard !Task.isCancelled else { return }
                    // Even a static server may send nothing after damage.
                    // Keep a bounded recovery window without timing out a
                    // healthy, idle desktop.
                    timer?.cancel()
                    timer = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(5)) } catch { return }
                        guard self?.interrupted == true else { return }
                        self?.stop()
                        self?.failure = true
                    }
                }
                guard let frame = picture.frame else { continue }
                let cw = CVPixelBufferGetWidth(frame.pixel), ch = CVPixelBufferGetHeight(frame.pixel)
                let expected = requestedMode ?? current
                let (w,h) = expected.receivedSize(width: cw, height: ch)
                let changed = w != geometry.width || h != geometry.height
                if requestedMode != nil && displayedStream == frame.stream { continue }
                if displayedStream != frame.stream || changed {
                    guard reportHPDesktop(active, width: w, height: h) else { stop(); failure = true; return }
                    displayedStream = frame.stream
                }
                if renderer.updateFullFrame(pixelBuffer: frame.pixel, visibleWidth: w, visibleHeight: h) {
                    if requestedMode != nil {
                        resizeTimeout?.cancel()
                        requestedMode = nil
                        current = expected
                        if queuedMode != nil { scheduleResize() }
                    }
                    if changed {
                        geometry = HPInputGeometry(width: w, height: h)
                        surface?.geometry = geometry
                        if visible { output.yield(.framebufferSize(width: w, height: h)) }
                    }
                    if !visible || interrupted {
                        timer?.cancel()
                        if !visible {
                            guard target.checkedProfile(store) != nil else { stop(); failure = true; return }
                            visible = true
                            displayed = true
                            if let native = active.takeServices() {
                                await transfers.attachHPServices(native, observing: !controlling)
                                guard self.session === active, !Task.isCancelled else { return }
                                serviceTask = Task { [output, transfers] in
                                    for await event in transfers.events {
                                        if Task.isCancelled { return }
                                        switch event {
                                        case .transferProgress, .transferFinished, .downloadProgress, .downloadComplete, .failure:
                                            output.yield(event)
                                        default: break
                                        }
                                    }
                                }
                                output.yield(.serverFeatures(appleRemote: true, fileUpload: native.supportsFileUpload(),
                                                             fileDownload: native.supportsFileDownload()))
                            }
                            output.yield(.framebufferSize(width: geometry.width, height: geometry.height))
                            output.yield(.state(.connected))
                        }
                        if interrupted, !waitingForPresentation {
                            waitingForPresentation = true
                            renderer.afterNextPresentation { [weak self] in self?.didPresentRecovery() }
                        }
                    }
                }
            }
            guard !Task.isCancelled else { return }
            self?.stop()
            self?.failure = true
        }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(40)) } catch { return }
            guard self?.visible == false else { return }
            self?.stop()
            self?.failure = true
        }
    }

    func stop() {
        resizeTask?.cancel()
        resizeTimeout?.cancel()
        requestedMode = nil
        queuedMode = nil
        windowFit = nil
        clipboardTask?.cancel()
        clipboardTask = nil
        _ = clipboard.disable()
        clearPause()
        clearPresentation()
        recoveredAfter = 0
        consumer?.cancel()
        timer?.cancel()
        session?.disconnect()
        serviceTask?.cancel()
        serviceTask = nil
        Task { [transfers] in await transfers.detachHPServices() }
        session = nil
        canControl = false
        controlling = false
        controlSuspended = false
        consumer = nil
        timer = nil
        running = false
        visible = false
    }
}

@MainActor
struct MacPerformanceService: NativeCanvasSessionService {
    let target: HighPerformanceTarget
    let store: ConnectionStore
    var canRemember: Bool { target.profileID != nil }
    var tunnelRevision: UUID? { target.tunnelRevision }
    func makeSession() -> any ScrctlGuiUI.RemoteSessionProtocol {
        HighPerformancePlayer(target: target, store: store)
    }
}

extension HighPerformancePlayer {
    func bind(_ renderer: RemoteCanvasRenderer, synchronize: @escaping @MainActor (Bool, Bool) -> Void) {
        self.renderer = renderer
        self.synchronize = synchronize
    }

    func connect(profile: ConnectionProfile, password: String?, macSessionChoice: MacSessionChoice?) async throws {
        guard macSessionChoice == nil, profile.usesMacHighPerformance, profile.id == target.id,
              profile.username == target.user, profile.host == target.host,
              profile.tunnelID == target.tunnelID, let current = target.checkedProfile(store) else {
            throw RemoteSessionFailure(kind: .invalidInput, reason: String(localized: "Check the Mac account, private IPv4 address and selected tunnel."))
        }
        guard let password, HPLaunchRequests.validPassword(password) else {
            throw RemoteSessionFailure(kind: .missingPassword, reason: "")
        }
        let config = try store.hpTunnel(for: current, revision: target.tunnelRevision)
        let route = try await config?.openRoute()
        try Task.checkCancellation()
        guard target.checkedProfile(store) != nil,
              store.hpTunnelRevision(target.tunnelID) == target.tunnelRevision else {
            throw RemoteSessionFailure(kind: .tunnel, reason: "")
        }
        controlling = !profile.controls.startInObserveMode
        shareOnControl = controlling && target.shareClipboard
        start(target, password: password, route: route)
    }

    func disconnect() async {
        synchronize = nil
        stop()
        output.finish()
    }

    // The shared canvas owns scaling and the toolbar. Native input preserves physical
    // key-up events and the interruption barrier even while a menu is open.
    func inputOverlay(imageRect: CGRect) -> AnyView {
        AnyView(Group {
            if interrupted {
                Text("Waiting for a complete picture. Control is off.")
                    .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            } else if visible && controlling {
                HPInputSurface(geometry: geometry, send: send, onCreate: { [weak self] view in
                    self?.attach(view)
                    view.localIME = self?.localIME == true
                    var scroll = GestureMotion()
                    view.scrollGain = { delta, time, began in
                        scroll.gain(for: delta, at: time, began: began)
                    }
                    view.commit = { [weak self] text in
                        if self?.pasteCommit(text) != true { NSSound.beep() }
                    }
                    Task { @MainActor [weak self, weak view] in
                        await Task.yield()
                        guard let self, let view, surface === view, visible, shareOnControl else { return }
                        shareOnControl = false
                        setSharing(true)
                    }
                })
                .frame(width: imageRect.width, height: imageRect.height)
                .position(x: imageRect.midX, y: imageRect.midY)
            } else if controlSuspended {
                Text("Video recovered · Enable Control to resume")
                    .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { [weak self] note in
            self?.resign(note.object as? NSWindow)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { [weak self] _ in
            self?.stop()
        })
    }

    func setObserveMode(_ observing: Bool) async {
        if controlling == observing { toggleControl() }
        synchronize?(!controlling, sharing)
    }

    func sendPointer(_ event: PointerEvent) async {
        guard foregroundControl, !event.isRelative, event.x.isFinite, event.y.isFinite else { return }
        let x = UInt16(min(max(0, event.x), 1) * Double(geometry.width - 1))
        let y = UInt16(min(max(0, event.y), 1) * Double(geometry.height - 1))
        let mask: UInt8 = switch event.action {
        case .move, .up: 0
        case .down: event.button == .right ? 4 : (event.button == .middle ? 2 : 1)
        }
        send(HPInputRecord.pointer((x, y), mask: mask))
    }

    // Commands exposed by RemoteCommandMenu for macOS. Physical typing comes
    // from HPInputSurface, including modifier releases and key repeat.
    func sendModifier(_ modifier: RemoteModifiers, down: Bool) async {
        guard foregroundControl else { return }
        if let record = MobileHPInput.modifier(modifier, down: down) { send(record) }
    }

    func sendKey(_ event: RemoteKeyEvent) async {
        guard foregroundControl else { return }
        for record in MobileHPInput.key(event) { send(record) }
    }

    func sendClipboard(_ text: String, automatic: Bool) async throws {
        if !automatic { sendPasteboard(explicit: true) }
    }
    func setClipboardSharing(_ enabled: Bool) async throws { setSharing(enabled) }
    func requestClipboard() async throws -> Bool {
        guard foregroundControl && sharing else { return false }
        requestPasteboard()
        return true
    }
    func selectDisplay(_ id: Int?) async throws {}
}
