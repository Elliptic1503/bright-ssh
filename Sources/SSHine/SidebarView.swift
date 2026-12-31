import AppKit
import SSHineCore
import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var renaming: (id: UUID, name: String)?
    @State private var dropTarget: ServerSection.Kind?

    var body: some View {
        Group {
            // Filling a list that's on screen already makes SwiftUI trip over AppKit's table, with a warning.
            if model.hasLoaded { list } else { Color.clear }
        }
        .safeAreaBar(edge: .bottom, spacing: 0) { SidebarWarnings() }
        .alert("Rename Group", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: Binding(get: { renaming?.name ?? "" }, set: { renaming?.name = $0 }))
            Button("Rename") { if let renaming { model.renameGroup(renaming.id, to: renaming.name) } }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: model.hasLoaded) { model.options.printTiming("Server list visible with \(model.snapshot.servers.count) servers") }
    }

    private var list: some View {
        List(selection: selection) {
            Label("Overview", systemImage: "sun.max").badge(attentionCount).tag(AppModel.Page.overview)
                .help("What needs attention (⇧⌘H)")
            ForEach(model.sections) { section in
                Section {
                    ForEach(section.servers) { server in
                        ServerRow(server: server).tag(AppModel.Page.server(server.id)).draggable(server.id)
                    }
                    .dropDestination(for: String.self) { ids, index in
                        move(ids, to: section.kind, before: section.servers.indices.contains(index) ? section.servers[index].id : nil)
                    }
                    if section.servers.isEmpty {
                        Text("Drag servers here").foregroundStyle(.quiet)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                            .dropDestination(for: String.self) { ids, _ in move(ids, to: section.kind) }
                    }
                } header: { header(section) }
            }
        }
        .contextMenu(forSelectionType: AppModel.Page.self) { pages in
            if case .server(let id) = pages.first, let server = model.server(id) { ServerMenu(server: server) }
        } primaryAction: { pages in
            if case .server(let id) = pages.first, let server = model.server(id) { model.open(server) } else { model.showOverview() }
        }
        .onKeyPress(.escape) { returnToTerminal() }
    }

    /// A click on an open server goes to its terminal, keyboard and all. The arrow keys only show it, or the next
    /// one pressed would end up in the shell.
    private var selection: Binding<AppModel.Page?> {
        Binding { model.shown } set: { page in
            guard let page, page != model.shown else { return }
            let isClick = NSApp.currentEvent.map { [.leftMouseDown, .leftMouseUp].contains($0.type) } ?? false
            model.show(page, takesKeyboard: isClick)
        }
    }

    private var attentionCount: Int { model.visibleServers.count { !model.concerns(of: $0).isEmpty } }

    private func returnToTerminal() -> KeyPress.Result {
        guard model.deck.pane != nil else { return .ignored }
        model.deck.show(model.deck.selected)
        return .handled
    }

    // MARK: Groups

    @ViewBuilder private func header(_ section: ServerSection) -> some View {
        let title = Text(section.title).foregroundStyle(.quiet).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
            .background(dropTarget == section.kind ? AnyShapeStyle(.tint.opacity(0.25)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: Radius.small))
        switch section.kind {
        case .group(let id):
            title
                .contextMenu {
                    Button("Rename…") { renaming = (id, section.title) }
                    Button("Move Up") { model.moveGroup(id, by: -1) }.disabled(model.state.groups.first?.id == id)
                    Button("Move Down") { model.moveGroup(id, by: 1) }.disabled(model.state.groups.last?.id == id)
                    Divider()
                    Button("Delete Group", role: .destructive) { model.deleteGroup(id) }
                }
                .dropDestination(for: String.self) { ids, _ in move(ids, to: section.kind) } isTargeted: { dropTarget = $0 ? section.kind : nil }
        case .pinned, .others:
            title.dropDestination(for: String.self) { ids, _ in move(ids, to: section.kind) } isTargeted: { dropTarget = $0 ? section.kind : nil }
        case .hidden: title
        }
    }

    @discardableResult private func move(_ ids: [String], to section: ServerSection.Kind, before next: Server.ID? = nil) -> Bool {
        let known = ids.filter { model.server($0) != nil }
        for id in known {
            switch section {
            case .pinned: model.pin(id, before: next)
            case .group(let group): model.move(id, toGroup: group, before: next)
            case .others: model.move(id, toGroup: nil)
            case .hidden: return false
            }
        }
        return !known.isEmpty
    }
}

