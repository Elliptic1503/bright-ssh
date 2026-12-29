import BrightCore
import SwiftUI

struct MainView: View {
    @Environment(AppModel.self) private var model
    @State private var newGroupName = ""

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView().navigationSplitViewColumnWidth(min: 220, ideal: 270, max: 420)
        } detail: {
            if let server = model.server(model.selection) {
                ServerDetailView(server: server).id(server.id)
            } else {
                ContentUnavailableView {
                    Label("No Server Selected", systemImage: "sun.max")
                } description: {
                    Text("Choose a server, or press ⌘K and type user@host to connect to a new one.")
                }
            }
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
        .alert("Bright SSH", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } }),
               presenting: model.errorMessage) { _ in Button("OK") {} } message: { Text($0) }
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
