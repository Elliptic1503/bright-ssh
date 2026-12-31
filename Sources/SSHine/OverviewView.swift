import SSHineCore
import SwiftUI

/// What needs attention, and the way back to the servers that are used most.
struct OverviewView: View {
    /// One problem of one server.
    private struct Entry: Identifiable, Hashable {
        struct ID: Hashable { let server: Server.ID, kind: Concern.Kind }
        let id: ID
        let name: String
        let concern: Concern
        let since: Date?
        var isOver = false
    }

    @Environment(AppModel.self) private var model
    @State private var selection: Entry.ID?
    /// What was listed when the pointer came in. Nothing moves away from under it.
    @State private var held: [Entry]?
    @State private var width: CGFloat = 800
    @FocusState private var hasFocus: Bool

    var body: some View {
        let entries = entries
        Group {
            if model.hasLoaded, model.snapshot.servers.isEmpty { NoServers() } else {
                List(selection: $selection) {
                    header(entries).listRowSeparator(.hidden)
                    ForEach(entries) { entry in
                        ConcernRow(concern: entry.concern, since: entry.since, name: entry.name, isOver: entry.isOver, server: model.server(entry.id.server), isNarrow: width < 620)
                            .tag(entry.id)
                            .listRowSeparator(entry.id == entries.first?.id ? .hidden : .automatic, edges: .top)
                            .listRowSeparator(entry.id == entries.last?.id ? .hidden : .automatic, edges: .bottom)
                    }
                    Group { frequent; notes }.listRowSeparator(.hidden)
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .contextMenu(forSelectionType: Entry.ID.self) { ids in
                    if let server = model.server(ids.first?.server) { ServerMenu(server: server) }
                } primaryAction: { ids in
                    if let id = ids.first, let entry = entries.first(where: { $0.id == id }), let server = model.server(id.server), !entry.isOver { model.resolve(entry.concern, of: server) }
                }
                .focused($hasFocus)
                .onKeyPress(.escape) { model.deck.returnToTab() ? .handled : .ignored }
                .onHover { held = $0 ? entries : nil }
                .onChange(of: model.overviewFocusRequests, initial: true) {
                    hasFocus = true
                    if selection == nil { selection = entries.first?.id }
                }
                .frame(maxWidth: 880)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    // MARK: What needs attention

    private var entries: [Entry] {
        let current = model.visibleServers.flatMap { server in
            model.concerns(of: server).map { Entry(id: .init(server: server.id, kind: $0.kind), name: server.displayName, concern: $0, since: model.since($0, server)) }
        }
        .sorted { a, b in
            let kinds = Concern.Kind.allCases
            if a.id.kind != b.id.kind { return kinds.firstIndex(of: a.id.kind)! < kinds.firstIndex(of: b.id.kind)! }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        guard let held else { return current }
        let known = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        return held.map { old in known[old.id] ?? { var old = old; old.isOver = true; return old }() } + current.filter { entry in !held.contains { $0.id == entry.id } }
    }

    private func header(_ entries: [Entry]) -> some View {
        let affected = Set(entries.filter { !$0.isOver }.map(\.id.server)).count
        return HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title(affected)).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(summary(affected)).foregroundStyle(.quiet).fixedSize(horizontal: false, vertical: true)
            }
            .frame(minWidth: 200, alignment: .leading)
            Spacer(minLength: Space.m)
            Button(model.isCheckingAll ? "Checking…" : "Check Now") { model.checkAll() }
                .disabled(model.isCheckingAll || model.state.checkInterval == 0 || !model.hasLoaded).help("Check every server now (⌘R)")
        }
        .padding(.top, Space.l).padding(.bottom, Space.s)
    }

    private func title(_ affected: Int) -> String {
        let count = model.visibleServers.count
        if !model.hasLoaded { return "Reading your ssh config…" }
        if isMacOffline { return "This Mac is offline" }
        if affected > 0 { return affected == 1 ? "1 server needs attention" : "\(affected) servers need attention" }
        if model.state.checkInterval == 0 { return "Online checks are off" }
        if lastCheck == nil { return count == 1 ? "Checking 1 server…" : "Checking \(count) servers…" }
        return count == 1 ? "Your server is fine" : unknown.isEmpty ? "All \(count) servers are fine" : "Nothing needs attention"
    }

    private func summary(_ affected: Int) -> String {
        guard model.hasLoaded else { return " " }
        if isMacOffline { return "There's no network connection, so nothing can be checked. SSHine looks again once there is." }
        if model.state.checkInterval == 0 { return "Turn them on in Settings to see which servers are online." }
        let online = model.visibleServers.count { model.concerns(of: $0).isEmpty && model.status(of: $0).state != .unknown }
        var parts: [String] = []
        if online > 0, affected > 0 || !unknown.isEmpty { parts.append("\(online)\(affected > 0 ? " other" : "")\(affected > 0 && online > 1 ? "s" : "") \(online == 1 ? "is" : "are") online") }
        // A few are worth naming. The list shows the rest.
        if !unknown.isEmpty, lastCheck != nil {
            let names = unknown.count <= 3 ? unknown.map(\.displayName).inWords : "\(unknown.count)"
            parts.append("\(names) \(unknown.count == 1 ? "is" : "are") unknown")
        }
        return ((parts.isEmpty ? "" : parts.joined(separator: ", ") + ".") + When.sentence(lastCheck)).trimmingCharacters(in: .whitespaces)
    }

    private var reports: [CheckReport] { model.visibleServers.compactMap { $0.resolved.flatMap { model.reports[$0.endpoint] } } }
    private var lastCheck: Date? { reports.compactMap(\.checkedAt).max() }
    private var isMacOffline: Bool { reports.contains { $0.outcome == .macOffline } }
    private var unknown: [Server] { model.visibleServers.filter { model.concerns(of: $0).isEmpty && model.status(of: $0).state == .unknown } }

    // MARK: Pinned and recent

    @ViewBuilder private var frequent: some View {
        let recent = model.state.recent, pinned = model.state.pinned, visits = Dictionary(uniqueKeysWithValues: recent.map { ($0.server, $0.date) })
        let used = (pinned + recent.map(\.server)).removingRepeats().compactMap { model.server($0) }.filter { !model.state.hidden.contains($0.id) }.prefix(max(8, pinned.count))
        // Nothing has been used yet, so these are as good as any.
        let servers = used.isEmpty ? model.visibleServers.prefix(8) : used
        let waiting = model.deck.waitingCount
        if waiting > 0 {
            HStack {
                Text(waiting == 1 ? "1 terminal from last time is waiting" : "\(waiting) terminals from last time are waiting").font(.headline)
                Spacer()
                Button(waiting == 1 ? "Reconnect" : "Reconnect All") { model.deck.reconnectAll() }
            }
            .padding(.top, Space.l)
        }
        if !servers.isEmpty {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(used.isEmpty ? "Servers" : pinned.isEmpty ? "Recent" : recent.isEmpty ? "Pinned" : "Pinned and recent").font(.headline).padding(.bottom, Space.xs).accessibilityAddTraits(.isHeader)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Space.l, alignment: .leading), count: width < 620 ? 1 : 2), alignment: .leading, spacing: 2) {
                    ForEach(servers) { server in
                        Button { model.open(server) } label: { FrequentRow(server: server, visit: visits[server.id]) }
                            .buttonStyle(QuietButtonStyle()).contextMenu { ServerMenu(server: server) }
                    }
                }
                // The highlight reaches a little past the text, which should line up with the heading.
                .padding(.horizontal, -Space.s)
            }
            .padding(.top, Space.l)
        }
    }

    /// What isn't in the list, and why.
    @ViewBuilder private var notes: some View {
        let hashed = model.snapshot.hashedUnmatched, hidden = model.snapshot.servers.count - model.visibleServers.count
        if model.hasLoaded, hashed > 0 || hidden > 0 {
            VStack(alignment: .leading, spacing: Space.xs) {
                if hashed > 0 {
                    Text("""
                    \(hashed == 1 ? "1 name in known_hosts is" : "\(hashed) names in known_hosts are") hashed, so \(hashed == 1 ? "it can't" : "they can't") be listed. \
                    Connect to such a server once, and SSHine recognises it.
                    """)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if hidden > 0 {
                    HStack(spacing: Space.xs) {
                        Text(hidden == 1 ? "1 server is hidden." : "\(hidden) servers are hidden.")
                        Button(model.showsHidden ? "Hide Again" : "Show in List") { model.showsHidden.toggle() }.buttonStyle(.link)
                    }
                }
            }
            .font(.callout).foregroundStyle(.quiet)
            .frame(minWidth: 200, maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, Space.l)
        }
    }
}

