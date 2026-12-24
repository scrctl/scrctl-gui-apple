#if os(iOS)
import UIKit
#endif
import CoreVideo
import Foundation
import ScrctlGuiCanvas
import ScrctlGuiCore
import ScrctlGuiUI

/// A saved account is bound to the destination and the selected tunnel revision.
@MainActor
public struct MobileHPService: NativeCanvasSessionService {
    private let store: ConnectionStore
    private let target: ConnectionProfile
    public let tunnelRevision: UUID?
    public let canRemember: Bool

    public init(profile: ConnectionProfile, store: ConnectionStore) {
        self.store = store
        target = profile
        tunnelRevision = store.hpTunnelRevision(profile.tunnelID)
        canRemember = store.connection(id: profile.id) != nil
    }

    fileprivate func validate(_ profile: ConnectionProfile) throws {
        guard profile.usesMacHighPerformance, profile.isValid, profile.id == target.id,
              profile.host == target.host, profile.username == target.username,
              profile.macDisplaySize == target.macDisplaySize, profile.tunnelID == target.tunnelID,
              (tunnelRevision == nil) == (profile.tunnelID == nil),
              store.hpTunnelRevision(profile.tunnelID) == tunnelRevision else {
            throw RemoteSessionFailure(kind: .invalidInput, reason: String(localized: "Check the Mac account, private IPv4 address and selected tunnel."))
        }
        if canRemember {
            guard let saved = store.connection(id: profile.id), saved.usesMacHighPerformance,
                  saved.username == profile.username, saved.host == profile.host,
                  saved.tunnelID == profile.tunnelID else {
                throw RemoteSessionFailure(kind: .invalidInput, reason: String(localized: "This connection has changed. Open it again."))
            }
        }
    }

    fileprivate func route(_ profile: ConnectionProfile) async throws -> NetworkRoute? {
        try validate(profile)
        let tunnel = try store.hpTunnel(for: profile, revision: tunnelRevision)
        let result = try await tunnel?.openRoute()
        try Task.checkCancellation()
        try validate(profile)
        guard (profile.tunnelID == nil) == (result == nil) else {
            throw RemoteSessionFailure(kind: .tunnel, reason: "")
        }
        return result
    }

    public func makeSession() -> any ScrctlGuiUI.RemoteSessionProtocol {
        MobileHPSession(service: self)
    }
}

/// The decode queue relinquishes the immutable pixel buffer after yield.
/// A replaced loss notification still changes the next frame's generation.
private struct MobilePicture: @unchecked Sendable {
    let pixel: CVPixelBuffer?
    let generation: UInt64
}

@MainActor
private final class MobileHPSession: NativeCanvasSession, HPTextTarget, HPPictureTarget {
    func refreshPicture() -> Bool {
        guard let active = session, active.submit(record: Data([4, 0, 0, 0, 0, 0, 0, 0])) else { return false }
        guard ready, recoveryTask == nil, let choice = adaptiveChoice else { return true }
        // A PLI cannot restart a stopped capture source. Only renegotiate if
        // no complete picture arrived during the grace period.
        recoveryTask = Task { [weak self, weak active] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, let active, self.session === active else { return }
            self.recoveryTask = nil
            guard self.ready, self.pendingMode == nil, self.input.buttons == 0,
                  self.heldModifiers.isEmpty, self.canRecoverInForeground else { return }
            let target = choice.resolved(pixels: Self.displayPixels)
            let current = (self.input.width, self.input.height)
            // The first complete frame calls updateOrientation, restoring
            // the current device size even if it rotated during recovery.
            guard let next = HPStallMonitor.recoveryMode(target: target, current: current) else { return }
            self.requestMode(next)
        }
        return true
    }

    var localIME = false
    func trafficBytes() async -> (UInt64, UInt64)? {
        guard let totals = session?.trafficTotals() else { return nil }
        return (totals.received, totals.sent)
    }

    func pasteCommit(_ text: String) -> Bool {
        guard localIME, ready, !observing, input.buttons == 0, let record = HPTextRecord.encode(text) else { return false }
        return session?.submit(record: record) == true
    }

