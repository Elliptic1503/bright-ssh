import SSHineCore
import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var renaming: (id: UUID, name: String)?
    @State private var dropTarget: AppModel.Section.Kind?
    @FocusState private var isSearching: Bool

    var body: some View {
        @Bindable var model = model
        let sections = model.sections
        List(selection: $model.selection) {
            ForEach(sections) { section in
                Section {
                    ForEach(section.servers) { server in
                        ServerRow(server: server, status: model.status(of: server), isStopped: model.hasStoppedLogin(server),
                                  isPostQuantum: model.keyExchange(of: server)?.isPostQuantum)
                            .draggable(server.id)
                    }
                    // A drop anywhere among a group's rows counts, not only on its title.
                    .dropDestination(for: String.self) { ids, _ in move(ids, to: section.kind) }
                    if section.servers.isEmpty {
                        Text("Drag servers here").font(.callout).foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                            .dropDestination(for: String.self) { ids, _ in move(ids, to: section.kind) }
                    }
                } header: {
                    header(section)
                }
            }
        }
        // A new list once the servers are in. Filling the empty one makes SwiftUI trip over AppKit's table, with a warning.
        .id(model.hasLoaded)
        .contextMenu(forSelectionType: Server.ID.self) { ids in
            if let server = model.server(ids.first) { rowMenu(server) }
        } primaryAction: { ids in
            if let server = model.server(ids.first) { model.connect(to: server) }
        }
        .searchable(text: $model.search, placement: .sidebar, prompt: "Search")
        .searchFocused($isSearching)
        .onChange(of: model.searchFocusRequests) { isSearching = true }
        .overlay { emptyState(sections) }
        .safeAreaBar(edge: .bottom, spacing: 0) { SidebarFooter() }
        .alert("Rename Group", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: Binding(get: { renaming?.name ?? "" }, set: { renaming?.name = $0 }))
            Button("Rename") { if let renaming { model.renameGroup(renaming.id, to: renaming.name) } }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: model.hasLoaded) { model.options.printTiming("Server list visible with \(model.snapshot.servers.count) servers") }
    }

    @ViewBuilder private func emptyState(_ sections: [AppModel.Section]) -> some View {
        if model.hasLoaded, sections.isEmpty {
            if model.search.isEmpty {
                ContentUnavailableView("No Servers Yet", systemImage: "server.rack",
                    description: Text("Servers from known_hosts and your ssh config appear here."))
            } else {
                ContentUnavailableView.search(text: model.search)
            }
        }
    }

    @ViewBuilder private func header(_ section: AppModel.Section) -> some View {
        let title = Text(section.title).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
            .background(dropTarget == section.kind ? AnyShapeStyle(.tint.opacity(0.25)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 5))
        switch section.kind {
        case .group(let id):
            title
                .contextMenu {
                    Button("Rename…") { renaming = (id, section.title) }
                    Button("Delete Group", role: .destructive) { model.deleteGroup(id) }
                }
                .dropDestination(for: String.self) { ids, _ in move(ids, to: section.kind) } isTargeted: { dropTarget = $0 ? section.kind : nil }
        case .ungrouped:
            title.dropDestination(for: String.self) { ids, _ in move(ids, to: section.kind) } isTargeted: { dropTarget = $0 ? section.kind : nil }
        case .hidden:
            title
        }
    }

    @discardableResult private func move(_ ids: [String], to section: AppModel.Section.Kind) -> Bool {
        let group: UUID?
        switch section {
        case .group(let id): group = id
        case .ungrouped: group = nil
        case .hidden: return false
        }
        let known = ids.filter { model.server($0) != nil }
        known.forEach { model.move($0, toGroup: group) }
        return !known.isEmpty
    }

    @ViewBuilder private func rowMenu(_ server: Server) -> some View {
        Button("Connect") { model.connect(to: server) }
        Button("Connect As…") { model.connectAsRequest = server }
        Button("Dashboard") { model.deck.openDashboard(server) }
        Button("Files") { model.deck.openFiles(server) }
        Button("Settings…") { model.settingsRequest = server }
        Button("Set Up a Key…") { model.keyRequest = server }
        Divider()
        Button("Copy ssh Command") { model.copyCommand(for: server) }
        Button("Check Now") { model.checkNow([server]) }.disabled(!model.canCheck(server))
        Toggle("Login Checks", isOn: Binding(get: { model.state.loginChecks.contains(server.id) }, set: { model.setLoginChecks($0, for: server) }))
        Divider()
        Menu("Move to Group") {
            let current = model.state.group(of: server.id)
            ForEach(model.state.groups) { group in
                Button(group.name) { model.move(server.id, toGroup: group.id) }.disabled(group.id == current?.id)
            }
            if !model.state.groups.isEmpty { Divider() }
            Button("New Group…") { model.newGroupRequest = .init(server: server.id) }
            if current != nil { Button("Remove from Group") { model.move(server.id, toGroup: nil) } }
        }
        if model.state.hidden.contains(server.id) {
            Button("Show in List") { model.setHidden(false, server.id) }
        } else {
            Button("Hide") { model.setHidden(true, server.id) }
        }
        if server.origin == .added {
            Button("Remove from List", role: .destructive) { model.forgetAdded(server) }
        }
    }
}

