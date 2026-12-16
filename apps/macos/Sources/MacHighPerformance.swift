import SwiftUI
import ScrctlGuiCanvas
import ScrctlGuiUI
import CoreVideo
import Darwin

/// Prefer the self-contained Rust receiver. Older diagnostic bundles need both helpers.
extension HighPerformanceTarget {
    static var executable: URL? {
        #if arch(arm64)
        let folder = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ScrctlHP")
        let bundled = folder.appendingPathComponent("scrctl-hp")
        if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
        let probe = folder.appendingPathComponent("media-probe")
        if FileManager.default.isExecutableFile(atPath: probe.path),
           FileManager.default.isExecutableFile(atPath: folder.appendingPathComponent("negotiate").path) {
            return probe
        }
        #endif
        return nil
    }
}

struct MacQuickConnect<Standard: View>: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var kind = DesktopProtocol.vnc
    @State private var launching = false
    @State private var address = ""
    @State private var account = NSUserName()
    @State private var size = MacDisplaySize.hd
    @State private var password = ""
    let requests: HPLaunchRequests
    @ViewBuilder let standard: () -> Standard

    private var host: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var user: String { account.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canConnect: Bool {
        kind == .macHighPerformance && !launching && ConnectionProfile.validMacHost(host)
            && ConnectionProfile.validMacAccount(user) && HPLaunchRequests.validPassword(password)
    }

    private func launch() {
        guard canConnect else { return }
        let target = HighPerformanceTarget(user: user, host: host, size: size.rawValue, id: UUID())
        guard requests.prepare(target, password: password) else { return }
        launching = true
        password = ""
        dismiss()
        openWindow(id: "mac-high-performance", value: target)
    }

    var body: some View {
        VStack(spacing: 0) {
            if HighPerformanceTarget.executable != nil {
                Picker("Protocol", selection: $kind) {
                    Text("VNC").tag(DesktopProtocol.vnc)
                    Text("Mac High Performance").tag(DesktopProtocol.macHighPerformance)
                }
                .padding([.horizontal, .top], 20)
            }
            if kind == .macHighPerformance {
                VStack(alignment: .leading, spacing: 12) {
                    TextField("Mac LAN IPv4 address", text: $address)
                    if !host.isEmpty && !ConnectionProfile.validMacHost(host) {
                        Text("Enter a private IPv4 address.").foregroundStyle(.red)
                    }
                    TextField("Mac account", text: $account)
                    if !user.isEmpty && !ConnectionProfile.validMacAccount(user) {
                        Text("Enter a Mac account of up to 63 UTF-8 bytes.").foregroundStyle(.red)
                    }
                    HPPasswordField(password: $password, submit: launch)
                    Picker("Remote resolution", selection: $size) {
                        ForEach(MacDisplaySize.allCases, id: \.self) { choice in
                            Text(verbatim: choice.title).tag(choice)
                        }
                    }
                    Group {
                        Text("Direct LAN cannot verify the Mac’s identity. Only enter a password on a trusted network.")
                        Text("The remote display may go dark during the session.")
                    }
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button("Cancel", role: .cancel) { dismiss() }
                        Button("Connect", action: launch)
                            .keyboardShortcut(.defaultAction)
                            .disabled(!canConnect)
                    }
                }.padding(20)
            } else { standard() }
        }
        .onChange(of: kind) { password = "" }
        .onChange(of: host) { password = "" }
        .onChange(of: user) { password = "" }
        .onDisappear { password = "" }
    }
}

private struct HPPasswordField: View {
    @Binding var password: String
    let submit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SecureField("Remote Mac password", text: $password)
                .onSubmit(submit)
            if !password.isEmpty && !HPLaunchRequests.validPassword(password) {
                Text("Use up to 63 UTF-8 bytes without null characters.")
                    .font(.callout).foregroundStyle(.red)
            }
        }
    }
}

/// The decoder owns the buffer until it yields it. The canvas only reads it.
private struct DecodedPicture: @unchecked Sendable {
    let pixel: CVPixelBuffer
}
private typealias VideoSequence = HPVideoSequence<DecodedPicture>

