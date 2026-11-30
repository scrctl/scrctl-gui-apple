#if os(iOS)
import ScrctlGuiCanvas
import SwiftUI

struct SessionDiagnosticsPanel: View {
    let session: any RemoteSessionProtocol
    let renderer: RemoteCanvasRenderer

    @State private var received: Double?
    @State private var published: Double?
    @State private var presented: Double?
    @State private var replaced: Double?
    @State private var pendingBytes: UInt64?
    @State private var bytesPerSecond: Double?
    @State private var coalesced: Double?
    @State private var livePauseCount: UInt64?
    @State private var livePaused = false
    @State private var recentPixelEncodings: [String]?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Debug information").font(.caption.weight(.semibold))
            row("Pixel encodings (last 1 s)", value: recentPixelEncodings.map {
                $0.isEmpty ? String(localized: "No pixel updates") : $0.joined(separator: ", ")
            })
            row("Received RFB updates/s", value: rate(received))
            row("Core updates published/s", value: rate(published))
            row("Distinct frames presented/s", value: rate(presented))
            row("Receive speed", value: bytesPerSecond.map { "\(byteSize($0))/s" })
            row("Receive queue (TCP)", value: pendingBytes.map { byteSize(Double($0)) })
            row("Core updates coalesced/s", value: rate(coalesced))
            row("Updates replaced before presentation/s", value: rate(replaced))
            if let livePauseCount {
                row("Push pauses (count)", value: livePauseCount.formatted())
            }
            if livePaused {
                Text("Push paused · draining backlog").foregroundStyle(Color.accentColor)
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
        var previousTime = clock.now
        var previous = await session.frameDiagnostics()
        var pauseBaseline = previous?.livePauseCount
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
            replaced = perSecond(currentReplaced, previousReplaced)
            coalesced = perSecond(current?.coalescedUpdates, previous?.coalescedUpdates)
            livePaused = current?.livePaused == true
            recentPixelEncodings = current?.recentPixelEncodings
            if let current {
                let count = current.livePauseCount
                let base = min(pauseBaseline ?? count, count)
                pauseBaseline = base
                let pauses = count - base
                livePauseCount = current.livePaused != nil || pauses > 0 ? pauses : nil
            } else {
                livePauseCount = nil
            }
            pendingBytes = current?.pendingTcpBytes
            bytesPerSecond = perSecond(current?.receivedBytes, previous?.receivedBytes)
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
#endif