struct ServerRow: View {
    let server: Server
    let status: ServerStatus
    /// Its login checks wait until someone looks at it. The tooltip says why.
    var isStopped = false
    /// Nil if that isn't known.
    var isPostQuantum: Bool?

    var body: some View {
        HStack(spacing: 8) {
            StatusBadge(status: status)
            VStack(alignment: .leading, spacing: 1) {
                Text(server.displayName).lineLimit(1).truncationMode(.middle)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
            if isStopped {
                Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                    .accessibilityLabel("Login checks have stopped")
            }
            if isPostQuantum == false {
                Image(systemName: KeyExchange.classicalSymbol).font(.caption).foregroundStyle(.secondary)
                    .help("Not post-quantum yet")
                    .accessibilityLabel("Not post-quantum yet")
            }
            if let route = server.resolved?.indirectRoute {
                Image(systemName: "arrow.triangle.turn.up.right.diamond").font(.caption).foregroundStyle(.secondary)
                    .help("Reached through \(route)")
                    .accessibilityLabel("Reached through \(route)")
            }
        }
        .padding(.vertical, 1)
        .help(status.explanation)
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String? {
        guard let resolved = server.resolved else { return server.problem == nil ? nil : "Problem in the ssh config" }
        return "\(resolved.user)@\(resolved.endpoint)"
    }
}

struct SidebarFooter: View {
    @Environment(AppModel.self) private var model
    @State private var explainsHashes = false

    var body: some View {
        let snapshot = model.snapshot
        let matched = snapshot.hashedTotal - snapshot.hashedUnmatched
        VStack(alignment: .leading, spacing: 6) {
            ForEach(snapshot.problems, id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).lineLimit(4).textSelection(.enabled)
            }
            if let warning { SettingsLink { Label(warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }.buttonStyle(.plain) }
            if snapshot.hashedUnmatched > 0 {
                Button { explainsHashes = true } label: {
                    Label("\(snapshot.hashedUnmatched) hashed \(snapshot.hashedUnmatched == 1 ? "entry" : "entries") not shown", systemImage: "number")
                }
                .buttonStyle(.plain)
                .popover(isPresented: $explainsHashes) {
                    Text("""
                    known_hosts has \(snapshot.hashedTotal) hashed \(snapshot.hashedTotal == 1 ? "entry" : "entries"). ssh scrambled the names in them on purpose, \
                    so they can't be listed.\(matched > 0 ? " \(matched) matched servers you already have here." : "")

                    Add a server with Quick Connect and its hashed keys will be recognised.
                    """).frame(width: 300).padding()
                }
            }
            if model.hiddenCount > 0 {
                Button { model.showsHidden.toggle() } label: {
                    Label(model.showsHidden ? "Hide hidden servers" : "\(model.hiddenCount) hidden", systemImage: model.showsHidden ? "eye.slash" : "eye")
                }
                .buttonStyle(.plain)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, snapshot.problems.isEmpty && snapshot.hashedUnmatched == 0 && model.hiddenCount == 0 && warning == nil ? 0 : 8)
    }

    /// Another tool, or someone, has moved or removed the line that makes ssh follow the app's settings.
    private var warning: String? {
        switch model.snapshot.sharedStatus {
        case .active: nil
        case .notFirst(_, _, .some): "ssh is ignoring your saved settings for most servers"
        case .notFirst: "Something in your ssh config now comes before SSHine's settings"
        case .notSetUp: model.snapshot.appConfig.blocks.isEmpty ? nil : "ssh isn't using your saved settings"
        }
    }
}
