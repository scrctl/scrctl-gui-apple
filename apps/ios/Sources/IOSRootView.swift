import ScrctlGuiClient
import ScrctlGuiUI
import SwiftUI

struct IOSRootView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(SettingsStore.self) private var settings
    @Environment(ConnectionStore.self) private var store
    @Environment(\.openWindow) private var openWindow

    @State private var selectingViewer = false
    @State private var viewer: SpiceFileRequest?
    @State private var activeSession: IOSLibrarySession?

    var body: some View {
        // Keep the presenter above the adaptive library. Rotating the device or
        // resizing a split view must not tear down a negotiated stream.
        ZStack {
            if horizontalSizeClass == .regular {
                IPadLibraryView(selectingViewer: $selectingViewer, activeSession: $activeSession)
            } else {
                PhoneLibraryView(selectingViewer: $selectingViewer, activeSession: $activeSession)
            }
        }
        .fullScreenCover(item: $activeSession) { session in
            IOSSessionPresenter(
                profile: session.profile, store: store, settings: settings, asGuest: session.asGuest
            )
        }
        .fullScreenCover(item: $viewer) { request in
            IOSSessionPresenter(profile: request.profile, store: store, settings: settings, viewer: request)
        }
        .modifier(SpiceFileImport(selecting: $selectingViewer, open: { viewer = $0 }, openLink: openLink))
    }

    private func openLink(_ url: URL) {
        guard let profile = store.resolveLink(url, sharedClipboard: settings.settings.sharedClipboard) else { return }
        if horizontalSizeClass == .regular {
            openWindow(id: IOSSessionScene.id, value: profile.id)
        } else {
            activeSession = IOSLibrarySession(profile: profile, asGuest: false)
        }
    }
}

struct IOSLibrarySession: Identifiable {
    let profile: ConnectionProfile
    let asGuest: Bool
    var id: UUID { profile.id }
}

@MainActor
private func sessionModel(
    for profile: ConnectionProfile, store: ConnectionStore, settings: SettingsStore,
    asGuest: Bool = false, viewer: SpiceFileRequest? = nil
) -> SessionViewModel {
    if profile.usesSunshine {
        return SessionViewModel(
            profile: profile, service: SunshineService(profile: profile, store: store),
            connectionStore: store
        )
    }
    if profile.usesMacHighPerformance {
        let target = profile
        return SessionViewModel(
            profile: target, service: MobileHPService(profile: target, store: store),
            connectionStore: store, initialHPPassword: store.hpPassword(for: target)
        )
    }
    return SessionViewModel(
        profile: profile,
        service: UniFfiSessionService(viewer: viewer) { settings.settings.videoDecoding },
        connectionStore: store, initialMacSessionChoice: asGuest ? .guest : nil
    )
}

struct IOSSessionPresenter: View {
    @Environment(\.dismiss) private var dismiss

    private let profile: ConnectionProfile
    @State private var model: SessionViewModel

    init(profile: ConnectionProfile, store: ConnectionStore, settings: SettingsStore, asGuest: Bool = false, viewer: SpiceFileRequest? = nil) {
        self.profile = profile
        _model = State(initialValue: sessionModel(
            for: profile, store: store, settings: settings, asGuest: asGuest, viewer: viewer
        ))
    }

    var body: some View {
        SessionScreen(model: model) {
            dismiss()
        }
    }
}

enum IOSSessionScene {
    static let id = "session"
}

/// Session hosted in its own iPad window, dismissed with the window controls.
struct IOSSessionWindow: View {
    @Environment(\.dismissWindow) private var dismissWindow

    @Environment(ConnectionStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    let profile: ConnectionProfile?
    @State private var model: SessionViewModel?

    var body: some View {
        Group {
            if let model {
                SessionScreen(model: model) { dismissWindow() }
            } else if profile == nil {
                ContentUnavailableView {
                    Label("Connection Not Found", systemImage: "questionmark.folder")
                } description: {
                    Text("This connection was removed from the library.")
                }
            } else {
                ProgressView()
            }
        }
        .onChange(of: profile?.id, initial: true) {
            // A Bonjour advertisement can disappear without ending the session.
            if let profile, model?.profile.id != profile.id {
                model = sessionModel(for: profile, store: store, settings: settings)
            }
        }
    }
}

enum IOSLibrarySheet: Identifiable {
    case editor(IOSEditorRoute)
    case settings
    case quickConnect

    var id: String {
        switch self {
        case .editor(let route): "editor-\(route.id.uuidString)"
        case .settings: "settings"
        case .quickConnect: "quick-connect"
        }
    }
}
