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

/// Use the same toolbar-free coordinate space as the mobile canvas. Measure the
/// panel in place so changing detail or zoom never restarts its sampling task.
struct DiagnosticsPanelLayout: Layout {
    enum Position: Hashable, Sendable {
        case automatic, topLeft, topRight, bottomLeft, bottomRight
    }

    let image: CGRect?
    var position: Position = .automatic

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let panel = subviews.first else { return }
        let available = ProposedViewSize(bounds.size)
        let offset = Self.origin(
            panel: panel.sizeThatFits(available), in: bounds.size, image: image, position: position
        )
        panel.place(at: CGPoint(x: bounds.minX + offset.x, y: bounds.minY + offset.y),
                    anchor: .topLeading, proposal: available)
    }

    nonisolated static func origin(
        panel: CGSize, in area: CGSize, image: CGRect?, position: Position = .automatic
    ) -> CGPoint {
        let right = max(0, area.width - panel.width)
        let bottom = max(0, area.height - panel.height)
        switch position {
        case .topLeft: return .zero
        case .topRight: return CGPoint(x: right, y: 0)
        case .bottomLeft: return CGPoint(x: 0, y: bottom)
        case .bottomRight: return CGPoint(x: right, y: bottom)
        case .automatic: break
        }
        guard let image else { return .zero }
        var best = CGPoint.zero
        var smallest = CGFloat.infinity
        for point in [CGPoint.zero, CGPoint(x: right, y: 0),
                      CGPoint(x: 0, y: bottom), CGPoint(x: right, y: bottom)] {
            let overlap = CGRect(origin: point, size: panel).intersection(image)
            if overlap.isEmpty { return point }
            let area = overlap.width * overlap.height
            if area < smallest {
                best = point
                smallest = area
            }
        }
        return best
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


public struct TrafficPanel: View {
    private let reported: @MainActor () async -> UInt16?
    private let local: Bool
    private let read: @MainActor () async -> (UInt64, UInt64)?
    @State private var rows = ""
    @Environment(\.scenePhase) private var phase

    public init(local: Bool = false, reported: @escaping @MainActor () async -> UInt16? = { nil }, read: @escaping @MainActor () async -> (UInt64, UInt64)?) {
        self.reported = reported
        self.local = local
        self.read = read
    }

    static func rate(_ value: UInt64, _ previous: UInt64?, _ elapsed: Double) -> Double? {
        guard let previous, value >= previous, elapsed > 0 else { return nil }
        return Double(value - previous) / elapsed
    }

    private func size(_ bytes: Double?) -> String {
        guard var value = bytes else { return "—" }
        let units = ["B", "KiB", "MiB", "GiB", "TiB"]
        var i = 0
        while value >= 1024 && i < units.count - 1 { value /= 1024; i += 1 }
        return value.formatted(.number.precision(.fractionLength(0...1))) + " " + units[i]
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if local { Text("XDB local service") }
            Text(verbatim: rows)
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .foregroundStyle(.white)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 10))
        .opacity(rows.isEmpty ? 0 : 1)
        .allowsHitTesting(false)
        .task(id: phase) {
            guard phase == .active else { return }
            var previous: (UInt64, UInt64)?
            var then = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                let totals = await read()
                guard !Task.isCancelled else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if let totals {
                    let rx = Self.rate(totals.0, previous?.0, now - then)
                    let tx = Self.rate(totals.1, previous?.1, now - then)
                    rows = "↓ " + size(rx) + "/s   Σ " + size(Double(totals.0)) +
                        "\n↑ " + size(tx) + "/s   Σ " + size(Double(totals.1))
                    if let kbps = await reported() {
                        let rate = kbps == 0 ? "—" : (Double(kbps) / 1000).formatted(.number.precision(.fractionLength(0...2)))
                        let incoming = rx.map { ($0 / 125000).formatted(.number.precision(.fractionLength(0...2))) } ?? "—"
                        rows += "\n" + String(localized: "Reported") + " " + rate + " Mb/s  " +
                            String(localized: "Receive rate") + " " + incoming + " Mb/s"
                    }
                } else { rows = "" }
                previous = totals
                then = now
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}
