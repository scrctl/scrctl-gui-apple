import ScrctlGuiUI
import SwiftUI

struct PhoneLibraryView: View {
    private enum GroupDialog: Identifiable {
        case create
        case rename(LibraryGroup)

        var id: String {
            switch self {
            case .create: "create"
            case .rename(let group): group.id.uuidString
            }
        }

        var isRename: Bool {
            if case .rename = self { return true }
            return false
        }
    }

    @Environment(ConnectionStore.self) private var store
    @Environment(SettingsStore.self) private var settings

    @State private var tab: PhoneTab = .library
    @State private var isReordering = false
    @State private var searchText = ""
    @State private var activeSheet: IOSLibrarySheet?
    @State private var activeSession: IOSLibrarySession?
    @State private var selectedGroupID: UUID?
    @State private var groupDialog: GroupDialog?
    @State private var groupName = ""
    @State private var pendingGroupDeletion: LibraryGroup?
    @Binding var selectingViewer: Bool
    @State private var pendingViewerPicker = false
    @State private var pendingQuickConnect: URL?
    @State private var pendingMac: ConnectionProfile?

    var body: some View {
        tabs
        .background(Color(uiColor: .systemBackground))
        .onChange(of: tab) { _, newTab in
            if newTab != .library {
                isReordering = false
            }
        }
        .sheet(item: $activeSheet, onDismiss: connectPendingLink) { sheet in
            switch sheet {
            case .editor(let route):
                ConnectionEditorView(mode: route.mode, defaultGroupID: route.groupID, allowsMacHighPerformance: true)
                    .environment(store)
                    .environment(settings)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            case .settings:
                SettingsSheet(appVersion: IOSAppInfo.version, buildVersion: IOSAppInfo.buildVersion)
                    .environment(store)
                    .environment(settings)
            case .quickConnect:
                QuickConnectView(onOpenSpice: { pendingViewerPicker = true }, onMobileMac: { pendingMac = $0 }) { url in
                    pendingQuickConnect = url
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
        }
        .fullScreenCover(item: $activeSession) { session in
            IOSSessionPresenter(
                profile: session.profile, store: store, settings: settings, asGuest: session.asGuest
            )
                .environment(settings)
        }
        .alert(
            groupDialog?.isRename == true
                ? NSLocalizedString("Rename Group", comment: "Group dialog title")
                : NSLocalizedString("New Group", comment: "Group dialog title"),
            isPresented: groupDialogBinding
        ) {
            TextField("Group Name", text: $groupName)
            Button("Save") {
                commitGroupDialog()
            }
            Button("Cancel", role: .cancel) {
                groupDialog = nil
            }
        }
        .confirmationDialog(
            "Delete Group?",
            isPresented: groupDeletionBinding,
            titleVisibility: .visible,
            presenting: pendingGroupDeletion
        ) { group in
            Button("Delete", role: .destructive) {
                if selectedGroupID == group.id {
                    selectedGroupID = nil
                }
                store.deleteGroup(id: group.id)
                pendingGroupDeletion = nil
            }
            Button("Cancel", role: .cancel) {
                pendingGroupDeletion = nil
            }
        } message: { _ in
            Text("Connections in this group stay in the library.")
        }
    }

    @ViewBuilder
    private var tabs: some View {
        if #available(iOS 18, *) {
            modernTabs
        } else {
            TabView(selection: $tab) {
                ForEach(PhoneTab.allCases, id: \.self) { section in
                    tabContent(section)
                        .tabItem { Label(section.title, systemImage: section.systemImage) }
                        .tag(section)
                        .badge(section == .nearby ? store.count(in: .nearby) : 0)
                }
            }
        }
    }

    @available(iOS 18, *)
    private var modernTabs: some View {
        TabView(selection: $tab) {
            Tab(PhoneTab.nearby.title, systemImage: PhoneTab.nearby.systemImage, value: PhoneTab.nearby) {
                tabContent(.nearby)
            }
            .badge(store.count(in: .nearby))

            Tab(PhoneTab.library.title, systemImage: PhoneTab.library.systemImage, value: PhoneTab.library) {
                tabContent(.library)
            }

            Tab(PhoneTab.search.title, systemImage: PhoneTab.search.systemImage, value: PhoneTab.search, role: .search) {
                tabContent(.search)
            }
        }
    }

    private func tabContent(_ section: PhoneTab) -> some View {
        NavigationStack {
            Group {
                switch section {
                case .nearby:
                    sectionContent(.nearby)
                case .library:
                    libraryContent
                case .search:
                    LibrarySearchResultsView(
                        query: searchText,
                        layout: settings.settings.libraryLayout,
                        onConnect: { openSession($0, observeOnly: $1) },
                        onConnectAsGuest: { openSession($0, asGuest: true) },
                        onEdit: edit,
                        onDuplicate: duplicate,
                        onDelete: delete
                    )
                    .searchable(text: $searchText, prompt: "Search connections")
                }
            }
            .navigationTitle(section == .library ? libraryTitle : section.screenTitle)
            .toolbar { libraryToolbar(groupID: section == .library ? effectiveGroupID : nil) }
        }
    }

    private var groupDialogBinding: Binding<Bool> {
        Binding(
            get: { groupDialog != nil },
            set: { presented in
                if !presented { groupDialog = nil }
            }
        )
    }

    private var groupDeletionBinding: Binding<Bool> {
        Binding(
            get: { pendingGroupDeletion != nil },
            set: { presented in
                if !presented { pendingGroupDeletion = nil }
            }
        )
    }

    private func commitGroupDialog() {
        switch groupDialog {
        case .create:
            store.addGroup(name: groupName)
        case .rename(let group):
            store.renameGroup(id: group.id, to: groupName)
        case nil:
            break
        }
        groupDialog = nil
    }

    private var effectiveGroupID: UUID? {
        guard let selectedGroupID, store.group(id: selectedGroupID) != nil else {
            return nil
        }
        return selectedGroupID
    }

    @ViewBuilder
    private var libraryContent: some View {
        VStack(spacing: 0) {
            groupChips
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 4)

            if let groupID = effectiveGroupID {
                LibrarySectionView(
                    section: .custom,
                    groupID: groupID,
                    layout: settings.settings.libraryLayout,
                    reordering: isReordering,
                    onConnect: { openSession($0, observeOnly: $1) },
                    onConnectAsGuest: { openSession($0, asGuest: true) },
                    onEdit: edit,
                    onDuplicate: duplicate,
                    onDelete: delete,
                    onNewConnection: {
                        activeSheet = .editor(
                            IOSEditorRoute(mode: .create(.custom), groupID: groupID)
                        )
                    }
                )
            } else {
                sectionContent(.custom, reordering: isReordering)
            }
        }
    }

