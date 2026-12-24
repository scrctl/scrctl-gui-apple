import ScrctlGuiCore
import SwiftUI

struct GestureControls: View {
    @AppStorage(GestureMotion.speedKey) private var scrollSpeed = "normal"
    @AppStorage(GestureMotion.accelerationKey) private var accelerateScroll = true
    @AppStorage(GestureMotion.pointerSpeedKey) private var pointerSpeed = "normal"
    @AppStorage(GestureMotion.pointerAccelerationKey) private var acceleratePointer = false

    private func speed(_ title: LocalizedStringKey, _ selection: Binding<String>) -> some View {
        Picker(title, selection: selection) {
            Text("Slow").tag("slow")
            Text("Standard").tag("normal")
            Text("Fast").tag("fast")
        }
    }

    var body: some View {
        Group {
            speed("Pointer speed", $pointerSpeed)
            Toggle("Pointer acceleration", isOn: $acceleratePointer)
            speed("Two-finger scrolling", $scrollSpeed)
            Toggle("Accelerate fast swipes", isOn: $accelerateScroll)
        }
    }

    static var scope: Text {
        #if os(macOS)
        Text("Applies across sessions on this Mac. Pointer settings affect captured relative motion only.")
        #else
        Text("Applies across sessions on this device. Pointer settings affect trackpad movement only.")
        #endif
    }
}

/// Settings form shared by the macOS Settings scene and the iOS settings sheet.
public struct SettingsView: View {
    @Environment(SettingsStore.self) private var settings
    #if DEBUG
    @Environment(ConnectionStore.self) private var connections
    #endif

    private let appVersion: String
    private let buildVersion: String?
    #if DEBUG
    @State private var confirmingRestore = false
    #endif

    @State private var managingTunnels = false
    @State private var editingToolbar = false
    #if os(macOS)
    @State private var managingSshKeys = false
    @AppStorage(MouseReleaseKey.preference) private var mouseReleaseKey = MouseReleaseKey.fallback
    #endif

    public init(appVersion: String = "1.0", buildVersion: String? = nil) {
        self.appVersion = appVersion
        self.buildVersion = buildVersion
    }

