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
        var content = Content.terminals
        /// Live numbers beside the terminals. They follow the keyboard from one server to the next.
        var showsNumbers = false
        /// For a tab without terminals.
        var serverID: Server.ID?

        var kind: SavedSession.Tab.Kind {
            switch content {
            case .terminals: .terminals
            case .files: .files
            case .waiting(let saved): saved.kind
            }
        }

        var target: SSHTarget? {
            switch content {
            case .terminals: nil
            case .files(let browser): browser.target
            case .waiting(let saved): saved.panes.first?.target
            }
        }

        /// The server's, or nil for terminals, which have their own.
        var name: String? {
            switch content {
            case .terminals: nil
            case .files(let browser): browser.name
            case .waiting(let saved): saved.panes.first?.name
            }
        }

        var isWaiting: Bool { if case .waiting = content { true } else { false } }
        var browser: FileBrowser? { if case .files(let browser) = content { browser } else { nil } }
    }

    enum Content {
        case terminals, files(FileBrowser)
        /// Reopened, but not logged in yet.
        case waiting(SavedSession.Tab)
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
    /// Nil while the overview or a server's page is shown.
    private(set) var selected: Tab.ID? {
        didSet {
            guard selected != oldValue else { return }
            if let oldValue { left = oldValue }
            model.sessionChanged()
        }
    }
    /// Whether the keyboard is in a terminal, rather than in the sidebar or a field.
    private(set) var hasKeyboard = false
    /// Set to ask before closing something that's connected.
    var closeRequest: CloseRequest?
    private(set) var broadcast = Broadcast()
    /// Those ticked while someone chooses who receives. Nothing is sent before they've agreed. Nil at other times.
    private(set) var choice: Set<UUID>?
    /// Set to ask before sending something to many terminals.
    var sendRequest: SendRequest?

    @ObservationIgnored unowned var model: AppModel!
    @ObservationIgnored private var reconnecting = ReconnectQueue([])
    /// False while someone walks through the sidebar with the arrow keys. The next one mustn't end up in a shell.
    @ObservationIgnored private(set) var takesKeyboard = true
    @ObservationIgnored private var left: Tab.ID?

    var tab: Tab? { tabs.first { $0.id == selected } }
    /// The tab to go back to from the overview or a server's page.
    private var lastShown: Tab.ID? { left.flatMap { id in tabs.contains { $0.id == id } ? id : nil } ?? tabs.first?.id }
    /// What Esc does wherever there's nothing to cancel. False if there's no tab.
    func returnToTab() -> Bool {
        guard let id = selected ?? lastShown else { return false }
        show(id)
        return true
    }

    var pane: TerminalPane? { tab.flatMap { panes[$0.focused] } }
    var currentServerID: Server.ID? { tab.flatMap { $0.serverID ?? panes[$0.focused]?.serverID } }
    var connectedCount: Int { panes.values.count { $0.isConnected } }
    var browsers: [FileBrowser] { tabs.compactMap(\.browser) }

    /// Such as "aurora", "aurora + 2" for a split, or "aurora files".
    func title(of tab: Tab) -> String {
        if let name = tab.name { return "\(name) \(tab.kind.title.lowercased())" }
        let names = panes(of: tab).map(\.name), first = panes[tab.focused]?.name ?? names.first ?? "Terminal"
        return names.count > 1 ? "\(first) + \(names.count - 1)" : first
    }

    func panes(of tab: Tab) -> [TerminalPane] { tab.tree.panes.compactMap { panes[$0] } }
    /// In the order of the tabs.
    private var allPanes: [TerminalPane] { tabs.flatMap(panes(of:)) }

    // MARK: Opening

    func open(_ server: Server) {
        let pane = add(server)
        insert(Tab(tree: .pane(pane.id), focused: pane.id))
    }

    /// Another server next to the current terminal, along the longer side.
    func openInSplit(_ server: Server) {
        guard let current = pane else { return open(server) }
        let size = current.isWaiting ? .zero : current.view.bounds.size
        split(size.width > size.height * 1.4 ? .sideBySide : .stacked, adding: server)
    }

    /// Browses the server's files, or shows the browser that's already open.
    func openFiles(_ server: Server) {
        if show(.files, of: server) { return }
        insert(.files(FileBrowser(target: server.target, name: server.displayName, serverID: server.id, model: model)), for: server)
    }

    private func show(_ kind: SavedSession.Tab.Kind, of server: Server) -> Bool {
        guard let tab = tabs.first(where: { $0.kind == kind && $0.target == server.target }) else { return false }
        show(tab.id)
        wake(tab.id)
        return true
    }

    /// Nil leaves the tabs, for the overview or a server's page.
    func show(_ tab: Tab.ID?, takesKeyboard: Bool = true) {
        self.takesKeyboard = takesKeyboard
        selected = tab
        if tab != nil, takesKeyboard { focusTerminal() }
    }

    /// Goes to a tab of this server, preferably the one that's shown already. False if there's none.
    func show(server id: Server.ID, takesKeyboard: Bool) -> Bool {
        if currentServerID == id {
            if takesKeyboard { show(selected) }
            return true
        }
        let own = tab.map { [$0] } ?? []
        for tab in own + tabs {
            if tab.serverID == id { show(tab.id, takesKeyboard: takesKeyboard); return true }
            guard let pane = panes(of: tab).first(where: { $0.serverID == id }) else { continue }
            didFocus(pane.id)
            show(tab.id, takesKeyboard: takesKeyboard)
            return true
        }
        return false
    }

    /// Goes to a terminal with this login, and reconnects it if it's one from the last time.
    func show(terminalOf server: Server) -> Bool {
        let open = allPanes.filter { $0.serverID == server.id && $0.target == server.target }
        guard let next = open.first(where: { $0.id == pane?.id }) ?? open.first(where: \.isConnected) ?? open.first,
              let tab = tabs.first(where: { $0.tree.panes.contains(next.id) }) else { return false }
        didFocus(next.id)
        show(tab.id)
        if next.isWaiting { next.reconnect() }
        return true
    }

    private func insert(_ content: Content, for server: Server) {
        let place = UUID()
        insert(Tab(tree: .pane(place), focused: place, content: content, serverID: server.id))
    }

    private func insert(_ tab: Tab) {
        // Next to the current tab, as in Safari.
        let index = tabs.firstIndex { $0.id == selected }.map { $0 + 1 } ?? tabs.count
        tabs.insert(tab, at: index)
        show(tab.id)
    }

    /// Another terminal for the same server, in the same tab.
    func split(_ axis: PaneTree.Axis) {
        guard let current = pane, let server = model.server(current.serverID) else { return }
        split(axis, adding: server)
    }

    private func split(_ axis: PaneTree.Axis, adding server: Server) {
        guard let index = tabs.firstIndex(where: { $0.id == selected }), let current = pane else { return }
        let new = add(server)
        tabs[index].tree = tabs[index].tree.splitting(current.id, axis, adding: new.id)
        tabs[index].focused = new.id
        focusTerminal()
    }

    private func add(_ server: Server) -> TerminalPane {
        let pane = TerminalPane(server: server, model: model)
        panes[pane.id] = pane
        // Nobody has agreed to this one.
        if broadcast.isOn { broadcast.setLeftOut(true, pane.id) }
        return pane
    }

    // MARK: Closing

    func requestClose(_ request: CloseRequest) {
        let affected: [TerminalPane] = switch request {
        case .pane(let id): panes[id].map { [$0] } ?? []
        case .tab(let id): tabs.first { $0.id == id }.map(panes(of:)) ?? []
        }
        // Terminals can be told not to ask. A copy that's half done is another matter.
        var isCopying = false
        if case .tab(let id) = request { isCopying = tabs.first { $0.id == id }?.browser?.isBusy == true }
        if isCopying || model.state.confirmsClosing && affected.contains(where: \.isConnected) { closeRequest = request } else { perform(request) }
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
        if panes.isEmpty { broadcast.turnOff(); choice = nil }
        didSettle(id, loggedIn: false)
        let tab = tabs[index]
        if let tree = tab.tree.removing(id) {
            let next = [.left, .up, .right, .down].lazy.compactMap { tab.tree.neighbour(of: id, $0) }.first
            tabs[index].tree = tree
            if tab.focused == id { didFocus(next ?? tree.panes[0]) }
        } else {
            tabs.remove(at: index)
            switch tab.content {
            case .files(let browser): browser.close()
            case .terminals, .waiting: break
            }
            if tabs.isEmpty { model.show(.overview) } else if selected == tab.id { show(tabs[min(index, tabs.count - 1)].id) }
        }
        if takesKeyboard { focusTerminal() }
    }

    /// Asks about the first one that's connected, and closes the rest.
    func closeOthers(than id: Tab.ID) {
        show(id)
        for other in tabs where other.id != id { requestClose(.tab(other.id)) }
    }

    // MARK: Moving around

    /// Called when a click or a shortcut makes a terminal the one that gets the keyboard.
    func didFocus(_ pane: UUID) {
        guard let index = tabs.firstIndex(where: { $0.tree.panes.contains(pane) }), tabs[index].focused != pane else { return }
        tabs[index].focused = pane
        followNumbers(tabs[index])
    }

    /// Called when the keyboard goes to a terminal, or leaves it.
    func keyboardMoved(to pane: UUID?) {
        if let pane { takesKeyboard = true; didFocus(pane) }
        if hasKeyboard != (pane != nil) { hasKeyboard = pane != nil }
    }

    func focus(_ direction: PaneTree.Direction) {
        guard let index = tabs.firstIndex(where: { $0.id == selected }),
              let next = tabs[index].tree.neighbour(of: tabs[index].focused, direction) else { return }
        didFocus(next)
        focusTerminal()
    }

    func selectTab(offset: Int) {
        guard !tabs.isEmpty else { return }
        let current = tabs.firstIndex { $0.id == selected } ?? (offset > 0 ? -1 : 0)
        show(tabs[(current + offset + tabs.count) % tabs.count].id)
    }

    func setFraction(_ fraction: Double, of split: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == selected }) else { return }
        tabs[index].tree = tabs[index].tree.setting(fraction: fraction, of: split)
    }

    /// Waits for SwiftUI to put the terminal in the window first.
    func focusTerminal() {
        if let browser = tab?.browser {
            // The list takes the keyboard itself once it's there, if nothing else has it.
            let window = NSApp.windows.first(where: \.isMain)
            window?.makeFirstResponder(browser.list?.window == nil ? nil : browser.list)
            return
        }
        Task { [weak self] in
            guard let self, let tab, let pane else { return }
            // A pane that's waiting takes no keys, and the one next to it mustn't get them instead.
            if pane.isWaiting { panes(of: tab).first { !$0.isWaiting }?.view.window?.makeFirstResponder(nil) } else { pane.view.window?.makeFirstResponder(pane.view) }
        }
    }

    // MARK: Live numbers

    var showsNumbers: Bool { tab?.showsNumbers == true }

    func toggleNumbers() { setShowsNumbers(!showsNumbers) }

    func setShowsNumbers(_ shows: Bool) {
        guard let index = tabs.firstIndex(where: { $0.id == selected }), tabs[index].kind == .terminals else { return }
        tabs[index].showsNumbers = shows
        // Asked for by hand, so there's no waiting for the terminal's own login.
        if shows { if let pane, !pane.isWaiting { pane.setShowsStats(true) } } else { panes(of: tabs[index]).forEach { $0.setShowsStats(false) } }
    }

    /// Those that had the keyboard before keep theirs, so that their history is still there when it comes back.
    private func followNumbers(_ tab: Tab) {
        if tab.showsNumbers, let pane = panes[tab.focused], pane.isConnected { pane.setShowsStats(true) }
    }

    func clearScreen() { if let pane, !pane.isWaiting { pane.view.clearScreen() } }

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

    /// Turning it off takes one step, and turning it on takes two.
    func toggleBroadcast() {
        if !broadcast.isOn, choice == nil, !panes.isEmpty {
            let onScreen = (tab.map(panes(of:)) ?? []).map(\.id)
            // Return means Start now. It mustn't reach a shell before the bar has the keyboard.
            EarlyKeys.hold()
            choice = Broadcast.proposal(onScreen: broadcastPanes.filter { onScreen.contains($0.id) }, all: broadcastPanes)
        } else { stopBroadcast() }
    }

    func stopBroadcast() {
        broadcast.turnOff()
        choice = nil
        focusTerminal()
    }

    func startBroadcast() {
        guard let choice, choice.contains(where: { panes[$0]?.isConnected == true }) else { return }
        broadcast.turnOn(leavingOut: Set(panes.keys).subtracting(choice))
        self.choice = nil
        // What's typed next should go where it was meant to.
        if let tab, let pane, !choice.contains(pane.id), let first = tab.tree.panes.first(where: choice.contains) { didFocus(first) }
        focusTerminal()
    }

    /// The open terminals with a label for each. Several of the same server are numbered.
    var candidates: [(pane: TerminalPane, label: String)] {
        var seen: [String: Int] = [:]
        return allPanes.filter { !$0.isWaiting }.map { pane in
            seen[pane.name, default: 0] += 1
            return (pane, seen[pane.name]! > 1 ? "\(pane.name) \(seen[pane.name]!)" : pane.name)
        }
    }

    func isIncluded(_ pane: TerminalPane) -> Bool { choice?.contains(pane.id) ?? (broadcastRole(of: pane) == .receiving) }

    func toggleIncluded(_ pane: TerminalPane) {
        guard pane.isConnected else { return }
        if choice != nil { choice?.formSymmetricDifference([pane.id]) } else { setLeftOut(isIncluded(pane), pane) }
    }

    func setLeftOut(_ isLeftOut: Bool, _ pane: TerminalPane) { broadcast.setLeftOut(isLeftOut, pane.id) }

    func didType(_ bytes: [UInt8], in pane: TerminalPane) {
        guard broadcast.isOn else { return }
        let modes = pane.view.modes
        for id in broadcast.mirrors(of: pane.id, among: broadcastPanes) { panes[id]?.view.receive(bytes, from: modes) }
    }

    func broadcastPaste(_ text: String, in pane: TerminalPane) -> Bool {
        let request = SendRequest(text: text, targets: broadcast.recipients(of: pane.id, among: broadcastPanes))
        guard request.targets.count > 1 else { return false }
        share(request)
        return true
    }

    /// Sends to several terminals. Asks first if it's more than one line.
    private func share(_ request: SendRequest) {
        if Broadcast.needsConfirmation(toPaste: request.text) { sendRequest = request } else { perform(request) }
    }

    /// Those of the listed terminals that can still receive.
    func targets(of request: SendRequest) -> [TerminalPane] { broadcast.confirmed(request.targets, among: broadcastPanes).compactMap { panes[$0] } }

    func perform(_ request: SendRequest) {
        targets(of: request).forEach { $0.view.receive(text: request.text, thenReturn: request.thenReturn) }
        focusTerminal()
    }

    // MARK: Snippets

    /// The terminals that get a snippet put into the current one. With broadcast on, that's all that receive.
    var snippetTargets: [TerminalPane] {
        guard let pane, pane.isConnected else { return [] }
        return broadcast.recipients(of: pane.id, among: broadcastPanes).compactMap { panes[$0] }
    }

    func use(_ snippet: Snippet, thenReturn: Bool) {
        let targets = snippetTargets
        if targets.count > 1 {
            share(SendRequest(text: snippet.command, snippet: snippet.name, thenReturn: thenReturn, targets: targets.map(\.id)))
        } else {
            targets.first?.view.receive(text: snippet.command, thenReturn: thenReturn)
            focusTerminal()
        }
    }

    func useEverywhere(_ snippet: Snippet, thenReturn: Bool) {
        sendRequest = SendRequest(text: snippet.command, snippet: snippet.name, thenReturn: thenReturn, targets: receivers.map(\.id))
    }

    // MARK: Reopening

    var session: SavedSession {
        let saved = tabs.compactMap { tab -> SavedSession.Tab? in
            if case .waiting(let saved) = tab.content { return saved }
            guard let target = tab.target, let name = tab.name else {
                return .init(tree: tab.tree, focused: tab.focused, panes: panes(of: tab).map(\.saved))
            }
            let pane = SavedSession.Pane(id: tab.focused, server: tab.serverID ?? name, name: name, target: target)
            return .init(tree: tab.tree, focused: tab.focused, panes: [pane], kind: tab.kind, folder: tab.browser?.folderToRestore)
        }
        return SavedSession(tabs: saved, selected: tabs.firstIndex { $0.id == selected })
    }

    func restore(_ session: SavedSession) {
        for tab in session.tabs where tab.kind == .terminals {
            for pane in tab.panes { panes[pane.id] = TerminalPane(saved: pane, model: model) }
        }
        tabs = session.tabs.map { tab in
            let isTerminals = tab.kind == .terminals
            return Tab(tree: tab.tree, focused: tab.focused, content: isTerminals ? .terminals : .waiting(tab), showsNumbers: tab.panes.contains(where: \.showsStats), serverID: isTerminals ? nil : tab.panes.first?.server)
        }
        selected = session.selected.flatMap { tabs.indices.contains($0) ? tabs[$0].id : nil }
    }

    var waitingCount: Int { panes.values.count(where: \.isWaiting) + tabs.count(where: \.isWaiting) }

    /// Connects a reopened file browser.
    func wake(_ id: Tab.ID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }), case .waiting(let saved) = tabs[index].content, let pane = saved.panes.first else { return }
        tabs[index].content = .files(FileBrowser(target: pane.target, name: pane.name, serverID: pane.server, folder: saved.folder, model: model))
    }

    /// Connects everything that's waiting, except where the last login was refused.
    func reconnectAll(except refused: Set<SSHTarget> = []) {
        // What's on screen comes first.
        let waiting = ((tab.map(panes(of:)) ?? []) + allPanes).filter { $0.isWaiting && !refused.contains($0.target) }
        var seen: Set<UUID> = []
        reconnecting = ReconnectQueue(waiting.filter { seen.insert($0.id).inserted }.map(\.saved))
        reconnect(reconnecting.start)
        for tab in tabs { if tab.isWaiting, let target = tab.target, !refused.contains(target) { wake(tab.id) } }
    }

    /// Called when a login has worked, or a terminal has ended or been closed.
    func didSettle(_ pane: UUID, loggedIn: Bool) {
        // One that's lost its connection has lost its place, too. A new login isn't the shell that was ticked.
        if !loggedIn { choice?.remove(pane); if broadcast.isOn { broadcast.setLeftOut(true, pane) } }
        if loggedIn, let tab = tabs.first(where: { $0.focused == pane }) { followNumbers(tab) }
        reconnect(reconnecting.settled(pane, loggedIn: loggedIn))
    }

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