private struct FrequentRow: View {
    @Environment(AppModel.self) private var model
    let server: Server, visit: Date?

    var body: some View {
        HStack(spacing: Space.s) {
            MarkView(mark: model.mark(of: server))
            Text(server.displayName).fontWeight(.medium).lineLimit(1).truncationMode(.middle).layoutPriority(1)
            Text(detail).foregroundStyle(.quiet).lineLimit(1)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens a terminal")
    }

    private var detail: String {
        let login = server.resolved.map { resolved in resolved.user + (resolved.proxyJump.map { " through \($0)" } ?? "") }
        return [login, visit.map { When.text($0) }].compactMap { $0 }.joined(separator: ", ")
    }
}

/// One thing that's wrong, why, since when, and what to do about it.
struct ConcernRow: View {
    @Environment(AppModel.self) private var model
    let concern: Concern
    let since: Date?
    /// Nil where it's clear which server this is about.
    var name: String?
    var isOver = false
    let server: Server?
    var isNarrow = false

    var body: some View {
        HStack(alignment: .center, spacing: Space.m) {
            MarkView(mark: .concern(concern.kind), size: 17).opacity(isOver ? 0.3 : 1)
            if let name, !isNarrow { title(name).frame(width: 150, alignment: .leading) }
            VStack(alignment: .leading, spacing: 1) {
                if let name, isNarrow { title(name) }
                Text(isOver ? "Not any more" : concern.kind.title + (isNarrow && since != nil ? ", \(When.since(since!))" : ""))
                Text(concern.reason).font(.callout).foregroundStyle(.quiet).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            .frame(minWidth: 120, maxWidth: .infinity, alignment: .leading)
            .opacity(isOver ? 0.6 : 1)
            if let since, !isNarrow { Text(When.since(since)).font(.callout).foregroundStyle(.quiet).monospacedDigit().fixedSize() }
            if let server { ConcernButton(concern: concern, server: server).disabled(isOver) }
        }
        .padding(.vertical, Space.s)
        .accessibilityElement(children: .contain)
    }

    private func title(_ name: String) -> some View { Text(name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle).help(name) }
}

/// The likely way on, with the others in its menu.
struct ConcernButton: View {
    @Environment(AppModel.self) private var model
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.colorScheme) private var colorScheme
    let concern: Concern
    let server: Server

