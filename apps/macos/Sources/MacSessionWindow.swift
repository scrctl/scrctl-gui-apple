import ScrctlGuiClient
import ScrctlGuiUI
import SwiftUI

struct MacSessionWindow: View {
    // Only the random ID is passed to SwiftUI's Codable window route.
    @MainActor private static var pending: [UUID: SpiceFileRequest] = [:]

    @MainActor static func prepare(_ request: SpiceFileRequest) {
        let id = request.id
        pending[id] = request
        Task {
            try? await Task.sleep(for: .seconds(30))
            pending.removeValue(forKey: id)
        }
    }

    let route: SessionRoute
    let hpRequests: HPLaunchRequests
    @State private var openedTarget: HighPerformanceTarget?

    @Environment(ConnectionStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismissWindow) private var dismissWindow

    @State private var model: SessionViewModel?

    var body: some View {
        Group {
            if let model {
                SessionScreen(model: model) {
                    dismissWindow()
                }
                .background(SessionWindowCloseGuard(
                    model: model, profileID: store.connection(id: model.profile.id)?.id
                ))
                .navigationTitle(model.mouseReleaseHint.map { "\(model.profile.name) — \($0)" } ?? model.profile.name)
                .navigationSubtitle(model.profile.endpoint)
                .focusedSceneValue(\.sessionCommands, commands(for: model))
            } else if let id = route.hpRequestID, hpRequests.destination(for: id)?.checkedProfile(store) != nil {
                ProgressView("Opening Session…")
            } else if route.hpRequestID == nil && (Self.pending[route.profileID] != nil ||
                store.connection(id: route.profileID)?.usesMacHighPerformance == false) {
                ProgressView("Opening Session…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "Connection Not Found",
                    systemImage: "questionmark.square.dashed",
                    description: Text("This connection was removed from the library.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 820, minHeight: 560)
        .onAppear(perform: createModelIfNeeded)
        .onDisappear {
            if let openedTarget { hpRequests.didClose(openedTarget) }
            openedTarget = nil
        }
    }

    private func createModelIfNeeded() {
        guard model == nil else { return }
        if let id = route.hpRequestID {
            guard let target = hpRequests.destination(for: id), target.id == route.profileID,
                  var profile = target.checkedProfile(store) else { return }
            hpRequests.didOpen(target)
            openedTarget = target
            let initial = hpRequests.takeLogin(target)
            profile.controls.startInObserveMode = !target.controlOnConnect
            let service = MacPerformanceService(target: target, store: store)
            model = SessionViewModel(profile: profile, service: service, connectionStore: store,
                                     initialHPPassword: initial?.password ?? store.hpPassword(for: profile),
                                     rememberHP: initial?.remember == true)
            return
        }
        let viewer = Self.pending.removeValue(forKey: route.profileID)
        guard let profile = viewer?.profile ?? store.connection(id: route.profileID), !profile.usesMacHighPerformance else { return }
        let launch = profile.forSession(observeOnly: route.observeRequestID != nil)
        if launch.usesSunshine {
            // The route carries only the saved ID and launch mode. Pairing and
            // app selection stay in this window, including on scene restoration.
            model = SessionViewModel(
                profile: launch,
                service: SunshineService(profile: launch, store: store),
                connectionStore: store
            )
            return
        }
        model = SessionViewModel(
            profile: launch,
            service: UniFfiSessionService(viewer: viewer) { [settings] in settings.settings.videoDecoding },
            connectionStore: store,
            initialMacSessionChoice: route.guestRequestID != nil ? .guest : nil
        )
    }

    private func commands(for model: SessionViewModel) -> SessionCommands {
        SessionCommands(
            model: model,
            reconnect: { model.reconnect() },
            disconnect: {
                if !model.requestDisconnectConfirmation() {
                    model.disconnect()
                    dismissWindow()
                }
            },
            takeScreenshot: { model.grabScreenshot() },
            saveScreenshotAs: { model.saveScreenshotAs() },
            showFileTransfers: { model.showsFileTransfers = true },
            toggleToolbar: { model.toggleChrome() },
            toggleObserveMode: { model.toggleObserveMode() },
            setCursorMode: { model.setCursorMode($0) },
            showsToolbar: model.showsChrome,
            isObserving: model.isObserving,
            cursorMode: model.cursorMode,
            isConnected: model.state.isConnected,
            supportsFileTransfer: model.supportsFileTransfer
        )
    }
}
