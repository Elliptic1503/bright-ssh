import AppKit
import SSHineCore
import Observation

/// The open tabs and their panes.
@Observable
final class TerminalDeck {
    struct Tab: Identifiable {
        let id = UUID()
        var tree: PaneTree
        var focused: UUID
        /// Set for a tab that shows a dashboard instead of terminals.
        var dashboard: LiveStats?
        /// Set for a reopened dashboard that hasn't logged in yet.
        var waitingDashboard: SavedSession.Pane?
        var serverID: Server.ID?

        var isDashboard: Bool { dashboard != nil || waitingDashboard != nil }
        var dashboardName: String? { dashboard?.name ?? waitingDashboard?.name }
    }

    enum CloseRequest { case pane(UUID), tab(Tab.ID) }

    /// Something that goes to several terminals, but only after a look at which ones.
    struct SendRequest: Identifiable {
        let id = UUID()
        let text: String
        /// Nil for a paste.
        var snippet: String?
        var thenReturn = false
        let targets: [UUID]
    }

    private(set) var tabs: [Tab] = [] { didSet { model.sessionChanged() } }
    private(set) var panes: [UUID: TerminalPane] = [:]
    /// Nil shows the selected server's details instead of a terminal.
    var selected: Tab.ID? { didSet { if selected != oldValue { focusTerminal(); model.sessionChanged() } } }
    /// Set to ask before closing something that's connected.
    var closeRequest: CloseRequest?
    private(set) var broadcast = Broadcast()
    /// Set to ask before sending something to many terminals.
    var sendRequest: SendRequest?

    @ObservationIgnored unowned var model: AppModel!
    @ObservationIgnored private var reconnecting = ReconnectQueue([])

    var tab: Tab? { tabs.first { $0.id == selected } }
    var pane: TerminalPane? { tab.flatMap { panes[$0.focused] } }
    var connectedCount: Int { panes.values.count { $0.isConnected } }

    func panes(of tab: Tab) -> [TerminalPane] { tab.tree.panes.compactMap { panes[$0] } }
    /// In the order of the tabs.
    private var allPanes: [TerminalPane] { tabs.flatMap(panes(of:)) }

    // MARK: Opening

    func open(_ server: Server) {
        let pane = add(server)
        insert(Tab(tree: .pane(pane.id), focused: pane.id))
    }

    /// Logs in to the server in the background, or shows the dashboard that's already open.
    func openDashboard(_ server: Server) {
        if let tab = tabs.first(where: { ($0.dashboard?.target ?? $0.waitingDashboard?.target) == server.target }) {
            selected = tab.id
            return wake(dashboard: tab.id)
        }
        let place = UUID()
        let tab = Tab(tree: .pane(place), focused: place, dashboard: model.retainStats(for: server.target, name: server.displayName), serverID: server.id)
        insert(tab)
    }

    private func insert(_ tab: Tab) {
        // Next to the current tab, as in Safari.
        let index = tabs.firstIndex { $0.id == selected }.map { $0 + 1 } ?? tabs.count
        tabs.insert(tab, at: index)
        selected = tab.id
    }

    /// Another terminal for the same server, in the same tab.
    func split(_ axis: PaneTree.Axis) {
        guard let index = tabs.firstIndex(where: { $0.id == selected }), let current = pane,
              let server = model.server(current.serverID) else { return }
        let new = add(server)
        tabs[index].tree = tabs[index].tree.splitting(current.id, axis, adding: new.id)
        tabs[index].focused = new.id
        focusTerminal()
    }

    private func add(_ server: Server) -> TerminalPane {
        let pane = TerminalPane(server: server, model: model)
        panes[pane.id] = pane
        return pane
    }

    // MARK: Closing

    func requestClose(_ request: CloseRequest) {
        let affected: [TerminalPane] = switch request {
        case .pane(let id): panes[id].map { [$0] } ?? []
        case .tab(let id): tabs.first { $0.id == id }.map(panes(of:)) ?? []
        }
        if model.state.confirmsClosing, affected.contains(where: \.isConnected) { closeRequest = request } else { perform(request) }
    }

    func perform(_ request: CloseRequest) {
        switch request {
        case .pane(let id): close(pane: id)
        case .tab(let id): tabs.first { $0.id == id }?.tree.panes.forEach(close(pane:))
        }
    }

