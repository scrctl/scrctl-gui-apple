import SwiftUI

enum DesktopResolution {
    static let presets = [(1280, 720), (1920, 1080), (2560, 1440), (3840, 2160)]

    static func valid(_ width: Int, _ height: Int) -> Bool {
        (320...8192).contains(width) && (200...8192).contains(height)
            && width * height <= 16_777_216
    }
}

struct DesktopResolutionMenu: View {
    let model: SessionViewModel

    var body: some View {
        Menu {
            if let size = model.serverSize {
                Text(verbatim: "\(Int(size.width)) × \(Int(size.height))")
            }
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
            Button("Custom Resolution…") {
                model.resolutionWidth = String(Int(model.serverSize?.width ?? 1280))
                model.resolutionHeight = String(Int(model.serverSize?.height ?? 720))
                model.showResolutionInput = true
            }
        } label: {
            Label("Remote Resolution", systemImage: "rectangle.inset.filled")
        }
        .disabled(model.resizingDesktop)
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