    var body: some View {
        // Dark text wouldn't be readable on the accent colour of a selected row.
        button.environment(\.colorScheme, prominence == .increased ? .dark : colorScheme)
    }

    @ViewBuilder private var button: some View {
        let problem = model.login(of: server)?.problem
        switch concern.kind {
        case .offline: Button("Check Again") { resolve() }.disabled(!model.canCheck(server) || model.isChecking(server))
        case .diskNearlyFull: Button("Show Disks") { resolve() }
        case .rebootNeeded: Button("Open Terminal") { resolve() }
        case .hostKeyChanged:
            Menu("Compare Keys…") { Button("Try Again") { model.retryLogin(server.target) } } primaryAction: { resolve() }.fixedSize().accessibilityLabel("Compare Keys…")
        case .loginStopped:
            Menu(title(problem)) {
                Button("Try Again") { model.retryLogin(server.target) }
                Divider()
                Button("Set Up Key…") { model.keyRequest = server }
                Button("Save Password…") { model.passwordRequest = server.resolved.map { PasswordAccount($0) } }.disabled(server.resolved == nil)
                Button("Open Terminal") { model.open(server) }
            } primaryAction: { resolve() }
            .fixedSize().accessibilityLabel(title(problem))
        }
    }

    private func resolve() { model.resolve(concern, of: server) }

    private func title(_ problem: LoginProblem?) -> String {
        switch problem {
        case .tooManyKeys: "Choose Key"
        case .hostKeyUnknown: "Open Terminal"
        default: "Set Up Key…"
        }
    }
}

extension AppModel {
    /// Does the obvious thing about a problem.
    func resolve(_ concern: Concern, of server: Server) {
        switch concern.kind {
        case .offline: checkNow([server])
        case .hostKeyChanged: compareRequest = server
        case .diskNearlyFull: showNumbers(of: server)
        case .rebootNeeded: open(server)
        case .loginStopped:
            switch login(of: server)?.problem {
            case .tooManyKeys: editSettings(of: server, .key)
            case .hostKeyUnknown: open(server)
            default: keyRequest = server
            }
        }
    }
}

/// The very first launch, with nothing in ~/.ssh yet.
private struct NoServers: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ContentUnavailableView {
            Label("No servers yet", systemImage: "sun.max").foregroundStyle(.primary, .quiet)
        } description: {
            Text("SSHine lists the servers in your ssh config and known_hosts. Neither has any, so start with an address.").foregroundStyle(.quiet)
        } actions: {
            Button("Connect to a Server…") { model.showOpener() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
    }
}

/// A server that has no tab yet: how it's doing, and the ways in.
struct ServerPage: View {
    @Environment(AppModel.self) private var model
    let server: Server

    var body: some View {
        let concerns = model.concerns(of: server), status = model.status(of: server)
        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(server.displayName).font(.title2.weight(.semibold)).textSelection(.enabled).accessibilityAddTraits(.isHeader)
                    if let resolved = server.resolved {
                        Text(verbatim: "\(resolved.user)@\(resolved.endpoint)").font(.body.monospaced()).foregroundStyle(.quiet).textSelection(.enabled)
                    }
                }
                if concerns.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                        MarkView(mark: model.mark(of: server, concerns))
                        Text(status.summary).fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                } else {
                    VStack(spacing: 0) {
                        ForEach(concerns, id: \.kind) { concern in
                            if concern != concerns.first { Divider() }
                            ConcernRow(concern: concern, since: model.since(concern, server), server: server)
                        }
                    }
                }
                HStack(spacing: Space.s) {
                    Button("Open Terminal") { model.open(server) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).help("Open a terminal (↩)")
                    Button("Files") { model.openFiles(server) }.help("Browse its files (⌘E)")
                }
                .controlSize(.large)
            }
            .frame(minWidth: 280, maxWidth: 840, alignment: .leading)
            .padding(.horizontal, Space.l).padding(.vertical, Space.xl)
            .frame(maxWidth: .infinity)
        }
        .onKeyPress(.escape) { model.deck.returnToTab() ? .handled : .ignored }
    }
}
