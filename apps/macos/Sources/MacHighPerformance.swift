import SwiftUI
import ScrctlGuiCanvas
import CoreVideo
import Darwin

/// Development builds include separately signed media tools.
extension HighPerformanceTarget {
    static var executable: URL? {
        #if arch(arm64)
        let folder = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ScrctlHP")
        let probe = folder.appendingPathComponent("media-probe")
        if FileManager.default.isExecutableFile(atPath: probe.path),
           FileManager.default.isExecutableFile(atPath: folder.appendingPathComponent("negotiate").path) {
            return probe
        }
        #endif
        return nil
    }

    static var nativeViewer: URL? {
        #if arch(arm64)
        guard Bundle.main.bundleIdentifier == "org.scrctl.dev.hp-viewer" else { return nil }
        let app = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Scrctl Native.app")
        if FileManager.default.isExecutableFile(atPath: app.appendingPathComponent("Contents/MacOS/native-viewer").path) {
            return app
        }
        #endif
        return nil
    }
}

struct MacQuickConnect<Standard: View>: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    private enum Mode: Hashable { case standard, highPerformance, native }
    @State private var mode = Mode.standard
    @State private var launching = false
    @State private var launchFailed = false
    @State private var host = ""
    @State private var user = NSUserName()
    @State private var alias = ""
    @State private var direct = false
    @State private var size = "720p"
    @State private var password = ""
    let requests: HPLaunchRequests
    @ViewBuilder let standard: () -> Standard

    private func validLANAddress(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { UInt8($0) }
        guard parts.count == 4, octets.count == 4,
              octets.map({ String($0) }).joined(separator: ".") == host
        else { return false }
        return octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
            || (octets[0] == 192 && octets[1] == 168)
    }

    private var valid: Bool {
        validLANAddress(host) && (direct || alias.isEmpty || validLANAddress(alias))
            && !user.isEmpty && user.utf8.count <= 63 && !user.hasPrefix("-")
            && user.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    private func launch(guest: Bool = false) {
        guard mode == .highPerformance, !launching, valid,
              guest ? !direct : HPLaunchRequests.validPassword(password)
        else { return }
        let target = HighPerformanceTarget(user: user, host: host, size: size,
                                           alias: direct ? "" : alias, id: UUID(), direct: direct)
        guard requests.prepare(target, password: guest ? "" : password) else { return }
        launching = true
        password = ""
        dismiss()
        openWindow(id: "mac-high-performance", value: target)
    }

    var body: some View {
        VStack(spacing: 0) {
            let native = HighPerformanceTarget.nativeViewer
            let hasRelay = HighPerformanceTarget.executable != nil
            if hasRelay || native != nil {
                Picker("Connection mode", selection: $mode) {
                    Text("Standard").tag(Mode.standard)
                    if hasRelay { Text("High Performance").tag(Mode.highPerformance) }
                    if native != nil { Text("Native Direct").tag(Mode.native) }
                }.pickerStyle(.segmented).labelsHidden()
                    .padding([.horizontal, .top], 20)
            }
            if mode == .native, let native {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Native Direct · Experimental").font(.headline)
                    TextField("Mac LAN IPv4 address", text: $host)
                    Text("Choose High Performance and one SDR display in the system dialog. The remote display may go dark.")
                        .font(.callout).foregroundStyle(.secondary)
                    if launchFailed { Text("Could not open the native viewer.").foregroundStyle(.red) }
                    HStack {
                        Spacer()
                        Button("Cancel", role: .cancel) { dismiss() }
                        Button("Continue") {
                            guard validLANAddress(host), !launching else { return }
                            launching = true
                            launchFailed = false
                            let config = NSWorkspace.OpenConfiguration()
                            config.createsNewApplicationInstance = true
                            config.arguments = [host]
                            Task { @MainActor in
                                defer { launching = false }
                                do {
                                    _ = try await NSWorkspace.shared.openApplication(at: native, configuration: config)
                                    dismiss()
                                } catch { launchFailed = true }
                            }
                        }.disabled(!validLANAddress(host) || launching).keyboardShortcut(.defaultAction)
                    }
                }.padding(20)
            } else if mode == .highPerformance {
                VStack(alignment: .leading, spacing: 14) {
                    Text("High Performance · View Only").font(.headline)
                    Picker("Transport", selection: $direct) {
                        Text("SSH").tag(false)
                        Text("Direct LAN · Experimental").tag(true)
                    }.pickerStyle(.segmented)
                    TextField("Mac LAN IPv4 address", text: $host)
                    if direct {
                        TextField("Mac account", text: $user)
                    } else {
                        TextField("SSH user", text: $user)
                        DisclosureGroup("SSH host key") {
                            TextField("Previously trusted IPv4 address (optional)", text: $alias)
                        }
                    }
                    if direct {
                        Text("Direct LAN cannot verify the Mac’s identity. Only enter a password on a trusted network.")
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HPPasswordField(password: $password) { launch() }
                    Picker("Remote resolution", selection: $size) {
                        Text("1280 × 720").tag("720p")
                        Text("1920 × 1080").tag("1080p")
                        Text("3840 × 2160").tag("4k")
                    }
                    Group {
                        if direct {
                            Text("The remote display may go dark during the session.")
                        } else {
                            Text("Requires trusted SSH access and Python 3 on the Mac. The remote display may go dark.")
                        }
                    }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        if !direct {
                            Button("Ask to share the screen") { launch(guest: true) }
                                .disabled(!valid || launching)
                        }
                        Spacer()
                        Button("Cancel", role: .cancel) { dismiss() }
                        Button("Connect") { launch() }
                            .keyboardShortcut(.defaultAction)
                            .disabled(!valid || launching || !HPLaunchRequests.validPassword(password))
                    }
                }.padding(20)
            } else { standard() }
        }
        .onChange(of: mode) { password = "" }
        .onChange(of: direct) { password = "" }
        .onChange(of: host) { password = "" }
        .onChange(of: user) { password = "" }
        .onChange(of: alias) { password = "" }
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
            if flush || decoder.awaitingDesktop {
                var descriptor = pollfd(fd: pipe.fileDescriptor, events: Int16(POLLIN), revents: 0)
                let ready = poll(&descriptor, 1, flush ? 24 : 250)
                if ready < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if ready == 0 {
                    if flush, let pixel = decoder.flushDesktop(), !decoder.awaitingDesktop {
                        guard publish(pixel) else { return }
                    }
                    if let request = decoder.pictureLossRequest() { feedback(request) }
                    continue
                }
            }
            let count = try next(2)
            let size = Int(count[0]) << 8 | Int(count[1])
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
        if controlling { send(HPInputRecord.release) }
        controlling = canControl && !controlling
        controlSuspended = false
    }

    func send(_ record: Data) {
        guard controlling, !interrupted else { return }
        write(record)
    }

    private func write(_ record: Data) {
        guard let writer, record.count == 8 else { return }
        // Each record fits within PIPE_BUF. Never stall the UI or silently
        // drop a button release if a blocked child stops reading.
        let written = record.withUnsafeBytes { Darwin.write(writer.fileDescriptor, $0.baseAddress!, $0.count) }
        if written != record.count { stop(); failure = true }
    }
    private var consumer: Task<Void, Never>?
    private var reader: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    func start(_ target: HighPerformanceTarget, password: String) {
        guard !running, let probe = HighPerformanceTarget.executable else { failure = true; return }
        let personal = !password.isEmpty
        let process = Process()
        process.executableURL = probe
        if target.direct == true {
            guard personal else { failure = true; return }
            process.arguments = [target.host, "--lan-account-interactive", target.size]
        } else {
            process.arguments = [target.destination, personal ? "--ssh-account-interactive" : "--ssh-canvas", target.size]
                + (target.alias.isEmpty ? [] : [target.alias])
        }
        process.environment = ["PATH": "/usr/bin:/bin"]
        let output = Pipe()
        process.standardOutput = output
        let input = Pipe()
        process.standardInput = input
        do {
            if personal {
                let user = Data(target.user.utf8)
                guard (1...63).contains(user.count), (1...63).contains(password.utf8.count),
                      !password.utf8.contains(0) else { failure = true; return }
                var record = Data([UInt8(user.count)])
                record.append(user)
                record.append(UInt8(password.utf8.count))
                record.append(contentsOf: password.utf8)
                defer { record.resetBytes(in: 0..<record.count) }
                try input.fileHandleForWriting.write(contentsOf: record)
            }
            // Guest sessions can send video feedback only. Core rejects input.
            let fd = input.fileHandleForWriting.fileDescriptor
            guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
                failure = true
                return
            }
            try process.run()
            writer = input.fileHandleForWriting
            canControl = personal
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
        reader = Task.detached(priority: .userInitiated) {
            consumeVideo(source, size: target.size, feedback: feedback, to: continuation)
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
            do { try await Task.sleep(for: .seconds(personal ? 40 : 120)) } catch { return }
            guard self?.visible == false else { return }
            self?.stop()
            self?.failure = true
        }
    }

    func stop() {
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
                    if target.direct == true {
                        Text("Direct LAN cannot verify the Mac’s identity. Only enter a password on a trusted network.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if player.failure {
                        if player.interrupted {
                            Text("Video did not recover. Reconnect to continue.").foregroundStyle(.red)
                        } else if target.direct == true {
                            Text("Direct connection ended. Check screen sharing, LAN access and UDP availability.").foregroundStyle(.red)
                        } else {
                            Text("Session ended. Check SSH trust, screen sharing and the selected resolution.").foregroundStyle(.red)
                        }
                    }
                    HPPasswordField(password: $password, submit: connect)
                    Button("Connect", action: connect).keyboardShortcut(.defaultAction)
                        .disabled(!HPLaunchRequests.validPassword(password))
                    if target.direct != true {
                        Button("Ask to share the screen") {
                            password = ""
                            player.start(target, password: "")
                        }
                    }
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
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            player.cancelContinuity(.inactive)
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
