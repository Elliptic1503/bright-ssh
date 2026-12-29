import SSHineCore
import SwiftUI

struct MainView: View {
    @Environment(AppModel.self) private var model
    @State private var newGroupName = ""

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView().navigationSplitViewColumnWidth(min: 220, ideal: 270, max: 420)
        } detail: {
            VStack(spacing: 0) {
                if !model.deck.tabs.isEmpty { TabBar() }
                if model.deck.broadcast.isOn { BroadcastBanner() }
                if let tab = model.deck.tab {
                    Group {
                        switch tab.content {
                        case .terminals: TerminalArea(tab: tab)
                        case .dashboard(let stats): DashboardView(stats: stats, serverID: tab.serverID)
                        case .files(let browser): FileBrowserView(browser: browser)
                        case .waiting(let saved):
                            WaitingPane(name: tab.name ?? "", detail: saved.folder ?? saved.kind.title, symbol: saved.kind.symbol, action: "open it again") { model.deck.wake(tab.id) }
                        }
                    }
                    .id(tab.id).navigationTitle(tab.name ?? model.deck.pane?.name ?? "SSHine")
                } else {
                    details.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .onAppear { model.setWindowOpen(true) }
        .onDisappear { model.setWindowOpen(false) }
        .onChange(of: model.selection) { if model.selection != nil { model.deck.selected = nil } }
        .sheet(item: $model.settingsRequest) { ServerSettingsSheet(server: $0) }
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
        .toolbar {
            ToolbarItem(placement: .principal) { QuickConnectField() }
            ToolbarItem {
                Button("Check Now", systemImage: "arrow.clockwise") { model.checkAll() }
                    .help("Check every server now (⌘R)")
            }
        }
        .alert("New Group", isPresented: Binding(get: { model.newGroupRequest != nil }, set: { if !$0 { model.newGroupRequest = nil } }),
               presenting: model.newGroupRequest) { request in
            TextField("Name", text: $newGroupName)
            Button("Create") { model.addGroup(named: newGroupName, containing: request.server); newGroupName = "" }
            Button("Cancel", role: .cancel) { newGroupName = "" }
        }
        .alert("SSHine", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } }),
               presenting: model.errorMessage) { _ in Button("OK") {} } message: { Text($0) }
    }
}

extension MainView {
    @ViewBuilder private var details: some View {
        if let server = model.server(model.selection) {
            ServerDetailView(server: server).id(server.id)
        } else {
            ContentUnavailableView {
                Label("No Server Selected", systemImage: "sun.max")
            } description: {
                Text("Double-click a server to connect, or press ⌘K and type user@host to connect to a new one.")
            }
        }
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

struct QuickConnectField: View {
    @Environment(AppModel.self) private var model
    @State private var text = ""
    @State private var problem: String?
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "bolt.horizontal").foregroundStyle(.secondary)
            TextField("Quick connect: user@host:port", text: $text)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .focused($isFocused)
                .onSubmit(submit)
                .onChange(of: text) { problem = nil }
        }
        .padding(.horizontal, 10)
        .frame(minWidth: 200, idealWidth: 280, maxWidth: 340)
        .help("Connect to a server by typing user@host:port (⌘K)")
        .popover(isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } }), arrowEdge: .bottom) {
            Text(problem ?? "").padding(12)
        }
        .onChange(of: model.quickConnectFocusRequests) { isFocused = true }
    }

    private func submit() {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        problem = model.quickConnect(text)
        if problem == nil { text = ""; isFocused = false }
    }
}
