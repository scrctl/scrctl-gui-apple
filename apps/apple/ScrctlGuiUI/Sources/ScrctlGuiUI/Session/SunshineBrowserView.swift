import SwiftUI

/// Shares the existing window and session lifetime on macOS, iPhone and iPad.
struct SunshineBrowserView: View {
    let browser: SunshineBrowser
    let profile: ConnectionProfile
    let perform: (SunshineAction) -> Void
    let close: () -> Void

    @State private var confirmingPairing = false

    var body: some View {
        GeometryReader { bounds in
            ScrollView {
                panel.frame(maxWidth: .infinity, minHeight: bounds.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .confirmationDialog(
            "Pair with this host again?", isPresented: $confirmingPairing, titleVisibility: .visible
        ) {
            Button("Pair Again", role: .destructive) { perform(.pair) }
        } message: {
            Text("Verify the host before you enter a new PIN. Pairing again replaces the saved identity on this device.")
        }
    }

    private var panel: some View {
        VStack(spacing: 16) {
            Label("Sunshine", systemImage: "sun.max.fill")
                .font(.title2.weight(.semibold))
            Text(verbatim: profile.sunshineEndpoint?.address ?? profile.trimmedHost)
                .font(.subheadline.monospaced())
                .foregroundStyle(.secondary)
            content
            Button("Cancel", role: .cancel, action: close)
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.bordered)
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: 460)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.sheet))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.sheet)
                .strokeBorder(Theme.Colors.hairline)
        }
        .padding(20)
    }

    @ViewBuilder
    private var content: some View {
        switch browser.phase {
        case .loading:
            ProgressView("Checking the Sunshine host…")
        case .unpaired:
            Text("Pair this device with the Sunshine host to choose an app.")
            Button("Pair") { perform(.pair) }
                .buttonStyle(.borderedProminent)
        case .pairing(let pin):
            Text("Enter this PIN in the Sunshine web interface on your host.")
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: pin)
                .font(.system(size: 42, weight: .semibold, design: .monospaced))
                .tracking(5)
                .privacySensitive()
                .accessibilityLabel(Text(verbatim: pin.map(String.init).joined(separator: " ")))
            ProgressView("Waiting for pairing…")
        case .choose(let catalog):
            chooser(catalog)
        case .opening:
            ProgressView("Starting the Sunshine stream…")
        case .failed(let message, let paired):
            Label {
                Text(verbatim: message)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Retry") { perform(.refresh) }
                    .buttonStyle(.borderedProminent)
                if paired { rePair }
            }
        }
    }

    @ViewBuilder
    private func chooser(_ catalog: SunshineCatalog) -> some View {
        if !catalog.name.isEmpty {
            Text(verbatim: catalog.name).font(.headline)
        }
        if let running = catalog.currentApp {
            Text("An app is running on this host. Resume it or quit it on the host before opening another app.")
                .font(.subheadline)
            Button {
                perform(.open(id: running.id, resume: true))
            } label: {
                Label {
                    Text("Resume \(running.title)")
                } icon: {
                    Image(systemName: "play.fill")
                }
            }
            .buttonStyle(.borderedProminent)
        } else if catalog.apps.isEmpty {
            Text("No apps are available. Add an app in Sunshine and refresh.")
        } else {
            Text("Choose an app").font(.headline)
        }
        if profile.sunshineStream.preferHEVC && !catalog.hevc {
            Text("This host does not offer HEVC. Scrctl will use H.264.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        VStack(spacing: 8) {
            ForEach(catalog.apps) { app in
                if app.id != catalog.currentGame {
                    Button {
                        perform(.open(id: app.id, resume: false))
                    } label: {
                        HStack {
                            Image(systemName: "app")
                            Text(verbatim: app.title).multilineTextAlignment(.leading)
                            Spacer()
                            Image(systemName: "chevron.forward").font(.caption)
                        }
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .disabled(!catalog.allows(id: app.id, resume: false))
                    .accessibilityIdentifier("sunshine.app.\(app.id)")
                }
            }
        }
        Text("Disconnecting leaves the app running on the host.")
            .font(.footnote).foregroundStyle(.secondary)
        HStack {
            Button("Refresh") { perform(.refresh) }
            rePair
        }
        .buttonStyle(.bordered)
        if !catalog.fingerprint.isEmpty {
            DisclosureGroup("Trusted SHA-256 Fingerprint") {
                Text(verbatim: catalog.fingerprint)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.footnote)
        }
    }

    private var rePair: some View {
        Button("Pair Again…") { confirmingPairing = true }
    }
}
