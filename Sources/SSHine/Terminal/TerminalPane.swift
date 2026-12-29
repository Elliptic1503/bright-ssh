import AppKit
import SSHineCore
import Observation
import SwiftTerm

/// One ssh process in one terminal. It shares its connection with nothing else.
@Observable
final class TerminalPane: Identifiable {
    enum Phase: Equatable { case connecting, connected, ended(PaneEnding) }

    let id = UUID()
    var serverID: Server.ID
    let name: String
    private(set) var target: SSHTarget
    private(set) var phase = Phase.connecting
    /// What the server calls the window, for a tooltip.
    private(set) var title = ""
    private(set) var user: String
    private(set) var host: String
    /// Set when the server tried to use the clipboard and hasn't been allowed to.
    var askedForClipboard = false
    /// Set while the strip with live numbers is shown above the terminal. It has a connection of its own.
    private(set) var stats: LiveStats?

    @ObservationIgnored let view = PaneTerminalView()
    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored private var starting: Task<Void, Never>?
    @ObservationIgnored private var loginWatch: Task<Void, Never>?
    @ObservationIgnored private var process: pid_t = 0
    @ObservationIgnored private var socket = ""
    /// Saved as the server's username once it has actually worked.
    @ObservationIgnored private var usernameToKeep: String?
    @ObservationIgnored private var endpoint: Endpoint?

    init(server: Server, model: AppModel) {
        serverID = server.id
        name = server.displayName
        target = server.target
        user = server.resolved?.user ?? server.target.user ?? NSUserName()
        host = server.resolved?.promptHost ?? server.target.host
        self.model = model
        view.processDelegate = self
        view.font = PaneTerminalView.font(size: model.state.fontSize)
        view.onClipboardWrite = { [weak self] in self?.serverCopied($0) }
        connect()
    }

    var isConnected: Bool { phase == .connected }
    var hasEnded: Bool { if case .ended = phase { true } else { false } }

    func toggleStats() {
        if let stats { model.release(stats); self.stats = nil } else { stats = model.retainStats(for: target, name: name) }
    }

    // MARK: Starting and stopping

    func reconnect(as newUser: String? = nil, keepUsername: Bool = false) {
        guard hasEnded else { return }
        if newUser != nil, stats != nil { toggleStats() }
        if let newUser { target = (try? SSHTarget(host: target.host, user: newUser, port: target.port)) ?? target }
        usernameToKeep = keepUsername ? newUser : nil
        view.prepareForReconnect()
        connect()
        view.window?.makeFirstResponder(view)
    }

    private func connect() {
        phase = .connecting
        askedForClipboard = false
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
            view.setProcessOutputHandler {
                // Before the login, the output is ssh's own and says nothing about the server.
                if let endpoint, SocketFolder.contains(socket) { contacts.note(endpoint) }
            }
            view.startProcess(
                executable: SSHPaths.ssh, args: PaneCommand.arguments(paths: model.options.paths, target: target, socket: socket),
                environment: environment.map { "\($0)=\($1)" }, currentDirectory: NSHomeDirectory())
            process = view.process.shellPid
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
        if let usernameToKeep { model.keepUsername(usernameToKeep, forServer: serverID) }
        usernameToKeep = nil
    }

    /// Ends ssh. Only this pane is affected.
    func close() {
        if stats != nil { toggleStats() }
        starting?.cancel()
        loginWatch?.cancel()
        view.processDelegate = nil
        if process > 0 { model.askpass?.forget(process) }
        view.terminate()
        if !socket.isEmpty { unlink(socket) }
    }

    private func didEnd(status: Int32?) {
        loginWatch?.cancel()
        model.askpass?.forget(process)
        process = 0
        unlink(socket)
        // ssh passes on the remote status only after a login. Its own failures are always 255.
        let loggedIn = isConnected || (status ?? 255) != 255
        let ending = PaneEnding(status: status, loggedIn: loggedIn, lines: view.lastLines, user: user, host: host)
        if case .disconnected = ending, let endpoint { model.contacts.forget(endpoint) }
        phase = .ended(ending)
        // Typing "exit" closes the pane. A session that ended by itself stays, so its last words can be read.
        if ending == .finished, view.hasInput { model.deck.close(pane: id) }
    }

    private func serverCopied(_ text: String) {
        guard model.state.allowsClipboard else { askedForClipboard = true; return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

extension TerminalPane: LocalProcessTerminalViewDelegate {
    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        self.title = String(title.filter { !$0.isNewline }.prefix(200))
    }
    func processTerminated(source: TerminalView, exitCode: Int32?) { didEnd(status: exitCode) }
    func processFailedToStart(source: TerminalView, error: LocalProcessError) { phase = .ended(.failed("ssh couldn't be started: \(error)")) }
}
