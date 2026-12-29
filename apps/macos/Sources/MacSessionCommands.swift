import ScrctlGuiUI
import SwiftUI

struct SessionCommands {
    let model: SessionViewModel
    let reconnect: @MainActor () -> Void
    let disconnect: @MainActor () -> Void
    let takeScreenshot: @MainActor () -> Void
    let saveScreenshotAs: @MainActor () -> Void
    let showFileTransfers: @MainActor () -> Void
    let toggleToolbar: @MainActor () -> Void
    let toggleObserveMode: @MainActor () -> Void
    let setCursorMode: @MainActor (CursorMode) -> Void

    let showsToolbar: Bool
    let isObserving: Bool
    let cursorMode: CursorMode
    let isConnected: Bool
    let supportsFileTransfer: Bool
}

private struct SessionCommandsKey: FocusedValueKey {
    typealias Value = SessionCommands
}

extension FocusedValues {
    var sessionCommands: SessionCommands? {
        get { self[SessionCommandsKey.self] }
        set { self[SessionCommandsKey.self] = newValue }
    }
}

struct SessionMenuCommands: Commands {
    @FocusedValue(\.sessionCommands) private var session

    private var sunshine: SessionViewModel? {
        guard let model = session?.model, model.profile.usesSunshine else { return nil }
        return model
    }

    var body: some Commands {
        CommandMenu("Session") {
            Button("Reconnect") {
                session?.reconnect()
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(session?.model.canReconnect != true)

            Button("Disconnect") {
                session?.disconnect()
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(session == nil)

            Divider()

            Button("Copy Screenshot") {
                session?.takeScreenshot()
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(session?.isConnected != true)

            Button("Save Screenshot As…") {
                session?.saveScreenshotAs()
            }
            .disabled(session?.isConnected != true)

            if sunshine == nil {
                Button("File Transfers") {
                    session?.showFileTransfers()
                }
                .disabled(session?.supportsFileTransfer != true)
            }

            Toggle("Show Toolbar", isOn: Binding(
                get: { session?.showsToolbar ?? false },
                set: { _ in session?.toggleToolbar() }
            ))
            .keyboardShortcut("t", modifiers: [.command, .option])
            .disabled(session == nil || sunshine?.state.isConnected == false)

            Toggle("Observe Mode", isOn: Binding(
                get: { session?.isObserving ?? false },
                set: { _ in session?.toggleObserveMode() }
            ))
            .keyboardShortcut("o", modifiers: [.command, .option])
            .disabled(session?.model.canToggleObserveMode != true || sunshine?.state.isConnected == false)

            if let session {
                RemoteCommandMenu(model: session.model)
                    .disabled(sunshine?.sunshineAcceptsInput == false)
            }

            if let model = sunshine {
                Toggle("Local Input Method", isOn: Binding(
                    get: { model.sunshineLocalIME },
                    set: { model.setSunshineLocalIME($0) }
                ))
                .disabled(!model.sunshineAcceptsInput)
                Menu("Cursor Mode") {
                    Toggle("Absolute Position", isOn: Binding(
                        get: { model.sunshineMouseAbsolute == true },
                        set: { if $0 { model.setSunshineMouseAbsolute(true) } }
                    ))
                    Toggle("Relative Motion", isOn: Binding(
                        get: { model.sunshineMouseAbsolute == false },
                        set: { if $0 { model.setSunshineMouseAbsolute(false) } }
                    ))
                }
                .disabled(model.sunshineMouseAbsolute == nil)
            } else {
                Menu("Cursor Mode") {
                    ForEach(CursorMode.allCases) { mode in
                        Toggle(mode.title, isOn: Binding(
                            get: { session?.cursorMode == mode },
                            set: { _ in session?.setCursorMode(mode) }
                        ))
                    }
                }
                .disabled(session == nil)
            }
        }
    }
}