    private let service: MobileHPService
    private weak var renderer: RemoteCanvasRenderer?
    private var synchronize: (@MainActor (Bool, Bool) -> Void)?
    private let output: AsyncStream<RemoteSessionEvent>.Continuation
    nonisolated let events: AsyncStream<RemoteSessionEvent>
    private let transfers = UniFfiRemoteSession()
    private var serviceTask: Task<Void, Never>?

    func uploadFiles(_ urls: [URL]) async {
        guard ready && !observing else { return }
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

    private var stall = HPStallMonitor()
    private var adaptiveChoice: MacDisplaySize?
    private var recoveryTask: Task<Void, Never>?
    private var canRecoverInForeground: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .active
        #else
        false
        #endif
    }

    private func clearProbe() {
        recoveryTask?.cancel()
        recoveryTask = nil
        stall = HPStallMonitor()
    }

    private var orientationTask: Task<Void, Never>?
    private var pendingMode: MacDisplaySize?
    private static var displayPixels: CGSize {
        #if os(iOS)
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) {
            // UIKit window insets exclude our toolbar and the software keyboard.
            let size = scene.keyWindow.map { $0.bounds.inset(by: $0.safeAreaInsets).size }
                ?? scene.coordinateSpace.bounds.size
            let factor = scene.screen.scale
            return CGSize(width: size.width * factor, height: size.height * factor)
        }
        #endif
        return CGSize(width: 1920, height: 1080)
    }

    private var session: HpSession?
    private var consumer: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var observing = true
    private var ready = false
    private var negotiated = false
    private var input = MobileHPInput()

    init(service: MobileHPService) {
        self.service = service
        let stream = AsyncStream.makeStream(of: RemoteSessionEvent.self)
        events = stream.stream
        output = stream.continuation
    }

    func bind(_ renderer: RemoteCanvasRenderer, synchronize: @escaping @MainActor (Bool, Bool) -> Void) {
        self.renderer = renderer
        self.synchronize = synchronize
    }

    func connect(profile: ConnectionProfile, password: String?, macSessionChoice: MacSessionChoice?) async throws {
        try service.validate(profile)
        guard let password, ConnectionProfile.validHPPassword(password) else {
            throw RemoteSessionFailure(kind: .missingPassword, reason: "")
        }
        let route = try await service.route(profile)
        try Task.checkCancellation()
        let choice = profile.macDisplaySize ?? .hd
        let mode = choice.resolved(pixels: Self.displayPixels)
        let size = mode.request(dynamic: choice.fits)
        let active = try HpSession.openVia(host: profile.host, size: size, username: profile.username,
                                           password: password, route: route)
        session = active
        #if os(iOS)
        if choice.fits {
            adaptiveChoice = choice
            orientationTask = Task { [weak self, weak active] in
                for await _ in NotificationCenter.default.notifications(named: UIDevice.orientationDidChangeNotification).map({ _ in true }) {
                    do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                    guard let self, let active, self.session === active else { return }
                    self.updateOrientation(choice)
                }
            }
        }
        #endif
        observing = profile.controls.startInObserveMode
        let (pictures, sink) = AsyncStream.makeStream(of: MobilePicture.self, bufferingPolicy: .bufferingNewest(1))
        let onReady: @Sendable () -> Void = { [weak self, weak active] in
            Task { @MainActor in
                guard let self, let active, self.session === active else { return }
                self.negotiated = true
            }
        }
        DispatchQueue(label: "org.scrctl.mobile.hp.decode", qos: .userInitiated).async {
            defer { sink.finish() }
            var generation: UInt64 = 0
            var live = false
            consumeHPVideo(active, size: mode, dynamic: choice.fits, feedback: { request in
                if !active.submit(record: request) { active.disconnect() }
            }, onReady: onReady, clipboard: { _, _ in }) { pixel in
                if pixel == nil {
                    guard live else { return true }
                    generation &+= 1
                }
                live = pixel != nil
                if case .terminated = sink.yield(MobilePicture(pixel: pixel, generation: generation)) { return false }
                return true
            }
        }
        consumer = Task { [weak self] in
            var last: UInt64 = 0
            var displayedMode = mode
            var connected = false
            for await picture in pictures {
                guard let self, !Task.isCancelled, self.session === active else { return }
                if picture.generation != last {
                    last = picture.generation
                    if connected {
                        releaseInput()
                        ready = false
                        observing = true
                        synchronize?(true, false)
                        waitForFrame(seconds: 5)
                    }
                }
                guard let pixel = picture.pixel else { continue }
                let cw = CVPixelBufferGetWidth(pixel), ch = CVPixelBufferGetHeight(pixel)
                let expected = pendingMode ?? displayedMode
                guard let (w,h) = expected.visibleSize(codedWidth: cw, codedHeight: ch, dynamic: false) else {
                    if pendingMode != nil, displayedMode.visibleSize(codedWidth: cw, codedHeight: ch, dynamic: false) != nil { continue }
                    finish(MacDisplaySize.mismatch(cw, ch))
                    return
                }
                let resized = !ready || w != input.width || h != input.height
                displayedMode = expected
                pendingMode = nil
                guard renderer?.updateFullFrame(pixelBuffer: pixel, visibleWidth: w, visibleHeight: h) == true else {
                    finish(String(localized: "Connected to the Mac, but no complete HEVC frame was displayed."))
                    return
                }
                clearProbe()
                deadline?.cancel()
                ready = true
                if !connected {
                    connected = true
                    input.width = w
                    input.height = h
                    if let native = active.takeServices() {
                        await transfers.attachHPServices(native, observing: observing)
                        guard self.session === active, !Task.isCancelled else { return }
                        serviceTask = Task { [output, transfers] in
                            for await event in transfers.events {
                                if Task.isCancelled { return }
                                switch event {
                                case .transferProgress, .transferFinished, .downloadProgress, .downloadComplete, .failure, .clipboard:
                                    output.yield(event)
                                default: break
                                }
                            }
                        }
                        output.yield(.serverFeatures(appleRemote: true, fileUpload: native.supportsFileUpload(),
                                                     fileDownload: native.supportsFileDownload()))
                    }
                    output.yield(.framebufferSize(width: input.width, height: input.height))
                    output.yield(.state(.connected))
                } else if input.width != w || input.height != h {
                    input.width = w
                    input.height = h
                    output.yield(.framebufferSize(width: w, height: h))
                }
                if choice.fits && resized { updateOrientation(choice) }
            }
            guard let self, !Task.isCancelled, self.session === active else { return }
            finish(connected ? String(localized: "Mac screen sharing ended before the video stream could continue.") : firstFrameFailure)
        }
        waitForFrame(seconds: 40)
    }

    private var firstFrameFailure: String {
        negotiated ? String(localized: "Connected to the Mac, but no complete HEVC frame was displayed.")
                   : String(localized: "Could not start Mac screen sharing. Check the address, account and Screen Sharing settings.")
    }

    private func waitForFrame(seconds: Int) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, !ready else { return }
            finish(seconds == 5 ? String(localized: "Video did not recover. Reconnect to continue.") : firstFrameFailure)
        }
    }

    private func updateOrientation(_ choice: MacDisplaySize) {
        guard ready, pendingMode == nil else { return }
        let pixels = Self.displayPixels
        guard choice.fits else { return }
        requestMode(choice.resolved(pixels: pixels))
    }

    private func requestMode(_ next: MacDisplaySize) {
        guard ready, pendingMode == nil, let session else { return }
        let (w,h) = next.pixels
        guard w != input.width || h != input.height else { return }
        clearProbe()
        releaseInput()
        if session.submit(record: Data([9, 0, UInt8(w >> 8), UInt8(truncatingIfNeeded: w),
                                       UInt8(h >> 8), UInt8(truncatingIfNeeded: h), 0, 0])) {
            pendingMode = next
            ready = false
            waitForFrame(seconds: 15)
        } else {
            finish(String(localized: "Video did not recover. Reconnect to continue."))
        }
    }

    private func releaseInput() {
        input.buttons = 0
        _ = session?.submit(record: Data([3,0,0,0,0,0,0,0]))
    }

    private func finish(_ reason: String? = nil) {
        deadline?.cancel()
        clearProbe()
        adaptiveChoice = nil
        orientationTask?.cancel()
        pendingMode = nil
        consumer?.cancel()
        releaseInput()
        session?.disconnect()
        serviceTask?.cancel()
        serviceTask = nil
        Task { [transfers] in await transfers.detachHPServices() }
        session = nil
        ready = false
        synchronize = nil
        if let reason { output.yield(.state(.disconnected(reason: reason))) }
        output.finish()
    }

    func disconnect() async { finish() }

    func setObserveMode(_ observing: Bool) async {
        if observing { releaseInput() }
        self.observing = observing || !ready
        await transfers.observeHPServices(self.observing)
        synchronize?(self.observing, false)
    }

    private func write(_ data: Data?) {
        guard ready, !observing, let data, let session else { return }
        if !session.submit(record: data) { finish(String(localized: "Mac screen sharing ended before the video stream could continue.")) }
    }

    func sendPointer(_ event: ScrctlGuiUI.PointerEvent) async {
        guard ready, !observing else { return }
        let data = input.pointer(event)
        write(data)
        if event.action == .move, input.buttons == 0, let data, session != nil,
           stall.moved(to: data, now: .now) {
            _ = refreshPicture()
        }
    }

    func sendScroll(at point: CGPoint, stepsX: Int32, stepsY: Int32) async {
        let data = input.pointer(.init(action: .move, x: point.x, y: point.y), dx: stepsX, dy: stepsY)
        write(data)
    }

    private var heldModifiers: RemoteModifiers = []

    func sendModifier(_ modifier: RemoteModifiers, down: Bool) async {
        if down { heldModifiers.insert(modifier) } else { heldModifiers.remove(modifier) }
        write(MobileHPInput.modifier(modifier, down: down))
    }

    func sendKey(_ event: RemoteKeyEvent) async {
        for record in MobileHPInput.key(event, held: heldModifiers) { write(record) }
    }

    func sendClipboard(_ text: String, automatic: Bool) async throws {
        guard ready, !observing, !automatic else { throw RemoteTransferError.unsupported }
        try await transfers.sendClipboard(text, automatic: false)
    }
    func setClipboardSharing(_ enabled: Bool) async throws { if enabled { throw RemoteTransferError.unsupported } }
    func requestClipboard() async throws -> Bool {
        guard ready, !observing else { throw RemoteTransferError.unsupported }
        return try await transfers.requestClipboard()
    }
    func selectDisplay(_ id: Int?) async throws {}
}

// A static desktop may legitimately go silent. Count distinct absolute
// mouse positions since the last rendered frame, never elapsed idle time.
struct HPStallMonitor {
    private var first: ContinuousClock.Instant?
    private var last: ContinuousClock.Instant?
    private var position: Data?
    private var changes = 0
    private var probed = false

    mutating func moved(to value: Data, now: ContinuousClock.Instant) -> Bool {
        guard !probed, value != position else { return false }
        if let last, now - last > .seconds(1) { first = nil; changes = 0 }
        if first == nil { first = now }
        position = value
        last = now
        changes += 1
        guard changes >= 6, let first, now - first >= .milliseconds(1500) else { return false }
        probed = true
        return true
    }

    static func recoveryMode(target: MacDisplaySize, current: (Int, Int)) -> MacDisplaySize? {
        guard !target.fits else { return nil }
        guard target.pixels == current else { return target }
        // A full 64 pixels distinguishes the new stream even with HEVC padding.
        let step = 64 / target.scale
        let w = target.width - (target.width > target.height ? step : 0)
        let h = target.height - (target.width > target.height ? 0 : step)
        return MacDisplaySize(rawValue: "\(w)x\(h)")?.withScale(target.scale)
    }
}
