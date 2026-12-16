import ScrctlGuiClient
import ScrctlGuiUI
import SwiftUI

struct MacLibraryView: View {
    let hpRequests: HPLaunchRequests
    @Environment(ConnectionStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(\.openWindow) private var openWindow

    @State private var selection: LibraryDestination? = .section(.nearby)
    @State private var hpLogin: HighPerformanceTarget?
    @State private var hpUnavailable = false
    @State private var selectingViewer = false
    @State private var searchText = ""
    @State private var activeSheet: LibrarySheet?
    #if SCRCTL_XDB
    @State private var xdbDevices: [XdbDevice] = []
    @Environment(\.scenePhase) private var scenePhase
    #endif

    private var nearbyDevices: [NearbyLibraryDevice] {
        #if SCRCTL_XDB
        guard settings.settings.discoverNearby else { return [] }
        return xdbDevices.map { device in
            NearbyLibraryDevice(id: device.id, name: device.name, detail: String(localized: "Screen Mirroring"), symbol: "iphone") {
                openWindow(id: MacSceneID.xdbSession, value: device)
            }
        }
        #else
        return []
        #endif
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationSplitView {
            LibrarySidebar(selection: $selection, additionalNearbyCount: nearbyDevices.count)
                .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
        } detail: {
            detailView
                .navigationTitle(navigationTitle)
                .searchable(text: $searchText, placement: .toolbar, prompt: "Search connections")
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            activeSheet = .quickConnect
                        } label: {
                            Label("Quick Connect", systemImage: "bolt.fill")
                        }
                        .help("Quick Connect (⌘K)")
                    }

                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            activeSheet = .editor(EditorRoute(mode: .create(.custom)))
                        } label: {
                            Label("New Connection", systemImage: "plus")
                        }
                        .help("New Connection")
                    }

                    ToolbarItem(placement: .primaryAction) {
                        SettingsLink {
                            Label("Settings", systemImage: "gearshape")
                        }
                        .help("Settings")
                    }
                }
        }
        .navigationSplitViewStyle(.balanced)
        .focusedSceneValue(
            \.libraryCommands,
            LibraryCommands(quickConnect: { activeSheet = .quickConnect }, openViewer: { selectingViewer = true })
        )
        .alert("Check the Mac account, private IPv4 address and selected tunnel.", isPresented: $hpUnavailable) {
            Button("OK", role: .cancel) {}
        }
        .sheet(item: $hpLogin) { target in
            target.credentialPrompt(onConnect: { password, remember in
                guard hpLogin == target else { return }
                hpLogin = nil
                guard hpRequests.hasWindow(target) || hpRequests.prepare(target, password: password, remember: remember) else {
                    hpUnavailable = true
                    return
                }
                openWindow(id: "mac-high-performance", value: target)
            }, onCancel: { hpLogin = nil })
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .editor(let route):
                ConnectionEditorView(mode: route.mode, defaultGroupID: route.groupID,
                                     allowsMacHighPerformance: HighPerformanceTarget.supported)
                    .environment(store)
                    .environment(settings)
                    .frame(width: 720, height: 620)
            case .quickConnect:
                MacQuickConnect(requests: hpRequests) {
                    QuickConnectView { url in
                        guard let profile = store.resolveLink(url, sharedClipboard: settings.settings.sharedClipboard) else { return }
                        connect(profile)
                    }
                }
                .environment(store)
                .environment(settings)
                .frame(width: 440)
            }
        }
        #if SCRCTL_XDB
        .task(id: settings.settings.discoverNearby && scenePhase == .active) {
            guard settings.settings.discoverNearby && scenePhase == .active else {
                if !settings.settings.discoverNearby { xdbDevices = [] }
                return
            }
            while !Task.isCancelled {
                let devices = (try? await XdbDevice.discover()) ?? []
                guard !Task.isCancelled else { return }
                xdbDevices = devices
                try? await Task.sleep(for: .seconds(10))
            }
        }
        #endif
        .onAppear(perform: autoConnectForTesting)
        .modifier(SpiceFileImport(selecting: $selectingViewer, open: { request in
            MacSessionWindow.prepare(request)
            connect(request.profile)
        }, openLink: { url in
            guard let profile = store.resolveLink(url, sharedClipboard: settings.settings.sharedClipboard) else { return }
            connect(profile)
        }))
    }

    @ViewBuilder
    private var detailView: some View {
        if isSearching {
            LibrarySearchResultsView(
                query: searchText,
                nearbyDevices: nearbyDevices,
                onConnect: { connect($0, observeOnly: $1) },
                onConnectAsGuest: { connect($0, asGuest: true) },
                onEdit: edit,
                onDuplicate: duplicate,
                onDelete: delete
            )
        } else if let destination = selection {
            switch destination {
            case .section(let section):
                LibrarySectionView(
                    section: section,
                    nearbyDevices: section == .nearby ? nearbyDevices : [],
                    onConnect: { connect($0, observeOnly: $1) },
                    onConnectAsGuest: { connect($0, asGuest: true) },
                    onEdit: edit,
                    onDuplicate: duplicate,
                    onDelete: delete,
                    onNewConnection: { activeSheet = .editor(EditorRoute(mode: .create(.custom))) }
                )
            case .group(let groupID):
                LibrarySectionView(
                    section: .custom,
                    groupID: groupID,
                    onConnect: { connect($0, observeOnly: $1) },
                    onConnectAsGuest: { connect($0, asGuest: true) },
                    onEdit: edit,
                    onDuplicate: duplicate,
                    onDelete: delete,
                    onNewConnection: {
                        activeSheet = .editor(EditorRoute(mode: .create(.custom), groupID: groupID))
                    }
                )
            }
        } else {
            ContentUnavailableView(
                "Choose a Library",
                systemImage: "square.grid.2x2",
                description: Text("Select a section in the sidebar to see its connections.")
            )
        }
    }

    private var navigationTitle: String {
        if isSearching { return NSLocalizedString("Search", comment: "Navigation title") }
        switch selection {
        case .section(let section): return section.screenTitle
        case .group(let groupID): return store.group(id: groupID)?.name ?? "Scrctl"
        case nil: return "Scrctl"
        }
    }

    private func connect(_ profile: ConnectionProfile, observeOnly: Bool = false, asGuest: Bool = false) {
        if profile.usesMacHighPerformance {
            let saved = profile.normalized()
            guard !asGuest, saved.isValid, HighPerformanceTarget.supported else {
                hpUnavailable = true
                return
            }
            guard let target = HighPerformanceTarget(profile: saved, store: store, observeOnly: observeOnly) else {
                hpUnavailable = true
                return
            }
            if hpRequests.hasWindow(target) {
                openWindow(id: "mac-high-performance", value: target)
            } else if hpLogin == nil {
                if let password = store.hpPassword(for: saved), hpRequests.prepare(target, password: password) {
                    openWindow(id: "mac-high-performance", value: target)
                } else {
                    hpLogin = target
                }
            }
            return
        }
        openWindow(
            id: MacSceneID.session,
            value: SessionRoute(
                profileID: profile.id,
                observeRequestID: observeOnly ? UUID() : nil,
                guestRequestID: asGuest ? UUID() : nil
            )
        )
    }

    private func autoConnectForTesting() {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["OPENSCREENS_AUTOCONNECT"] == "1",
              let host = ProcessInfo.processInfo.environment["OPENSCREENS_AUTOCONNECT_HOST"],
              let profile = store.connections.first(where: { $0.host == host })
        else { return }
        connect(profile)
        #endif
    }

    private func edit(_ profile: ConnectionProfile) {
        activeSheet = .editor(EditorRoute(mode: .edit(profile)))
    }

    private func duplicate(_ profile: ConnectionProfile) {
        store.duplicate(id: profile.id)
    }

    private func delete(_ profile: ConnectionProfile) {
        store.delete(id: profile.id)
    }
}

private struct EditorRoute: Identifiable {
    let id = UUID()
    let mode: ConnectionEditorMode
    var groupID: UUID?
}

private enum LibrarySheet: Identifiable {
    case editor(EditorRoute)
    case quickConnect

    var id: String {
        switch self {
        case .editor(let route): "editor-\(route.id.uuidString)"
        case .quickConnect: "quick-connect"
        }
    }
}
