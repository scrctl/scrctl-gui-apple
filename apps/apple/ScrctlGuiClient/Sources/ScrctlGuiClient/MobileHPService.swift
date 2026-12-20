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
        session?.submit(record: Data([4, 0, 0, 0, 0, 0, 0, 0])) == true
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
        let size = (profile.macDisplaySize ?? .hd).rawValue
        let active = try HpSession.openVia(host: profile.host, size: size, username: profile.username,
                                           password: password, route: route)
        session = active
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
            consumeHPVideo(active, size: size, feedback: { request in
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
                guard renderer?.updateFullFrame(pixelBuffer: pixel, visibleHeight: size == "1080p" ? 1080 : nil) == true else {
                    finish(String(localized: "Connected to the Mac, but no complete HEVC frame was displayed."))
                    return
                }
                deadline?.cancel()
                ready = true
                if !connected {
                    connected = true
                    input.width = CVPixelBufferGetWidth(pixel)
                    input.height = size == "1080p" ? 1080 : CVPixelBufferGetHeight(pixel)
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
                }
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

    private func releaseInput() {
        input.buttons = 0
        _ = session?.submit(record: Data([3,0,0,0,0,0,0,0]))
    }

    private func finish(_ reason: String? = nil) {
        deadline?.cancel()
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