private func consumeVideo(_ pipe: FileHandle, size mode: String, feedback: @escaping @Sendable (Data) -> Void,
                          clipboard: @escaping @Sendable (UInt32, String?) -> Void,
                          to frames: AsyncStream<VideoSequence.Update>.Continuation) {
    defer { frames.finish(); try? pipe.close() }
    func next(_ n: Int) throws -> Data {
        var bytes = Data()
        while bytes.count < n {
            guard let part = try pipe.read(upToCount: n - bytes.count), !part.isEmpty else {
                throw CocoaError(.fileReadUnknown)
            }
            bytes.append(part)
        }
        return bytes
    }
    do {
        let meta = try next(5)
        let ssrc = meta.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let tiled = meta[4] & 128 != 0
        guard tiled == (mode == "4k") else { return }
        let decoder = HEVCRTPDecoder(payloadType: meta[4] & 127, ssrc: ssrc,
                                     packetization: tiled ? .fourStrips4K : .rfc7798)
        let (width, height) = mode == "4k" ? (3840, 2160) : mode == "1080p" ? (1920, 1080) : (1280, 720)
        var incomplete = 0
        var sequence = VideoSequence()
        func publish(_ pixel: CVPixelBuffer) -> Bool {
            incomplete = 0
            if case .terminated = frames.yield(sequence.publish(DecodedPicture(pixel: pixel))) { return false }
            return true
        }
        while !Task.isCancelled {
            // A lost PLI or lost IDR may be followed by silence. Wake only
            // while assembling a desktop or waiting for recovery. The decoder
            // bounds retries, and a healthy static desktop blocks in read().
            let flush = decoder.hasPendingDesktop
            if flush || decoder.awaitingDesktop || decoder.waitingForMarker {
                var descriptor = pollfd(fd: pipe.fileDescriptor, events: Int16(POLLIN), revents: 0)
                let ready = poll(&descriptor, 1, flush ? 24 : 250)
                if ready < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if ready == 0 {
                    if decoder.waitingForMarker {
                        decoder.expireIncompletePicture()
                        if let interruption = sequence.interrupt(),
                           case .terminated = frames.yield(interruption) { return }
                    }
                    if flush, let pixel = decoder.flushDesktop(), !decoder.awaitingDesktop {
                        guard publish(pixel) else { return }
                    }
                    if let request = decoder.pictureLossRequest() { feedback(request) }
                    continue
                }
            }
            let count = try next(2)
            let size = Int(count[0]) << 8 | Int(count[1])
            if size == 0 {
                let event = try next(6)
                let token = event.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                let length = Int(event[4]) << 8 | Int(event[5])
                guard token != 0, length <= HPClipboard.limit else { return }
                if length == 0 {
                    clipboard(token, nil)
                } else if let text = String(data: try next(length), encoding: .utf8), !text.utf8.contains(0) {
                    clipboard(token, text)
                }
                continue
            }
            guard size >= 12 else { return }
            let bytes = try next(size)
            let decoded = try? decoder.decode(authenticatedRTP: bytes)
            if let request = decoder.pictureLossRequest() { feedback(request) }
            // The decoder may also return the previous desktop on a strip
            // boundary. Never treat that stale image as a recovery.
            if decoder.awaitingDesktop, let interruption = sequence.interrupt() {
                if case .terminated = frames.yield(interruption) { return }
            }
            guard let pixel = decoded, !decoder.awaitingDesktop else {
                // A static screen may send nothing indefinitely. Only start
                // counting when complete picture boundaries keep arriving.
                if bytes[1] & 128 != 0 {
                    incomplete += 1
                    if incomplete >= (tiled ? 1200 : 300) { return }
                }
                continue
            }
            let coded = CVPixelBufferGetHeight(pixel)
            guard CVPixelBufferGetWidth(pixel) == width,
                  coded == height || (height == 1080 && coded == 1088) else { return }
            guard publish(pixel) else { return }
        }
    } catch { return }
}