    public var body: some View {
        @Bindable var settings = settings

        Form {
            Section {
                Picker("Theme", selection: $settings.settings.appearance) {
                    ForEach(AppAppearance.allCases) { appearance in
                        Text(appearance.title).tag(appearance)
                    }
                }

                Picker("Library Tile Size", selection: $settings.settings.tileDensity) {
                    ForEach(TileDensity.allCases) { density in
                        Text(density.title).tag(density)
                    }
                }

                Toggle("Show Last Session Preview", isOn: $settings.settings.showSessionPreviews)

                Picker("Sort Connections", selection: $settings.settings.librarySort) {
                    ForEach(LibrarySortOrder.allCases) { order in
                        Text(order.title).tag(order)
                    }
                }
            } header: {
                Text("Appearance")
            } footer: {
                if settings.settings.librarySort == .manual {
                    Text("Long-press a connection and choose Move Up or Move Down to arrange it.")
                }
            }

            Section {
                #if os(iOS)
                Picker("Cursor Mode", selection: $settings.settings.defaultCursorMode) {
                    ForEach(CursorMode.allCases) { mode in
                        Label(mode.title, systemImage: mode.systemImage).tag(mode)
                    }
                }

                #endif
                Toggle("Use Shared Clipboard", isOn: $settings.settings.sharedClipboard)
                Toggle("Reconnect Automatically", isOn: $settings.settings.autoReconnect)
                Toggle("Confirm Before Disconnecting", isOn: $settings.settings.confirmDisconnect)
            } header: {
                Text("Session Defaults")
            } footer: {
                Text("Defaults apply to new connections. Existing connections keep their own settings.")
            }

            Section {
                GestureControls()
            } header: {
                Text("Controls")
            } footer: {
                GestureControls.scope
            }

            Section {
                if AppleDctDecoding.hardwareAvailable {
                    Picker("Video Decoding", selection: $settings.settings.videoDecoding) {
                        Text("Software").tag(VideoDecoding.software)
                        Text("Hardware (Metal)").tag(VideoDecoding.hardware)
                    }
                } else {
                    LabeledContent("Video Decoding", value: "Software")
                }
            } header: {
                Text("Performance")
            } footer: {
                if AppleDctDecoding.hardwareAvailable {
                    Text("Applies on the next connection. Metal accelerates eligible Adaptive DCT updates. Other encodings use software decoding.")
                } else {
                    Text("Hardware decoding is unavailable on this device.")
                }
            }

            #if os(macOS)
            Section {
                Picker("Release Mouse", selection: $mouseReleaseKey) {
                    ForEach(MouseReleaseKey.allCases, id: \.self) { key in
                        Text(verbatim: key.title).tag(key)
                    }
                }
            } header: {
                Text("SPICE Mouse")
            } footer: {
                Text("In relative mode, click the remote display to capture the mouse. Press and release the selected key by itself to release it.")
            }
            #endif

            Section {
                #if os(iOS)
                Picker("Toolbar Position", selection: $settings.settings.toolbarDock) {
                    Text("Dock Top").tag(ToolbarDock.top)
                    Text("Dock Bottom").tag(ToolbarDock.bottom)
                    Text("Dock Left").tag(ToolbarDock.left)
                    Text("Dock Right").tag(ToolbarDock.right)
                }
                #endif
                Toggle("Show Toolbar on Launch", isOn: $settings.settings.showToolbarOnLaunch)

                Button {
                    editingToolbar = true
                } label: {
                    Label("Customize Session Toolbar", systemImage: "slider.horizontal.3")
                }
            } header: {
                Text("Toolbar")
            }

            #if os(macOS)
            Section {
                Picker("Update channel", selection: $settings.settings.updateChannel) {
                    ForEach(UpdateChannel.allCases) { channel in
                        Text(channel.title).tag(channel)
                    }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Updates")
            } footer: {
                Text("Release receives stable builds, pre-release includes betas, and snapshot follows development builds. Use Check for Updates in the Scrctl menu.")
            }
            #endif

            Section {
                Button { managingTunnels = true } label: {
                    Label("Tunnels", systemImage: "network")
                }
            }
            #if os(iOS)
            Section {
                if AppLock.isAvailable {
                    Toggle(AppLock.settingTitle, isOn: $settings.settings.requireBiometrics)
                }

                NavigationLink("SSH Keys") {
                    SSHKeyManagerView()
                }
            } header: {
                Text("Security")
            } footer: {
                if AppLock.isAvailable {
                    Text("Scrctl locks when you leave the app. Unlock with \(AppLock.biometryName). Imported SSH keys are kept in the Keychain.")
                } else {
                    Text("Private keys imported for SSH tunnels are kept in the Keychain.")
                }
            }
            #else
            Section("Security") {
                Button("SSH Keys") { managingSshKeys = true }
            }
            #endif

            Section {
                Toggle("Discover Nearby Computers", isOn: $settings.settings.discoverNearby)

                #if DEBUG
                Button("Restore Sample Connections") {
                    confirmingRestore = true
                }
                #endif
            } header: {
                Text("Library")
            } footer: {
                Text("Scrctl uses Bonjour to find computers sharing their screen on your local network. Local network access may be requested the first time.")
            }

            Section {
                LabeledContent("Version", value: buildVersion ?? appVersion)
                LabeledContent("Protocol", value: "RFB (VNC)")
                LabeledContent("Transport", value: NSLocalizedString("Direct connection", comment: "Transport kind"))

                Text("Scrctl is open source software, licensed under AGPL-3.0.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("About")
            }
        }
        .modifier(SettingsFormStyle())
        .navigationTitle("Settings")
        .sheet(isPresented: $managingTunnels) { TunnelManager() }
        .sheet(isPresented: $editingToolbar) {
            NavigationStack {
                SessionToolbarSettings()
            }
        }
        #if os(macOS)
        .sheet(isPresented: $managingSshKeys) {
            NavigationStack {
                SSHKeyManagerView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { managingSshKeys = false }
                        }
                    }
            }
            .frame(minWidth: 540, minHeight: 420)
        }
        #endif
        #if DEBUG
        .confirmationDialog(
            "Restore sample connections?",
            isPresented: $confirmingRestore,
            titleVisibility: .visible
        ) {
            Button("Restore Samples") {
                connections.restoreSamples()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The demo hosts are added to your library again. Existing connections are kept.")
        }
        #endif
    }
}

/// Settings presented as a sheet from the iOS library.
public struct SettingsSheet: View {
    @Environment(\.dismiss) private var dismiss

    private let appVersion: String
    private let buildVersion: String?

    public init(appVersion: String = "1.0", buildVersion: String? = nil) {
        self.appVersion = appVersion
        self.buildVersion = buildVersion
    }

    public var body: some View {
        NavigationStack {
            SettingsView(appVersion: appVersion, buildVersion: buildVersion)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Done") {
                            dismiss()
                        }
                        .fontWeight(.semibold)
                    }
                }
        }
    }
}

private struct SettingsFormStyle: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(macOS)
        content.formStyle(.grouped)
        #else
        content
        #endif
    }
}
