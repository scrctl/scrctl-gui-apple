import ScrctlGuiClient
import ScrctlGuiUI
import SwiftUI

struct MacSessionWindow: View {
    let route: SessionRoute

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
                .background(SessionWindowCloseGuard(model: model))
                .navigationTitle(model.profile.name)
                .navigationSubtitle(model.profile.endpoint)
                .focusedSceneValue(\.sessionCommands, commands(for: model))
            } else if store.connection(id: route.profileID) != nil {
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
    }

    private func createModelIfNeeded() {
        guard model == nil, let profile = store.connection(id: route.profileID) else { return }
        model = SessionViewModel(
            profile: profile.forSession(observeOnly: route.observeRequestID != nil),
            service: UniFfiSessionService { [settings] in settings.settings.videoDecoding },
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
