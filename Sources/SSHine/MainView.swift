import SSHineCore
import SwiftUI

struct MainView: View {
    @Environment(AppModel.self) private var model
    @State private var newGroupName = ""
    @State private var detailWidth: CGFloat = 1000

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView().navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 400)
        } detail: {
            VStack(spacing: 0) {
                if model.deck.tabs.count > 1, model.state.showsTabBar { TabBar() }
                if model.deck.broadcast.isOn || model.deck.choice != nil { BroadcastBar() }
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
                    // Always there, whether the tabs are or not.
                    .overlay(alignment: .topTrailing) {
                        Color.clear.frame(width: 120, height: 1).allowsHitTesting(false)
                            .popover(isPresented: $model.showsSnippets, arrowEdge: .bottom) { SnippetsPanel().environment(model) }
                    }
            }
            .navigationTitle(title).navigationSubtitle(subtitle)
            .toolbar { toolbar }
            .inspector(isPresented: Binding(get: { model.state.showsInspector }, set: { model.setShowsInspector($0) })) {
                inspector.inspectorColumnWidth(min: 270, ideal: 300, max: 420)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { detailWidth = $0 }
        }
        .background { TabShortcuts() }
        .overlay { if model.showsOpener { Opener() } }
        .onAppear { model.setWindowOpen(true) }
        .onDisappear { model.setWindowOpen(false) }
        .sheet(item: $model.configRequest) { ConfigChangeSheet(request: $0) }
        .sheet(item: $model.compareRequest) { CompareKeysSheet(server: $0) }
        .sheet(item: $model.keyRequest) { KeySetupSheet(server: $0, model: model) }
        .sheet(item: $model.connectAsRequest) { ConnectAsSheet(server: $0) }
        .sheet(item: $model.snippetRequest) { SnippetSheet(snippet: $0.snippet) }
        .sheet(item: Binding(get: { model.deck.sendRequest }, set: { model.deck.sendRequest = $0 })) { SendSheet(request: $0) }
        .sheet(isPresented: Binding(get: { model.passwordRequest != nil }, set: { if !$0 { model.passwordRequest = nil } })) {
            if let account = model.passwordRequest { PasswordSheet(account: account) }
        }
        .confirmationDialog(closeTitle, isPresented: Binding(get: { model.deck.closeRequest != nil }, set: { if !$0 { model.deck.closeRequest = nil } }),
                            presenting: model.deck.closeRequest) { request in
            Button("Close") { model.deck.perform(request) }.keyboardShortcut(.defaultAction)
        } message: { _ in
            Text(isClosingCopy ? "It's still copying. Files that aren't finished won't be kept." : "Programs running in it will be stopped, unless they run in tmux or screen.")
        }
        .alert("New Group", isPresented: Binding(get: { model.newGroupRequest != nil }, set: { if !$0 { model.newGroupRequest = nil } }),
               presenting: model.newGroupRequest) { request in
            TextField("Name", text: $newGroupName)
            Button("Create") { model.addGroup(named: newGroupName, containing: request.server); newGroupName = "" }
            Button("Cancel", role: .cancel) { newGroupName = "" }
        }
        .alert(model.trouble?.title ?? "", isPresented: Binding(get: { model.trouble != nil }, set: { if !$0 { model.trouble = nil } }),
               presenting: model.trouble) { _ in Button("OK") {} } message: { Text($0.text) }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if let tab = model.deck.tab {
            Group {
                switch tab.content {
                case .terminals: TerminalArea(tab: tab)
                case .files(let browser): FileBrowserView(browser: browser)
                case .waiting(let saved):
                    WaitingPage(name: tab.name ?? "", detail: saved.folder.map { "Files in \($0)" } ?? saved.kind.title) { model.deck.wake(tab.id) }
                }
            }
            .id(tab.id)
        } else if case .server(let id) = model.page, let server = model.server(id) {
            ServerPage(server: server).id(id)
        } else { OverviewView() }
    }

    @ViewBuilder private var inspector: some View {
        if let server = model.current { Inspector(server: server).id(server.id) } else {
            Text("Select a server to see its settings.").foregroundStyle(.quiet).padding(Space.l).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        // Two items, because the toolbar never asks one for its size again.
        if detailWidth < 760 { ToolbarItem { OpenerButton(isShort: true) { model.showOpener() } } } else { ToolbarItem { OpenerButton(isShort: false) { model.showOpener() } } }
        ToolbarSpacer(.fixed)
        ToolbarItem {
            let deck = model.deck
            Menu("Terminal", systemImage: "rectangle.split.2x1") {
                Button("New Tab") { model.newTab() }
                Button("Split Right") { deck.split(.sideBySide) }.disabled(deck.pane == nil)
                Button("Split Down") { deck.split(.stacked) }.disabled(deck.pane == nil)
                Divider()
                Button(deck.broadcast.isOn ? "Stop Broadcast" : "Broadcast…") { deck.toggleBroadcast() }.disabled(deck.panes.isEmpty)
                Button("Snippets…") { model.showsSnippets = true }
            }
            .help("Tabs, splits, broadcast and snippets").accessibilityLabel("Terminal")
        }
        ToolbarItem {
            Button("Live Numbers", systemImage: "chart.xyaxis.line") { model.toggleNumbers() }
                .disabled(model.current == nil).help("Live numbers beside the terminal (⌘B)")
        }
        ToolbarItem {
            Button("Files", systemImage: "folder") { if let server = model.current { model.openFiles(server) } }
                .disabled(model.current == nil).help("Files (⌘E)")
        }
        ToolbarSpacer(.fixed)
        ToolbarItem {
            Button("Inspector", systemImage: "sidebar.right") { model.setShowsInspector(!model.state.showsInspector) }.help("Settings and keys of this server (⌘I)")
        }
    }

    // MARK: Titles

    private var title: String { model.deck.tab.map(model.deck.title) ?? model.current?.displayName ?? "Overview" }

    private var subtitle: String {
        if let panes = model.deck.tab.map(model.deck.panes), panes.count > 1 { return reach(of: panes) }
        if let server = model.current { return model.state.group(of: server.id)?.name ?? "" }
        let count = model.visibleServers.count
        return model.deck.tab != nil || !model.hasLoaded ? "" : count == 1 ? "1 server" : "\(count) servers"
    }

    private var isClosingCopy: Bool {
        guard case .tab(let id) = model.deck.closeRequest else { return false }
        return model.deck.tabs.first { $0.id == id }?.browser?.isBusy == true
    }

    private var closeTitle: String {
        if case .tab = model.deck.closeRequest { return "Close this tab?" }
        return "Close this terminal?"
    }
}