    private var libraryTitle: String {
        if let id = effectiveGroupID, let group = store.group(id: id) {
            return group.name
        }
        return PhoneTab.library.screenTitle
    }

    @ToolbarContentBuilder
    private func libraryToolbar(groupID: UUID?) -> some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if isReordering {
                Button("Done") {
                    isReordering = false
                }
            } else {
                Button {
                    activeSheet = .quickConnect
                } label: {
                    Image(systemName: "bolt.fill")
                }
                .accessibilityLabel("Quick Connect")

                libraryViewMenu

                Button {
                    activeSheet = .editor(IOSEditorRoute(mode: .create(.custom), groupID: groupID))
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("New Connection")

                Menu {
                    Button {
                        activeSheet = .settings
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }

                    Button {
                        groupName = ""
                        groupDialog = .create
                    } label: {
                        Label("New Group", systemImage: "folder.badge.plus")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("More")
            }
        }
    }

    private var libraryViewMenu: some View {
        Menu {
            Section {
                Toggle(isOn: layoutOption(.grid)) {
                    Label(LibraryLayout.grid.title, systemImage: LibraryLayout.grid.systemImage)
                }
                Toggle(isOn: layoutOption(.list)) {
                    Label(LibraryLayout.list.title, systemImage: LibraryLayout.list.systemImage)
                }
            }

            Section {
                Toggle(isOn: sortOption(.name)) {
                    Text(LibrarySortOrder.name.title)
                }
                Toggle(isOn: sortOption(.lastConnected)) {
                    Text(LibrarySortOrder.lastConnected.title)
                }
                Toggle(isOn: sortOption(.connectionCount)) {
                    Text(LibrarySortOrder.connectionCount.title)
                }
            }

            Section {
                Button {
                    tab = .library
                    settings.settings.librarySort = .manual
                    settings.settings.libraryLayout = .list
                    isReordering = true
                } label: {
                    Label(
                        LibrarySortOrder.manual.title,
                        systemImage: "cursorarrow.and.square.on.square.dashed"
                    )
                }
            }
        } label: {
            Image(systemName: "square.grid.2x2")
        }
        .accessibilityLabel("View Options")
    }

    private func layoutOption(_ layout: LibraryLayout) -> Binding<Bool> {
        Binding(
            get: { settings.settings.libraryLayout == layout },
            set: { selected in
                if selected {
                    settings.settings.libraryLayout = layout
                }
            }
        )
    }

    private func sortOption(_ order: LibrarySortOrder) -> Binding<Bool> {
        Binding(
            get: { settings.settings.librarySort == order },
            set: { selected in
                if selected {
                    settings.settings.librarySort = order
                }
            }
        )
    }

    private var groupChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip(
                    NSLocalizedString("All", comment: "All library groups"),
                    selected: effectiveGroupID == nil
                ) {
                    selectedGroupID = nil
                }

                ForEach(store.groups) { group in
                    chip(group.name, selected: effectiveGroupID == group.id) {
                        selectedGroupID = group.id
                    }
                    .contextMenu {
                        Button {
                            groupName = group.name
                            groupDialog = .rename(group)
                        } label: {
                            Label("Rename…", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            pendingGroupDeletion = group
                        } label: {
                            Label("Delete…", systemImage: "trash")
                        }
                    }
                }

                Button {
                    groupName = ""
                    groupDialog = .create
                } label: {
                    Label("New Group", systemImage: "folder.badge.plus")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
            }
        }
        .scrollClipDisabled()
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { selected }, set: { _ in action() }))
            .toggleStyle(.button)
            .lineLimit(1)
    }

    private func sectionContent(_ section: LibrarySection, reordering: Bool = false) -> some View {
        LibrarySectionView(
            section: section,
            layout: settings.settings.libraryLayout,
            reordering: reordering,
            onConnect: { openSession($0, observeOnly: $1) },
            onConnectAsGuest: { openSession($0, asGuest: true) },
            onEdit: edit,
            onDuplicate: duplicate,
            onDelete: delete,
            onNewConnection: {
                activeSheet = .editor(IOSEditorRoute(mode: .create(.custom)))
            }
        )
    }

    private func openSession(_ profile: ConnectionProfile, observeOnly: Bool = false, asGuest: Bool = false) {
        activeSession = IOSLibrarySession(profile: profile.forSession(observeOnly: observeOnly), asGuest: asGuest)
    }

    private func connectPendingLink() {
        // Present the file picker only when Quick Connect has finished dismissing.
        if pendingViewerPicker {
            pendingViewerPicker = false
            selectingViewer = true
            return
        }
        if let profile = pendingMac {
            pendingMac = nil
            openSession(profile)
            return
        }
        guard let url = pendingQuickConnect else { return }
        pendingQuickConnect = nil
        guard let profile = store.resolveLink(url, sharedClipboard: settings.settings.sharedClipboard) else { return }
        openSession(profile)
    }

    private func edit(_ profile: ConnectionProfile) {
        activeSheet = .editor(IOSEditorRoute(mode: .edit(profile)))
    }

    private func duplicate(_ profile: ConnectionProfile) {
        store.duplicate(id: profile.id)
    }

    private func delete(_ profile: ConnectionProfile) {
        store.delete(id: profile.id)
    }
}

enum PhoneTab: String, CaseIterable, Identifiable {
    case nearby
    case library
    case search

    var id: String { rawValue }

    var title: String {
        switch self {
        case .nearby: NSLocalizedString("Nearby", comment: "Library tab")
        case .library: NSLocalizedString("Library", comment: "Library tab")
        case .search: NSLocalizedString("Search", comment: "Library tab")
        }
    }

    var screenTitle: String {
        switch self {
        case .library: NSLocalizedString("All Connections", comment: "Library pane title")
        default: title
        }
    }

    var systemImage: String {
        switch self {
        case .nearby: "dot.radiowaves.left.and.right"
        case .library: "square.grid.2x2"
        case .search: "magnifyingglass"
        }
    }
}

