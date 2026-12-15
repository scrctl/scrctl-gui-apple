import ScrctlGuiCanvas
import SwiftUI

struct TCPReceiveSample {
    let pendingBytes: UInt64?
    let bytesPerSecond: Double?

    // Time to read this snapshot of the kernel queue at the measured rate,
    // assuming no new traffic. This does not include decode or display time.
    var estimatedDrainMilliseconds: Double? {
        guard let pendingBytes else { return nil }
        guard pendingBytes > 0 else { return 0 }
        guard let bytesPerSecond, bytesPerSecond.isFinite, bytesPerSecond > 0 else { return nil }
        let milliseconds = Double(pendingBytes) * 1_000 / bytesPerSecond
        return milliseconds.isFinite ? milliseconds.rounded(.up) : nil
    }
}

enum DiagnosticsUpdateState: Equatable {
    case draining, live, onDemand, unknown

    init(mode: FrameUpdateMode?, livePaused: Bool?) {
        if let livePaused {
            self = livePaused ? .draining : .live
            return
        }
        switch mode {
        case .live: self = .live
        case .onDemand: self = .onDemand
        case nil: self = .unknown
        }
    }

    var label: LocalizedStringKey {
        switch self {
        case .draining: "Push paused · draining backlog"
        case .live: "Live Streaming"
        case .onDemand: "On-Demand Frames"
        case .unknown: "Unknown"
        }
    }
}

struct SessionDiagnosticsPanel: View {
    let session: any RemoteSessionProtocol
    let renderer: RemoteCanvasRenderer
    let mode: FrameUpdateMode?
    var detailed = true

    @State private var received: Double?
    @State private var published: Double?
    @State private var presented: Double?
    @State private var intervals: PresentationIntervals?
    @State private var replaced: Double?
    @State private var tcp: TCPReceiveSample?
    @State private var coalesced: Double?
    @State private var snapshot: FrameDiagnosticsSnapshot?

    var body: some View {
        let status = DiagnosticsUpdateState(mode: mode, livePaused: snapshot?.livePaused)
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text("Debug information")
                Text(status.label).foregroundStyle(status == .draining ? Color.accentColor : Color.primary)
            }
            .font(.caption.weight(.semibold))
            row("Receive queue (TCP)", value: tcp?.pendingBytes.map { byteSize(Double($0)) })
            row("Estimated TCP drain (ms)", value: tcp?.estimatedDrainMilliseconds?.formatted())
            row("Max frame gap (≤500 ms)", value: intervals?.maximumMilliseconds.map {
                "\($0.formatted(.number.precision(.fractionLength(0...1)))) ms"
            })
            row("Frame gaps (100, 500] ms", value: intervals?.longCount.formatted())
            row("Screen changes/s (not source FPS)", value: rate(presented))
            if detailed {
                row("Push pauses this connection", value: snapshot?.livePauseCount.formatted())
                row("Receive speed", value: tcp?.bytesPerSecond.map { "\(byteSize($0))/s" })
                row("Pixel encodings (last 1 s)", value: (snapshot?.recentPixelEncodings).map {
                    $0.isEmpty ? String(localized: "No pixel updates") : $0.joined(separator: ", ")
                })
                row("Received RFB updates/s", value: rate(received))
                row("Core updates published/s", value: rate(published))
                row("Core updates coalesced/s", value: rate(coalesced))
                row("Updates replaced before presentation/s", value: rate(replaced))
            }
        }
        .font(.caption2.monospacedDigit())
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 11))
        .task { await sample() }
    }

    private func row(_ label: LocalizedStringKey, value: String?) -> some View {
        HStack(spacing: 8) {
            Text(label)
            if let value { Text(value).bold() } else { Text("Unknown").foregroundStyle(.secondary) }
        }
    }

    private func rate(_ value: Double?) -> String? {
        value?.formatted(.number.precision(.fractionLength(0...1)))
    }

    private func byteSize(_ bytes: Double) -> String {
        let (size, unit): (Double, String) = switch bytes {
        case 1_000_000_000...: (bytes / 1_000_000_000, "GB")
        case 1_000_000...: (bytes / 1_000_000, "MB")
        case 1_000...: (bytes / 1_000, "KB")
        default: (bytes, "B")
        }
        return "\(size.formatted(.number.precision(.fractionLength(0...1)))) \(unit)"
    }

    private func sample() async {
        let diagnosticsID = renderer.startFrameDiagnostics()
        await session.setFrameDiagnosticsEnabled(true)
        let clock = ContinuousClock()
        var previous = await session.frameDiagnostics()
        var previousTime = clock.now
        snapshot = previous
        tcp = TCPReceiveSample(pendingBytes: previous?.pendingTcpBytes, bytesPerSecond: nil)
        var previousPresented = renderer.distinctPresentedUpdates
        var previousReplaced = renderer.replacedFrameUpdates
        while !Task.isCancelled {
            do { try await clock.sleep(for: .seconds(1)) } catch { break }
            let current = await session.frameDiagnostics()
            let currentPresented = renderer.distinctPresentedUpdates
            let currentReplaced = renderer.replacedFrameUpdates
            let time = clock.now
            let elapsed = (time - previousTime).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            func perSecond(_ value: UInt64?, _ base: UInt64?) -> Double? {
                guard let value, let base, value >= base, seconds > 0 else { return nil }
                return Double(value - base) / seconds
            }
            received = perSecond(current?.received, previous?.received)
            published = perSecond(current?.published, previous?.published)
            presented = perSecond(currentPresented, previousPresented)
            intervals = renderer.takePresentationIntervals()
            replaced = perSecond(currentReplaced, previousReplaced)
            coalesced = perSecond(current?.coalescedUpdates, previous?.coalescedUpdates)
            snapshot = current
            tcp = TCPReceiveSample(
                pendingBytes: current?.pendingTcpBytes,
                bytesPerSecond: perSecond(current?.receivedBytes, previous?.receivedBytes)
            )
            previous = current
            previousPresented = currentPresented
            previousReplaced = currentReplaced
            previousTime = time
        }
        if renderer.stopFrameDiagnostics(diagnosticsID) {
            await session.setFrameDiagnosticsEnabled(false)
        }
    }
}
