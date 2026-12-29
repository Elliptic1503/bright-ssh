import AppKit
import BrightCore
import Network
import Observation

@Observable
final class AppModel {
    private(set) var snapshot = CatalogSnapshot()
    private(set) var hasLoaded = false
    private(set) var reports: [Endpoint: CheckReport] = [:]
    private(set) var state: SavedState
    var selection: Server.ID?
    var search = ""
    var showsHidden = false
    var errorMessage: String?
    /// Set to ask for a group name. The server, if any, moves into the new group.
    var newGroupRequest: NewGroupRequest?
    var quickConnectFocusRequests = 0

    struct NewGroupRequest { var server: Server.ID? }

    let options: LaunchOptions
    @ObservationIgnored private let store: StateStore
    @ObservationIgnored private let monitor: OnlineMonitor
    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    init(options: LaunchOptions = .current) {
        self.options = options
        store = StateStore(folder: options.stateFolder)
        let saved = store.load()
        state = saved
        monitor = OnlineMonitor(interval: max(60, saved.checkInterval))
        start()
    }

    private func start() {
        reload()
        Task { [weak self, updates = monitor.updates] in
            for await reports in updates { self?.reports = reports }
        }
        let center = NSWorkspace.shared.notificationCenter
        for (name, asleep) in [(NSWorkspace.willSleepNotification, true), (NSWorkspace.didWakeNotification, false)] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [monitor] _ in
                Task { await monitor.setAsleep(asleep) }
            })
        }
        pathMonitor.pathUpdateHandler = { [monitor] path in
            let available = path.status == .satisfied
            Task { await monitor.setNetworkAvailable(available) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "network-path"))
    }

    // MARK: Server list

    func reload() {
        loading?.cancel()
        loading = Task { [weak self, options, added = state.added] in
            let loader = CatalogLoader(paths: options.paths)
            let servers = await loader.loadServers(added: added)
            // Only the first load shows a list early. Later ones would flicker as hashed keys come and go.
            if let self, !self.hasLoaded { self.show(servers) }
            let snapshot = await loader.matchHashedEntries(in: servers)
            guard !Task.isCancelled, let self else { return }
            show(snapshot)
            watcher = FileWatcher(files: snapshot.watchedFiles, folders: snapshot.watchedFolders) { [weak self] in
                Task { @MainActor in self?.reload() }
            }
        }
    }

    private func show(_ snapshot: CatalogSnapshot) {
        self.snapshot = snapshot
        hasLoaded = true
        if let selection, server(selection) == nil { self.selection = nil }
        updateMonitoredEndpoints()
    }

    struct Section: Identifiable {
        enum Kind: Hashable { case group(UUID), ungrouped, hidden }
        let kind: Kind
        let title: String
        let servers: [Server]
        var id: Kind { kind }
    }

    var sections: [Section] {
        let matching = snapshot.servers.filter { $0.matches(search: search) }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        let visible = matching.filter { !state.hidden.contains($0.id) }
        var sections = state.groups.map { group in
            Section(kind: .group(group.id), title: group.name, servers: visible.filter { group.servers.contains($0.id) })
        }
        // Empty groups stay visible so servers can be dropped on them, except while searching.
        if !search.isEmpty { sections.removeAll { $0.servers.isEmpty } }
        let grouped = Set(state.groups.flatMap(\.servers))
        let rest = visible.filter { !grouped.contains($0.id) }
        if !rest.isEmpty { sections.append(Section(kind: .ungrouped, title: sections.isEmpty ? "Servers" : "Other Servers", servers: rest)) }
        if showsHidden {
            let hidden = matching.filter { state.hidden.contains($0.id) }
            if !hidden.isEmpty { sections.append(Section(kind: .hidden, title: "Hidden", servers: hidden)) }
        }
        return sections
    }

    var hiddenCount: Int { snapshot.servers.count { state.hidden.contains($0.id) } }

    func server(_ id: Server.ID?) -> Server? { id.flatMap { id in snapshot.servers.first { $0.id == id } } }

    // MARK: Status

    func status(of server: Server) -> ServerStatus {
        if state.hidden.contains(server.id) { return ServerStatus(state: .unknown, evidence: "Hidden servers aren't checked.") }
        if state.checkInterval == 0, server.resolved?.indirectRoute == nil, server.problem == nil {
            return ServerStatus(state: .unknown, evidence: "Online checks are turned off in Settings.")
        }
        return ServerStatus(server: server, report: server.resolved.flatMap { reports[$0.endpoint] })
    }

    func isChecking(_ server: Server) -> Bool { server.resolved.flatMap { reports[$0.endpoint] }?.isChecking ?? false }

    func canCheck(_ server: Server) -> Bool {
        state.checkInterval > 0 && !state.hidden.contains(server.id) && server.resolved != nil && server.resolved?.indirectRoute == nil
    }

    private func updateMonitoredEndpoints() {
        let endpoints = Set(snapshot.servers.filter(canCheck).compactMap { $0.resolved?.endpoint })
        Task { await monitor.setEndpoints(endpoints) }
    }

    func checkNow(_ servers: [Server]) {
        let endpoints = Set(servers.filter(canCheck).compactMap { $0.resolved?.endpoint })
        Task { await monitor.checkNow(endpoints) }
    }

    func checkAll() { checkNow(snapshot.servers) }

    // MARK: Saved state

    private func change(_ edit: (inout SavedState) -> Void) {
        edit(&state)
        do { try store.save(state) } catch { errorMessage = "Your changes couldn't be saved: \(error.localizedDescription)" }
    }

    func setCheckInterval(_ interval: TimeInterval) {
        change { $0.checkInterval = interval }
        if interval > 0 { Task { await monitor.setInterval(interval) } }
        updateMonitoredEndpoints()
    }

    func setHidden(_ hidden: Bool, _ server: Server.ID) {
        change { if hidden { $0.hidden.insert(server) } else { $0.hidden.remove(server) } }
        if hidden, !showsHidden, selection == server { selection = nil }
        updateMonitoredEndpoints()
    }

    func move(_ server: Server.ID, toGroup group: UUID?) { change { $0.move(server, toGroup: group) } }

    func addGroup(named name: String, containing server: Server.ID?) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        change { state in
            let group = SavedState.Group(name: name)
            state.groups.append(group)
            if let server { state.move(server, toGroup: group.id) }
        }
    }

    func renameGroup(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        change { state in if let index = state.groups.firstIndex(where: { $0.id == id }) { state.groups[index].name = name } }
    }

    func deleteGroup(_ id: UUID) { change { $0.groups.removeAll { $0.id == id } } }

    func forgetAdded(_ server: Server) {
        change { state in state.added.removeAll { HostToken(host: $0.host, port: $0.port ?? 22).text == server.id } }
        reload()
    }

    // MARK: Connecting

    /// Returns a message if the text can't be used.
    func quickConnect(_ text: String) -> String? {
        let target: SSHTarget
        do { target = try SSHTarget(quickConnect: text) } catch { return error.localizedDescription }
        let token = HostToken(host: target.host, port: target.port ?? 22)
        if let existing = snapshot.servers.first(where: {
            $0.name.lowercased() == token.text || $0.otherNames.contains { $0.lowercased() == token.text } || $0.id == token.text
        }) {
            selection = existing.id
        } else {
            change { state in
                state.added.removeAll { HostToken(host: $0.host, port: $0.port ?? 22) == token }
                state.added.append(target)
            }
            reload()
            selection = token.text
        }
        open(target)
        return nil
    }

    func connect(to server: Server) { open(server.target) }

    /// Milestone 1 hands over to Terminal. The built-in terminal replaces this in milestone 2.
    private func open(_ target: SSHTarget) {
        guard !options.paths.isOverride else {
            errorMessage = "This is a demo folder, so nothing was opened. A normal launch would run:\n\n\(command(for: target))"
            return
        }
        var components = URLComponents()
        components.scheme = "ssh"
        components.host = target.host
        components.user = target.user
        components.port = target.port
        guard let url = components.url, NSWorkspace.shared.open(url) else {
            errorMessage = "No app on this Mac opens ssh links. Run this in Terminal instead:\n\n\(command(for: target))"
            return
        }
    }

    func command(for target: SSHTarget) -> String {
        // Names were checked when the target was made, so they contain nothing a shell would act on
        // except globs, which quoting covers.
        "ssh " + target.arguments.filter { $0 != "--" }.map { $0.contains(where: { "*?[]~!#%=^".contains($0) }) ? "'\($0)'" : $0 }.joined(separator: " ")
    }

    func copyCommand(for server: Server) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command(for: server.target), forType: .string)
    }
}