struct ServerRow: View {
    @Environment(AppModel.self) private var model
    let server: Server
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let concerns = model.concerns(of: server), mark = model.mark(of: server, concerns), status = model.status(of: server)
        // The colours are too faint on the grey of a selected row.
        let isPlain = prominence == .increased || model.current?.id == server.id
        HStack(spacing: 6) {
            MarkView(mark: mark)
            // A long name needs all the room there is.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Text(server.displayName)
                    if let detail = model.details[server.id] { Text(detail).foregroundStyle(isPlain ? AnyShapeStyle(.primary.opacity(0.85)) : AnyShapeStyle(.quiet)) }
                }
                Text(server.displayName).truncationMode(.middle)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            if let concern = concerns.first {
                Text(label(concern)).font(.callout).foregroundStyle(isPlain ? AnyShapeStyle(.primary) : AnyShapeStyle(concern.kind.colour))
                    .fixedSize()
            } else if model.keyExchange(of: server)?.isPostQuantum == false {
                Image(systemName: KeyExchange.classicalSymbol).font(.caption).foregroundStyle(.quiet).accessibilityLabel("Not post-quantum yet")
            }
        }
        .help(help(status, concerns))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(server.displayName)
        .accessibilityValue((concerns.isEmpty ? [mark.title] : concerns.map(\.kind.title)).joined(separator: ", "))
    }

    private func label(_ concern: Concern) -> String {
        guard concern.kind == .diskNearlyFull, let disk = model.state.fullDisks[server.id] else { return concern.kind.short }
        return "Disk \(disk.space.fraction.formatted(.percent.precision(.fractionLength(0))))"
    }

    private func help(_ status: ServerStatus, _ concerns: [Concern]) -> String {
        let login = server.resolved.map { "\($0.user)@\($0.endpoint)" + ($0.indirectRoute.map { ", through \($0)" } ?? "") }
        let others = concerns.filter { $0.reason != status.evidence }.map { "\($0.kind.title). \($0.reason)" }
        let exchange = model.keyExchange(of: server)?.isPostQuantum == false ? "Its connections aren't post-quantum yet." : nil
        return ([login, status.explanation] + others + [exchange]).compactMap { $0 }.joined(separator: "\n\n")
    }
}

extension ServerStatus {
    /// The evidence and when it was gathered.
    var explanation: String { summary + (also.map { "\n\n\($0.text)" + When.sentence($0.date) } ?? "") }
    var summary: String { "\(title). \(evidence)" + When.sentence(checkedAt) }

    var title: String {
        switch state {
        case .online: "Online"
        case .offline: "Offline"
        case .rebootNeeded: "Reboot needed"
        case .unknown: "Unknown"
        }
    }
}

/// Everything that can be done with a server, for wherever one is shown.
struct ServerMenu: View {
    @Environment(AppModel.self) private var model
    let server: Server

    var body: some View {
        Button("Open Terminal") { model.open(server) }
        Button("Open in New Tab") { model.connect(to: server) }
        Button("Open in Split") { model.connect(to: server, inSplit: true) }.disabled(model.deck.pane == nil)
        Button("Connect As…") { model.connectAsRequest = server }
        Button("Files") { model.openFiles(server) }
        Divider()
        Button("Server Settings…") { model.editSettings(of: server) }
        Button("Set Up Key…") { model.keyRequest = server }
        Button("Compare Host Keys…") { model.compareRequest = server }.disabled(server.resolved == nil)
        Button("Copy ssh Command") { model.copyCommand(for: server) }
        Divider()
        Button("Check Now") { model.checkNow([server]) }.disabled(!model.canCheck(server))
        Toggle("Login Checks", isOn: Binding(get: { model.state.loginChecks.contains(server.id) }, set: { model.setLoginChecks($0, for: server) }))
        Divider()
        if model.state.pinned.contains(server.id) { Button("Unpin") { model.unpin(server.id) } } else { Button("Pin") { model.pin(server.id) } }
        Menu("Move to Group") {
            let current = model.state.group(of: server.id)
            ForEach(model.state.groups) { group in
                Button(group.name) { model.move(server.id, toGroup: group.id) }.disabled(group.id == current?.id)
            }
            if !model.state.groups.isEmpty { Divider() }
            Button("New Group…") { model.newGroupRequest = .init(server: server.id) }
            if current != nil { Button("Remove from Group") { model.move(server.id, toGroup: nil) } }
        }
        if model.state.hidden.contains(server.id) { Button("Show in List") { model.setHidden(false, server.id) } } else { Button("Hide") { model.setHidden(true, server.id) } }
        if server.origin == .added { Button("Remove from List", role: .destructive) { model.forgetAdded(server) } }
    }
}

/// Something is wrong with the ssh config itself. Nothing at all if it isn't.
private struct SidebarWarnings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let problems = model.snapshot.problems
        if !problems.isEmpty || sharedProblem != nil {
            VStack(alignment: .leading, spacing: Space.s) {
                ForEach(problems, id: \.self) { problem in label(problem).textSelection(.enabled) }
                if let sharedProblem { SettingsLink { label(sharedProblem) }.buttonStyle(.plain).help("Open Settings") }
            }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Space.m)
        }
    }

    private func label(_ text: String) -> some View {
        Label { Text(text).lineLimit(4) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.warning) }
    }

    /// Another tool, or someone, has moved or removed the line that makes ssh follow the app's settings.
    private var sharedProblem: String? {
        switch model.snapshot.sharedStatus {
        case .active: nil
        case .notFirst(_, _, .some): "ssh ignores your saved settings for most servers."
        case .notFirst: "Something in your ssh config now comes before SSHine's settings."
        case .notSetUp: model.snapshot.appConfig.blocks.isEmpty ? nil : "ssh isn't using your saved settings."
        }
    }
}
