import ScrctlGuiUI
import SwiftUI

@main
struct OpenScreensIOSApp: App {
    @State private var connections: ConnectionStore
    @State private var settings: SettingsStore
    @State private var sshKeys = SSHKeyVault()
    @State private var lock = AppLock()
    @State private var nearby = NearbyDiscovery()

    init() {
        let settings = SettingsStore()
        _settings = State(initialValue: settings)
        _connections = State(initialValue: ConnectionStore(settings: settings))
    }

    var body: some Scene {
        WindowGroup {
            IOSRootView()
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .appLockLifecycle()
                .nearbyDiscoveryLifecycle()
                .environment(connections)
                .environment(settings)
                .environment(sshKeys)
                .environment(lock)
                .environment(nearby)
                .preferredColorScheme(settings.settings.appearance.colorScheme)
                .tint(Theme.Colors.accent)
        }
        .handlesExternalEvents(matching: ["*"])

        WindowGroup(
            NSLocalizedString("Session", comment: "Session window title"),
            id: IOSSessionScene.id,
            for: UUID.self
        ) { $profileID in
            IOSSessionWindow(profile: profileID.flatMap { connections.connection(id: $0) })
            .appLockLifecycle()
            .environment(connections)
            .environment(settings)
            .environment(sshKeys)
            .environment(lock)
            .preferredColorScheme(settings.settings.appearance.colorScheme)
            .tint(Theme.Colors.accent)
        }
    }
}

enum IOSAppInfo {
    static var version: String {
        infoString("CFBundleShortVersionString") ?? "0.1.0"
    }

    static var buildVersion: String {
        infoString("OpenScreensBuildVersion") ?? version
    }

    private static func infoString(_ key: String) -> String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !value.isEmpty,
              !value.hasPrefix("$(") else { return nil }
        return value
    }
}

struct IOSEditorRoute: Identifiable {
    let id = UUID()
    let mode: ConnectionEditorMode
    var groupID: UUID?
}