@MainActor
@Observable
private final class HighPerformancePlayer {
    let renderer = RemoteCanvasRenderer()
    var running = false
    var visible = false
    var failure = false
    var interrupted = false
    private var child: Process?
    private var writer: FileHandle?
    var canControl = false
    var controlling = false
    private(set) var controlSuspended = false

    @ObservationIgnored private weak var surface: HPInputSurface.Surface?

    private var clipboard = HPClipboard()
    private var clipboardTask: Task<Void, Never>?
    var sharing: Bool { clipboard.enabled }
    private(set) var supportsClipboard = false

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
        clipboardTask?.cancel()
        clipboardTask = nil
        if !enabled {
            write(clipboard.disable())
            return
        }
        guard supportsClipboard, foregroundControl else { return }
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
            return self.controlling && !self.interrupted && event.timestamp >= self.recoveredAfter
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
        guard let writer, record.count == 8 ||
            (record.first == 5 && (9...4096).contains(record.count)) else { return }
        // The main actor is the sole writer. Fail closed on a short nonblocking
        // write so a partial record can never consume a subsequent key event.
        let written = record.withUnsafeBytes { Darwin.write(writer.fileDescriptor, $0.baseAddress!, $0.count) }
        if written != record.count { stop(); failure = true }
    }
    private var consumer: Task<Void, Never>?
    private var reader: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    func start(_ target: HighPerformanceTarget, password: String) {
        guard !running, let probe = HighPerformanceTarget.executable else { failure = true; return }
        guard ConnectionProfile.validMacHost(target.host), ConnectionProfile.validMacAccount(target.user),
              HPLaunchRequests.validPassword(password) else { failure = true; return }
        let process = Process()
        process.executableURL = probe
        process.arguments = [target.host, "--lan-account-interactive", target.size]
        process.environment = ["PATH": "/usr/bin:/bin"]
        let output = Pipe()
        process.standardOutput = output
        let input = Pipe()
        process.standardInput = input
        do {
            let user = Data(target.user.utf8)
            var record = Data([UInt8(user.count)])
            record.append(user)
            record.append(UInt8(password.utf8.count))
            record.append(contentsOf: password.utf8)
            defer { record.resetBytes(in: 0..<record.count) }
            try input.fileHandleForWriting.write(contentsOf: record)
            let fd = input.fileHandleForWriting.fileDescriptor
            guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
                failure = true
                return
            }
            try process.run()
            writer = input.fileHandleForWriting
            supportsClipboard = probe.lastPathComponent == "scrctl-hp"
            canControl = true
        } catch { failure = true; return }
        child = process
        failure = false
        interrupted = false
        controlSuspended = false
        running = true
        let (frames, continuation) = AsyncStream<VideoSequence.Update>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = output.fileHandleForReading
        let feedback: @Sendable (Data) -> Void = { [weak self, weak process] request in
            Task { @MainActor in
                guard let self, let process, self.child === process else { return }
                self.write(request)
            }
        }
        let receive: @Sendable (UInt32, String?) -> Void = { [weak self, weak process] token, text in
            Task { @MainActor in
                guard let self, let process, self.child === process else { return }
                self.receiveClipboard(token, text)
            }
        }
        reader = Task.detached(priority: .userInitiated) {
            consumeVideo(source, size: target.size, feedback: feedback, clipboard: receive, to: continuation)
        }
        consumer = Task { [weak self] in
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
                if renderer.updateFullFrame(pixelBuffer: frame.pixel, visibleHeight: target.size == "1080p" ? 1080 : nil) {
                    if !visible || interrupted {
                        timer?.cancel()
                        visible = true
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
        clipboardTask?.cancel()
        clipboardTask = nil
        _ = clipboard.disable()
        supportsClipboard = false
        clearPause()
        clearPresentation()
        recoveredAfter = 0
        consumer?.cancel()
        reader?.cancel()
        timer?.cancel()
        let drain = visible && writer != nil
        try? writer?.close()
        writer = nil
        canControl = false
        controlling = false
        controlSuspended = false
        if let child, child.isRunning {
            if drain {
                // EOF asks Core to release held keys and drain the RFB writer.
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(2))
                    if child.isRunning { child.terminate() }
                }
            } else { child.terminate() }
        }
        child = nil
        reader = nil
        consumer = nil
        timer = nil
        running = false
        visible = false
    }
}

