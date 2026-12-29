import AppKit
import BrightCore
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
        var serverID: Server.ID?
    }

    enum CloseRequest { case pane(UUID), tab(Tab.ID) }

    private(set) var tabs: [Tab] = []
    private(set) var panes: [UUID: TerminalPane] = [:]
    /// Nil shows the selected server's details instead of a terminal.
    var selected: Tab.ID? { didSet { if selected != oldValue { focusTerminal() } } }
    /// Set to ask before closing something that's connected.
    var closeRequest: CloseRequest?

    @ObservationIgnored unowned var model: AppModel!

    init() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if !event.modifierFlags.contains(.command), let view = event.window?.firstResponder as? PaneTerminalView { view.hasInput = true }
            return event
        }
    }

    var tab: Tab? { tabs.first { $0.id == selected } }
    var pane: TerminalPane? { tab.flatMap { panes[$0.focused] } }
    var connectedCount: Int { panes.values.count { $0.isConnected } }

    func panes(of tab: Tab) -> [TerminalPane] { tab.tree.panes.compactMap { panes[$0] } }

    // MARK: Opening

    func open(_ server: Server) {
        let pane = add(server)
        insert(Tab(tree: .pane(pane.id), focused: pane.id))
    }

    /// Logs in to the server in the background, or shows the dashboard that's already open.
    func openDashboard(_ server: Server) {
        if let tab = tabs.first(where: { $0.dashboard?.target == server.target }) { selected = tab.id; return }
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
    private func focusTerminal() {
        Task { [weak self] in
            guard let view = self?.pane?.view else { return }
            view.window?.makeFirstResponder(view)
        }
    }

    func isFocused(_ pane: UUID) -> Bool { tab?.focused == pane }

    func setFontSize(_ size: Double) { panes.values.forEach { $0.view.font = PaneTerminalView.font(size: size) } }

    /// Servers can get a new id when they're given a name of their own.
    func renameServer(_ old: Server.ID, to new: Server.ID) {
        for pane in panes.values where pane.serverID == old { pane.serverID = new }
        for index in tabs.indices where tabs[index].serverID == old { tabs[index].serverID = new }
    }
}
