import AppKit
import SSHineCore
import Observation
import SwiftTerm
import Synchronization

/// One ssh process in one terminal. It shares its connection with nothing else.
@Observable
final class TerminalPane: Identifiable, TerminalOwner {
    /// A reopened terminal waits until someone wants it back.
    enum Phase: Equatable { case waiting, connecting, connected, ended(PaneEnding) }

    let id: UUID
    var serverID: Server.ID
    let name: String
    private(set) var target: SSHTarget
    private(set) var phase = Phase.connecting
    /// What the server calls the window, for a tooltip.
    private(set) var title = ""
    private(set) var user: String
    private(set) var host: String
    /// False until ssh or the server has printed something.
    private(set) var hasOutput = false
    /// Set to see what ssh printed after a failed login, instead of the page that explains it.
    var showsOutput = false
    /// Set when the server tried to use the clipboard and hasn't been allowed to.
    var askedForClipboard = false
    /// Set while the strip with live numbers is shown above the terminal. It has a connection of its own.
    private(set) var stats: LiveStats?

    /// Not made for a pane that's still waiting, which keeps opening the app quick.
    @ObservationIgnored private(set) lazy var view = makeView()
    @ObservationIgnored unowned let model: AppModel
    @ObservationIgnored private var restoresStats = false
    @ObservationIgnored private var starting: Task<Void, Never>?
    @ObservationIgnored private var loginWatch: Task<Void, Never>?
    @ObservationIgnored private var process: pid_t = 0
    @ObservationIgnored private var socket = ""
    /// Saved as the server's username once it has actually worked.
    @ObservationIgnored private var usernameToKeep: String?
    @ObservationIgnored private var endpoint: Endpoint?

    init(server: Server, model: AppModel) {
        id = UUID()
        serverID = server.id
        name = server.displayName
        target = server.target
        user = server.resolved?.user ?? server.target.user ?? NSUserName()
        host = server.resolved?.promptHost ?? server.target.host
        self.model = model
        connect()
    }

    /// Reopens a terminal from the last time, without connecting.
    init(saved: SavedSession.Pane, model: AppModel) {
        id = saved.id
        serverID = saved.server
        name = saved.name
        target = saved.target
        user = saved.target.user ?? ""
        host = saved.target.host
        phase = .waiting
        restoresStats = saved.showsStats
        self.model = model
    }

    private func makeView() -> PaneTerminalView {
        let view = PaneTerminalView()
        view.pane = self
        view.font = PaneTerminalView.font(size: model.state.fontSize)
        return view
    }

    var isConnected: Bool { phase == .connected }
    var isWaiting: Bool { phase == .waiting }
    var hasEnded: Bool { if case .ended = phase { true } else { false } }
    var canReconnect: Bool { isWaiting || hasEnded }
    /// Ended, and not because someone wanted it to.
    var hasFailed: Bool { hasEnded && phase != .ended(.finished) }
    /// Without a login there's nothing in the terminal but ssh's own words, so a page takes its place.
    var hasFailedPage: Bool {
        guard case .ended(let ending) = phase, !showsOutput else { return false }
        switch ending {
        case .finished, .disconnected: return false
        default: return true
        }
    }

    /// Who logs in where. Before the first connection, that's what the server list knows.
    var address: String {
        guard isWaiting else { return "\(user)@\(host)" }
        guard let resolved = model.server(serverID)?.resolved else { return target.display }
        return "\(target.user ?? resolved.user)@\(resolved.promptHost)"
    }

    var saved: SavedSession.Pane {
        .init(id: id, server: serverID, name: name, target: target, showsStats: stats != nil || (isWaiting && restoresStats))
    }

    func setShowsStats(_ shows: Bool) {
        guard shows != (stats != nil) else { return }
        if let stats { model.release(stats); self.stats = nil } else { stats = model.retainStats(for: target, name: name) }
        model.sessionChanged()
    }

    // MARK: Starting and stopping

    func reconnect(as newUser: String? = nil, keepUsername: Bool = false) {
        guard canReconnect else { return }
        if newUser != nil { setShowsStats(false) }
        if let newUser { target = (try? SSHTarget(host: target.host, user: newUser, port: target.port)) ?? target }
        usernameToKeep = keepUsername ? newUser : nil
        if hasEnded { view.prepareForReconnect() }
        connect()
        model.sessionChanged()
        // One that was waiting isn't on screen yet, and gets the keyboard when it is.
        if model.deck.isFocused(id) { view.window?.makeFirstResponder(view) }
    }

    private func connect() {
        phase = .connecting
        askedForClipboard = false
        hasOutput = false
        showsOutput = false
        starting = Task { [weak self, model] in
            var environment = await model.environment()
            guard let self, !Task.isCancelled else { return }
            // Looked up again each time, because the settings may have changed since the list was made.
            let resolved = try? await SSHResolver(paths: model.options.paths, environment: environment).resolve(target).get()
            guard !Task.isCancelled else { return }
            var login: AskpassServer.Login?
            if let resolved {
                user = resolved.user
                host = resolved.promptHost
                endpoint = resolved.indirectRoute == nil ? resolved.endpoint : nil
                let account = PasswordAccount(resolved), passwords = model.passwords
                if let askpass = model.askpass, passwords.hasPassword(for: account) {
                    environment.merge(askpass.environment) { $1 }
                    login = .init(user: user, promptHost: host) { passwords.password(for: account) }
                }
            }
            environment["TERM"] = "xterm-256color"
            socket = model.newSocketPath()
            let contacts = model.contacts, endpoint = endpoint, socket = socket
            let isFirst = Mutex(true)
            view.ssh.setOutputHandler { [weak self] in
                if isFirst.withLock({ let was = $0; $0 = false; return was }) { Task { @MainActor in self?.hasOutput = true } }
                // Before the login, the output is ssh's own and says nothing about the server.
                if let endpoint, SocketFolder.contains(socket) { contacts.note(endpoint) }
            }
            view.syncSize()
            view.ssh.start(SSHPaths.ssh, arguments: PaneCommand.arguments(paths: model.options.paths, target: target, socket: socket),
                           environment: environment, folder: NSHomeDirectory())
            process = view.ssh.id
            if let login, process > 0 { model.askpass?.expect(login, from: process) }
            watchForLogin()
        }
    }