struct MacHighPerformanceWindow: View {
    let target: HighPerformanceTarget
    @Environment(ConnectionStore.self) private var store
    let requests: HPLaunchRequests
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var didOpen = false
    @State private var player = HighPerformancePlayer()
    @State private var password = ""

    private var status: Text {
        if player.interrupted && player.controlling { return Text("Video interrupted · Input paused") }
        if player.visible && player.controlSuspended && !player.interrupted {
            return Text("Video recovered · Enable Control to resume")
        }
        return player.controlling ? Text("High Performance · Control") : Text("High Performance · View Only")
    }

    var body: some View {
        Group {
            if player.visible {
                RemoteCanvasView(renderer: player.renderer)
                    .background(Color.black)
                    .overlay {
                        if player.interrupted && !player.controlling {
                            ZStack {
                                Color.black.opacity(0.72)
                                Text("Waiting for a complete picture. Control is off.")
                                    .foregroundStyle(.white).padding()
                            }
                        } else if player.controlling && !player.interrupted {
                            HPInputSurface(geometry: HPInputGeometry(target.size), send: player.send,
                                           onCreate: player.attach)
                        }
                    }
            } else if !didOpen || player.running {
                ProgressView("Waiting for screen sharing…")
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "display").font(.largeTitle)
                    Text(target.destination).font(.title2)
                    Text("High Performance · View Only").foregroundStyle(.secondary)
                    Text("Direct LAN cannot verify the Mac’s identity. Only enter a password on a trusted network.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text("The remote display may go dark during the session.").font(.callout).foregroundStyle(.secondary)
                    if player.failure {
                        if player.interrupted {
                            Text("Video did not recover. Reconnect to continue.").foregroundStyle(.red)
                        } else {
                            Text("Direct connection ended. Check screen sharing, LAN access and UDP availability.").foregroundStyle(.red)
                        }
                    }
                    HPPasswordField(password: $password, submit: connect)
                    Button("Connect", action: connect).keyboardShortcut(.defaultAction)
                        .disabled(!HPLaunchRequests.validPassword(password))
                }.frame(width: 360).padding()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frame(minWidth: 640, minHeight: 420)
        .navigationTitle(target.host)
        .navigationSubtitle(status)
        .toolbar {
            if player.visible && player.canControl && (!player.interrupted || player.controlling) {
                Button(action: player.toggleControl) {
                    if player.controlling {
                        Label("Stop Control", systemImage: "eye")
                    } else {
                        Label("Enable Control", systemImage: "cursorarrow.click")
                    }
                }.labelStyle(.titleAndIcon)
            }
            if player.supportsClipboard && player.controlling && !player.interrupted {
                Menu {
                    Toggle("Use Shared Clipboard", isOn: Binding(get: { player.sharing }, set: { player.setSharing($0) }))
                    Button("Send Local Clipboard") { player.sendPasteboard(explicit: true) }
                        .disabled(!player.sharing)
                    Button("Copy Remote Clipboard") { player.requestPasteboard() }
                        .disabled(!player.sharing)
                    Text("Sync new text up to 4088 bytes. Switching windows turns sharing off.")
                } label: {
                    Label("Clipboard", systemImage: player.sharing ? "clipboard.fill" : "clipboard")
                }
            }
            if player.running {
                Button("Disconnect") {
                    player.stop()
                    dismissWindow()
                }
            }
        }
        .onAppear {
            guard !didOpen else { return }
            didOpen = true
            if let initial = requests.take(target) {
                player.start(target, password: initial)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            player.resign(note.object as? NSWindow)
        }
        .onChange(of: player.visible) { _, visible in
            if visible, let id = target.profileID, store.connection(id: id)?.usesMacHighPerformance == true {
                store.markConnected(id: id)
            }
        }
        .onDisappear { player.stop(); password = "" }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            player.stop()
        }
    }

    private func connect() {
        guard !player.running, HPLaunchRequests.validPassword(password) else { return }
        player.start(target, password: password)
        password = ""
    }
}
