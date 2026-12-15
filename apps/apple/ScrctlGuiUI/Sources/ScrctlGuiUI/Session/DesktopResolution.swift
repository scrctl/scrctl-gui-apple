import SwiftUI

enum DesktopResolution {
    static let presets = [(1280, 720), (1920, 1080), (2560, 1440), (3840, 2160)]

    static func valid(_ width: Int, _ height: Int) -> Bool {
        (320...8192).contains(width) && (200...8192).contains(height)
            && width * height <= 16_777_216
    }
}

enum ResolutionBlock: String {
    case offline = "Not connected"
    case observing = "View-only mode"
    case spice = "Requires SPICE guest agent resize support"
    case spiceLayout = "Requires SPICE display 0 as the only active display"
    case apple = "Unavailable with Mac Screen Sharing"
    case multiple = "Requires a single display"
    case unknown = "Server support unconfirmed"
    case busy = "Resizing…"
}

extension SessionViewModel {
    var resolutionBlock: ResolutionBlock? {
        guard state.isConnected else { return .offline }
        if isObserving { return .observing }
        guard supportsDesktopResize else {
            if profile.usesSpice {
                if displays.count > 1 { return .multiple }
                return spiceLayoutAllowsResize ? .spice : .spiceLayout
            }
            if isAppleRemote { return .apple }
            return displays.count > 1 ? .multiple : .unknown
        }
        return resizingDesktop ? .busy : nil
    }
}

struct DesktopResolutionMenu: View {
    let model: SessionViewModel

    var body: some View {
        if let block = model.resolutionBlock,
           !(block == .busy && model.profile.usesSpice && model.followsWindowSize) {
            let reason = NSLocalizedString(block.rawValue, comment: "Remote resolution unavailable")
            #if os(macOS)
            // A native menu item has a single title. Keep the explanation visible without hovering.
            let title = NSLocalizedString("Remote Resolution", comment: "")
            Button(title + " · " + reason, systemImage: "rectangle.inset.filled") {}
                .disabled(true)
            #else
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Remote Resolution")
                    Text(verbatim: reason).font(.caption).fixedSize(horizontal: false, vertical: true)
                }
            } icon: {
                Image(systemName: "rectangle.inset.filled")
            }
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            .disabled(true)
            #endif
        } else {
            resolutionMenu
        }
    }

    private var resolutionMenu: some View {
        Menu {
            if let size = model.serverSize {
                Text(verbatim: "\(Int(size.width)) × \(Int(size.height))")
            }
            if model.resizingDesktop { Text("Resizing…") }
            Button("Keep Current Resolution") { model.keepDesktopSize() }
            Toggle("Fit Remote Desktop to Window", isOn: Binding(
                get: { model.followsWindowSize },
                set: { $0 ? model.followWindowSize() : model.keepDesktopSize() }
            ))
            Divider()
            ForEach(DesktopResolution.presets.indices, id: \.self) { index in
                let (width, height) = DesktopResolution.presets[index]
                Button("\(width) × \(height)" as String) {
                    model.resizeDesktop(width: width, height: height)
                }
            }
            .disabled(model.resizingDesktop)
            Button("Custom Resolution…") {
                model.resolutionWidth = String(Int(model.serverSize?.width ?? 1280))
                model.resolutionHeight = String(Int(model.serverSize?.height ?? 720))
                model.showResolutionInput = true
            }
            .disabled(model.resizingDesktop)
        } label: {
            Label("Remote Resolution", systemImage: "rectangle.inset.filled")
        }
    }
}

struct DesktopResolutionPrompt: ViewModifier {
    @Bindable var model: SessionViewModel

    func body(content: Content) -> some View {
        let width = Int(model.resolutionWidth) ?? 0
        let height = Int(model.resolutionHeight) ?? 0
        content.alert("Remote Resolution", isPresented: $model.showResolutionInput) {
            TextField("Width (px)", text: $model.resolutionWidth)
            TextField("Height (px)", text: $model.resolutionHeight)
            Button("Cancel", role: .cancel) {}
            Button("Apply Resolution") {
                model.resizeDesktop(width: width, height: height)
            }
            .disabled(!DesktopResolution.valid(width, height))
        } message: {
            Text("Width 320–8192, height 200–8192. Up to 16,777,216 pixels.")
        }
    }
}