    private func watchForLogin() {
        loginWatch = Task { [weak self, socket] in
            var checks = 0
            while !Task.isCancelled {
                if SocketFolder.contains(socket) { self?.didLogIn(); return }
                checks += 1
                // Someone may leave a password question open for hours.
                try? await Task.sleep(for: .milliseconds(checks < 100 ? 100 : 500), tolerance: .milliseconds(50))
            }
        }
    }

    private func didLogIn() {
        guard phase == .connecting else { return }
        phase = .connected
        if let endpoint { model.contacts.note(endpoint) }
        Task { [model, target, socket] in if let exchange = await KeyExchange.of(socket) { model.note(exchange, for: target) } }
        if let usernameToKeep { model.keepUsername(usernameToKeep, forServer: serverID) }
        usernameToKeep = nil
        model.deck.didSettle(id, loggedIn: true)
    }

    /// Ends ssh. Only this pane is affected.
    func close() {
        setShowsStats(false)
        starting?.cancel()
        loginWatch?.cancel()
        guard !isWaiting else { return }
        view.pane = nil
        if process > 0 { model.askpass?.forget(process) }
        view.ssh.terminate()
        if !socket.isEmpty { unlink(socket) }
    }

    func didEnd(status: Int32?) {
        loginWatch?.cancel()
        model.askpass?.forget(process)
        process = 0
        unlink(socket)
        // ssh passes on the remote status only after a login. Its own failures are always 255.
        let loggedIn = isConnected || (status ?? 255) != 255
        let ending = PaneEnding(status: status, loggedIn: loggedIn, lines: view.lastLines, user: user, host: host)
        if case .disconnected = ending, let endpoint { model.contacts.forget(endpoint) }
        phase = .ended(ending)
        model.deck.didSettle(id, loggedIn: false)
        // Typing "exit" closes the pane. A session that ended by itself stays, so its last words can be read.
        if ending == .finished, view.hasInput { model.deck.close(pane: id) }
    }

    func didFail(_ error: LocalProcessError) {
        phase = .ended(.failed("ssh couldn't be started: \(error)"))
        model.deck.didSettle(id, loggedIn: false)
    }

    func didSetTitle(_ title: String) { self.title = String(title.filter { !$0.isNewline }.prefix(200)) }

    func serverCopied(_ text: String) {
        guard model.state.allowsClipboard else { askedForClipboard = true; return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// For a right-click in the terminal.
    var menu: NSMenu {
        let menu = NSMenu(), deck = model.deck
        menu.autoenablesItems = true
        menu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(MenuAction.item("Clear Screen") { deck.clearScreen() })
        if canReconnect { menu.addItem(MenuAction.item("Reconnect") { [weak self] in self?.reconnect() }) }
        menu.addItem(.separator())
        menu.addItem(MenuAction.item("Split Right") { deck.split(.sideBySide) })
        menu.addItem(MenuAction.item("Split Down") { deck.split(.stacked) })
        menu.addItem(MenuAction.item("Close Pane") { [id] in deck.requestClose(.pane(id)) })
        menu.addItem(.separator())
        menu.addItem(MenuAction.item("Files") { [model, serverID] in if let server = model.server(serverID) { model.openFiles(server) } })
        menu.addItem(MenuAction.item("Snippets…") { [model] in model.showsSnippets = true })
        return menu
    }

    // MARK: Broadcast

    func didType(_ bytes: [UInt8]) {
        // Nobody else is listening any more, so Return can take the obvious way on.
        if hasEnded, bytes == [0x0D] { goOn() } else { model.deck.didType(bytes, in: self) }
    }

    func goOn() {
        switch wayOn {
        case .tryAgain, .reconnect: reconnect()
        case .compareKeys: model.compareKeys(ofServer: serverID)
        case .chooseKey: if let server = model.server(serverID) { model.editSettings(of: server, .key) }
        }
    }

    /// True if broadcast has taken care of it.
    func broadcastPaste(_ text: String) -> Bool { model.deck.broadcastPaste(text, in: self) }
}

/// What a menu item does. The item only holds its target weakly, so it's also kept as the item's object.
private final class MenuAction: NSObject {
    private let perform: () -> Void

    private init(_ perform: @escaping () -> Void) { self.perform = perform }

    static func item(_ title: String, perform: @escaping () -> Void) -> NSMenuItem {
        let action = MenuAction(perform), item = NSMenuItem(title: title, action: #selector(run), keyEquivalent: "")
        item.target = action
        item.representedObject = action
        return item
    }

    @objc private func run() { perform() }
}
