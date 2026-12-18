#if SCRCTL_XDB
import ScrctlGuiXdb
import ScrctlGuiUI
import SwiftUI

struct MacXdbSessionView: View {
    let device: XdbDevice
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var session: IosSession?
    @State private var image: CGImage?
    @State private var geometry: XdbGeometry?
    @State private var failure: String?
    @State private var held: CGPoint?
    @State private var showTraffic = false
    @State private var observing = false
    @State private var attempt = 0
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            Color.black
            if let failure {
                ContentUnavailableView {
                    Label("Connection Ended", systemImage: "iphone.slash")
                } description: { Text(failure) } actions: {
                    Button("Retry") { attempt += 1 }.disabled(session != nil)
                }
            } else if let image, let geometry {
                screen(image, geometry)
            } else {
                ProgressView("Connecting…")
            }
        }
        .overlay(alignment: .topLeading) {
            if showTraffic, let session {
                TrafficPanel(local: true) { (session.serviceReceived(), session.serviceSent()) }
                    .padding(8)
            }
        }
        .overlay(alignment: .bottom) {
            FloatingBar {
                if session != nil {
                    FloatingIconButton(systemImage: "arrow.up.arrow.down", title: String(localized: "Connection info"),
                                       isSelected: showTraffic) { showTraffic.toggle() }
                    FloatingIconButton(systemImage: "eye", title: String(localized: "Toggle Observe Mode"),
                                       isSelected: observing) {
                        release()
                        observing.toggle()
                        focused = true
                    }
                }
                FloatingIconButton(systemImage: "rectangle.portrait.and.arrow.right",
                                   title: String(localized: "Disconnect")) { dismiss() }
            }
            .padding()
        }
        .preferredColorScheme(.dark)
        .navigationTitle(device.name)
        .onChange(of: phase) { if phase != .active { release() } }
        .task(id: attempt) { await mirror() }
    }

    private func screen(_ image: CGImage, _ layout: XdbGeometry) -> some View {
        let width = CGFloat(layout.swapped ? layout.height : layout.width)
        let height = CGFloat(layout.swapped ? layout.width : layout.height)
        return Color.clear.aspectRatio(width / height, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    let size = proxy.size
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .frame(width: layout.swapped ? size.height : size.width,
                               height: layout.swapped ? size.width : size.height)
                        .rotationEffect(.degrees(Double(layout.angle)))
                        .position(x: size.width/2, y: size.height/2)
                        .allowsHitTesting(false)
                    Color.clear.contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { event in
                                guard !observing, phase == .active, let session,
                                      let point = layout.panel(event.location, in: size) else { return }
                                focused = true
                                held = point
                                send(session) { try session.touch(x: point.x, y: point.y, down: true) }
                            }
                            .onEnded { event in release(at: layout.panel(event.location, in: size)) })
                        .onChange(of: size) { release() }
                }
            }
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onAppear { focused = true }
            .onKeyPress(phases: [.down, .repeat]) { press in
                guard !observing, let session, let keys = XdbDevice.hidKeys(press) else { return .ignored }
                send(session) {
                    try session.keyboard(usages: keys)
                    try session.keyboard(usages: [])
                }
                return .handled
            }
            .accessibilityLabel("iPhone screen")
    }

    private func release(at position: CGPoint? = nil) {
        guard let held, let session else { return }
        self.held = nil
        let point = position ?? held
        send(session) { try session.touch(x: point.x, y: point.y, down: false) }
    }

    private func send(_ current: IosSession, _ action: @Sendable @escaping () throws -> Void) {
        XdbDevice.enqueue {
            do { try action() }
            catch {
                let message = error.localizedDescription
                Task { @MainActor in if session === current { failure = message } }
            }
        }
    }

    private func mirror() async {
        failure = nil
        image = nil
        geometry = nil
        do {
            let udid = device.id
            let opened = try await XdbDevice.perform {
                try XdbDevice.open(udid)
            }
            session = opened
            defer {
                release()
                session = nil
                image = nil
                XdbDevice.close(opened)
            }
            var serial: UInt64 = 0
            while !Task.isCancelled && failure == nil {
                let since = serial
                if let frame = try await XdbDevice.perform({ try opened.nextFrame(since: since, timeoutMs: 24) }) {
                    serial = frame.serial
                    guard !Task.isCancelled else { break }
                    let next = XdbGeometry(width: Int(frame.width), height: Int(frame.height),
                        panelWidth: frame.displayWidth.map(Int.init), panelHeight: frame.displayHeight.map(Int.init),
                        orientation: frame.orientation)
                    guard let source = XdbDevice.image(frame),
                          let cropped = source.cropping(to: CGRect(x: 0, y: 0, width: next.width, height: next.height))
                    else { throw XdbRuntime.Failure(String(localized: "Invalid XDB video frame.")) }
                    if geometry != next { release(); geometry = next }
                    image = cropped
                }
            }
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}
#endif