    func close(pane id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.tree.panes.contains(id) }) else { return }
        panes.removeValue(forKey: id)?.close()
        // What's opened later isn't what this was turned on for.
        if panes.isEmpty { broadcast.turn(on: false) }
        didSettle(id, loggedIn: false)
        let tab = tabs[index]
        if let tree = tab.tree.removing(id) {
            let next = [.left, .up, .right, .down].lazy.compactMap { tab.tree.neighbour(of: id, $0) }.first
            tabs[index].tree = tree
            if tab.focused == id { tabs[index].focused = next ?? tree.panes[0] }
        } else {
            tabs.remove(at: index)
            if let dashboard = tab.dashboard { model.release(dashboard) }
            if selected == tab.id { selected = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id }
        }
        focusTerminal()
    }

    // MARK: Moving around

    /// Called when a click or a shortcut makes a terminal the one that gets the keyboard.
    func didFocus(_ pane: UUID) {
        guard let index = tabs.firstIndex(where: { $0.tree.panes.contains(pane) }), tabs[index].focused != pane else { return }
        tabs[index].focused = pane
    }

    func focus(_ direction: PaneTree.Direction) {
        guard let index = tabs.firstIndex(where: { $0.id == selected }),
              let next = tabs[index].tree.neighbour(of: tabs[index].focused, direction) else { return }
        tabs[index].focused = next
        focusTerminal()
    }

    func selectTab(offset: Int) {
        guard !tabs.isEmpty else { return }
        let current = tabs.firstIndex { $0.id == selected } ?? (offset > 0 ? -1 : 0)
        selected = tabs[(current + offset + tabs.count) % tabs.count].id
    }

    func selectTab(number: Int) { if tabs.indices.contains(number - 1) { selected = tabs[number - 1].id } }

    func setFraction(_ fraction: Double, of split: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == selected }) else { return }
        tabs[index].tree = tabs[index].tree.setting(fraction: fraction, of: split)
    }

    /// Waits for SwiftUI to put the terminal in the window first.
    func focusTerminal() {
        Task { [weak self] in
            guard let self, let tab, let pane else { return }
            // A pane that's waiting takes no keys, and the one next to it mustn't get them instead.
            if pane.isWaiting { panes(of: tab).first { !$0.isWaiting }?.view.window?.makeFirstResponder(nil) } else { pane.view.window?.makeFirstResponder(pane.view) }
        }
    }

    func isFocused(_ pane: UUID) -> Bool { tab?.focused == pane }

    func setFontSize(_ size: Double) { panes.values.filter { !$0.isWaiting }.forEach { $0.view.font = PaneTerminalView.font(size: size) } }

    /// Servers can get a new id when they're given a name of their own.
    func renameServer(_ old: Server.ID, to new: Server.ID) {
        for pane in panes.values where pane.serverID == old { pane.serverID = new }
        for index in tabs.indices where tabs[index].serverID == old { tabs[index].serverID = new }
    }

    // MARK: Broadcast

    private var broadcastPanes: [Broadcast.Pane] { allPanes.map { .init(id: $0.id, isLoggedIn: $0.isConnected) } }
    var receivers: [TerminalPane] { broadcast.receivers(among: broadcastPanes).compactMap { panes[$0] } }
    /// Open terminals that don't receive, for one reason or the other.
    var nonReceivers: [TerminalPane] { allPanes.filter { broadcastRole(of: $0) != .receiving } }

    func broadcastRole(of pane: TerminalPane) -> Broadcast.Role { broadcast.role(of: .init(id: pane.id, isLoggedIn: pane.isConnected)) }
    func toggleBroadcast() { broadcast.turn(on: !broadcast.isOn && !panes.isEmpty); focusTerminal() }
    func setLeftOut(_ isLeftOut: Bool, _ pane: TerminalPane) { broadcast.setLeftOut(isLeftOut, pane.id) }

    func didType(_ bytes: [UInt8], in pane: TerminalPane) {
        guard broadcast.isOn else { return }
        let modes = pane.view.modes
        for id in broadcast.mirrors(of: pane.id, among: broadcastPanes) { panes[id]?.view.receive(bytes, from: modes) }
    }

    func broadcastPaste(_ text: String, in pane: TerminalPane) -> Bool {
        guard !broadcast.mirrors(of: pane.id, among: broadcastPanes).isEmpty else { return false }
        if Broadcast.needsConfirmation(toPaste: text) {
            sendRequest = SendRequest(text: text, targets: receivers.map(\.id))
        } else {
            receivers.forEach { $0.view.receive(text: text) }
        }
        return true
    }

    /// Those of the listed terminals that can still receive.
    func targets(of request: SendRequest) -> [TerminalPane] { broadcast.confirmed(request.targets, among: broadcastPanes).compactMap { panes[$0] } }

    func perform(_ request: SendRequest) {
        targets(of: request).forEach { $0.view.receive(text: request.text, thenReturn: request.thenReturn) }
        focusTerminal()
    }

    // MARK: Snippets

    func use(_ snippet: Snippet, thenReturn: Bool) {
        guard let pane, pane.isConnected else { return }
        pane.view.receive(text: snippet.command, thenReturn: thenReturn)
        focusTerminal()
    }

    func useEverywhere(_ snippet: Snippet, thenReturn: Bool) {
        sendRequest = SendRequest(text: snippet.command, snippet: snippet.name, thenReturn: thenReturn, targets: receivers.map(\.id))
    }

    // MARK: Reopening

    var session: SavedSession {
        let saved = tabs.compactMap { tab -> SavedSession.Tab? in
            if let dashboard = tab.dashboard {
                let pane = SavedSession.Pane(id: tab.focused, server: tab.serverID ?? dashboard.name, name: dashboard.name, target: dashboard.target)
                return .init(tree: tab.tree, focused: tab.focused, panes: [pane], isDashboard: true)
            }
            if let waiting = tab.waitingDashboard { return .init(tree: tab.tree, focused: tab.focused, panes: [waiting], isDashboard: true) }
            return .init(tree: tab.tree, focused: tab.focused, panes: panes(of: tab).map(\.saved))
        }
        return SavedSession(tabs: saved, selected: tabs.firstIndex { $0.id == selected })
    }

    func restore(_ session: SavedSession) {
        for tab in session.tabs where !tab.isDashboard {
            for pane in tab.panes { panes[pane.id] = TerminalPane(saved: pane, model: model) }
        }
        tabs = session.tabs.map { tab in
            Tab(tree: tab.tree, focused: tab.focused, waitingDashboard: tab.isDashboard ? tab.panes.first : nil, serverID: tab.isDashboard ? tab.panes.first?.server : nil)
        }
        selected = session.selected.flatMap { tabs.indices.contains($0) ? tabs[$0].id : nil }
    }

    var waitingCount: Int { panes.values.count(where: \.isWaiting) + tabs.count { $0.waitingDashboard != nil } }

    func wake(dashboard id: Tab.ID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }), let saved = tabs[index].waitingDashboard else { return }
        tabs[index].waitingDashboard = nil
        tabs[index].dashboard = model.retainStats(for: saved.target, name: saved.name)
    }

    /// Connects everything that's waiting, except where the last login was refused.
    func reconnectAll(except refused: Set<SSHTarget> = []) {
        // What's on screen comes first.
        let waiting = ((tab.map(panes(of:)) ?? []) + allPanes).filter { $0.isWaiting && !refused.contains($0.target) }
        var seen: Set<UUID> = []
        reconnecting = ReconnectQueue(waiting.filter { seen.insert($0.id).inserted }.map(\.saved))
        reconnect(reconnecting.start)
        for tab in tabs { if let target = tab.waitingDashboard?.target, !refused.contains(target) { wake(dashboard: tab.id) } }
    }

    /// Called when a login has worked, or a terminal has ended or been closed.
    func didSettle(_ pane: UUID, loggedIn: Bool) { reconnect(reconnecting.settled(pane, loggedIn: loggedIn)) }

    /// A little apart, because sshd drops connections when too many arrive at once.
    private func reconnect(_ ids: [UUID]) {
        Task { [weak self] in
            for id in ids {
                if let pane = self?.panes[id], pane.isWaiting { pane.reconnect() }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }
}
