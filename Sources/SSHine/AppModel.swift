import AppKit
import SSHineCore
import Network
import Observation

@Observable
final class AppModel {
    private(set) var snapshot = CatalogSnapshot()
    private(set) var hasLoaded = false
    private(set) var reports: [Endpoint: CheckReport] = [:]
    private(set) var logins: [SSHTarget: LoginReport] = [:]
    /// From the last login to each server, whether a terminal or the app made it. The targets have no username.
    private var keyExchanges: [SSHTarget: KeyExchange] = [:]
    /// One per server, however many tabs show it.
    private(set) var liveStats: [SSHTarget: LiveStats] = [:]
    /// False while nothing of the app can be seen, so that nothing needs to move.
    private(set) var isVisible = true
    private(set) var state: SavedState
    /// What's shown while no tab is.
    enum Page: Hashable { case overview, server(Server.ID) }
    private(set) var page = Page.overview
    var showsHidden = false
    /// Something that didn't work, for an alert.
    struct Trouble { let title: String, text: String }
    var trouble: Trouble?
    /// Set to ask for a group name. The server, if any, moves into the new group.
    var newGroupRequest: NewGroupRequest?
    /// True while the field for opening something is on screen.
    private(set) var showsOpener = false

    func showOpener() {
        // Not behind a question that has to be answered first.
        guard !showsOpener, NSApp.windows.first(where: \.isMain)?.attachedSheet == nil else { return }
        EarlyKeys.hold()
        showsOpener = true
    }

    func hideOpener() { showsOpener = false }

    /// Goes up when the overview should get the keyboard.
    private(set) var overviewFocusRequests = 0

    /// Set to show the settings or password sheet for a server.
    /// Set to look at a change to ~/.ssh/config before it's made.
    var configRequest: ConfigRequest?
    /// Set to put the keyboard in a field of the inspector.
    var inspectorFocus: SettingsField?
    @ObservationIgnored private var drafts: [Server.ID: SettingsDraft] = [:]
    var passwordRequest: PasswordAccount?
    var connectAsRequest: Server?
    var keyRequest: Server?
    /// Set to compare a server's host keys with the ones stored here.
    var compareRequest: Server?
    /// Set to show the sheet for a new snippet, or for changing one.
    var snippetRequest: SnippetRequest?
    var showsSnippets = false
    /// Goes up when a saved password changes, because views can't watch the Keychain.
    private(set) var passwordChanges = 0

    struct NewGroupRequest { var server: Server.ID? }
    struct SnippetRequest: Identifiable { let id = UUID(); var snippet: Snippet? }

    let deck = TerminalDeck()
    let passwords: PasswordStore
    let contacts = ContactLog()
    @ObservationIgnored private(set) var askpass: AskpassServer?
    @ObservationIgnored private var socketFolder = NSTemporaryDirectory()
    @ObservationIgnored private var socketCount = 0
    @ObservationIgnored private let loginEnvironment = Task { await LoginShell.environment() }
    /// Nil until the login shell has answered. The list doesn't wait for it.
    @ObservationIgnored private var knownEnvironment: [String: String]?

    let options: LaunchOptions
    @ObservationIgnored private let store: StateStore
    @ObservationIgnored private let monitor: OnlineMonitor
    @ObservationIgnored private(set) var pool: ConnectionPool!
    @ObservationIgnored private var loginMonitor: LoginMonitor!
    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var savingSession: Task<Void, Never>?
    /// True from when someone asks for a check until it's done. Routine checks say nothing.
    private(set) var isCheckingAll = false

    init(options: LaunchOptions = .current) {
        self.options = options
        store = StateStore(folder: options.stateFolder)
        let saved = store.load()
        state = saved
        monitor = OnlineMonitor(interval: max(60, saved.checkInterval), contacts: contacts)
        // Demo passwords stay apart from real ones.
        passwords = PasswordStore(service: "io.github.elliptic1503.sshine" + (options.paths.isOverride ? ".demo" : ""))
        deck.model = self
        start()
    }

    private func start() {
        reload()
        Task { [weak self, loginEnvironment] in
            let environment = await loginEnvironment.value
            guard let self else { return }
            knownEnvironment = environment
            // Match exec and ProxyCommand may only work with the shell's PATH.
            if environment["PATH"] != ProcessInfo.processInfo.environment["PATH"] { reload() }
        }
        do {
            socketFolder = try SocketFolder.prepare()
            let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/sshine-askpass").path
            askpass = try AskpassServer(socketPath: newSocketPath(), helper: helper)
        } catch {
            report("Saved passwords won't be used until you restart SSHine", error)
        }
        let stopped = Dictionary(state.loginStops.map { ($0.target, $0.problem) }) { $1 }
        let savedPasswords: ConnectionPool.Passwords = { [passwords] account in
            guard passwords.hasPassword(for: account) else { return nil }
            return { passwords.password(for: account) }
        }
        let pool = ConnectionPool(
            paths: options.paths, stopped: stopped, askpass: askpass, contacts: contacts,
            environment: { [loginEnvironment] in await loginEnvironment.value },
            newSocket: { @MainActor [weak self] in self?.newSocketPath() ?? "" }, passwords: savedPasswords)
        let loginMonitor = LoginMonitor(checker: pool, interval: state.loginInterval, stopped: stopped)
        self.pool = pool
        self.loginMonitor = loginMonitor
        Task { [weak self, updates = monitor.updates] in
            for await reports in updates { self?.receive(reports) }
        }
        Task { [weak self, updates = loginMonitor.updates] in
            for await logins in updates { self?.logins = logins; self?.noteConcerns() }
        }
        Task { [weak self, updates = pool.keyExchanges] in
            for await (target, exchange) in updates { self?.note(exchange, for: target) }
        }
        Task { [weak self, updates = pool.stopUpdates] in
            for await stops in updates {
                self?.change { $0.loginStops = stops.map { .init(target: $0, problem: $1) }.sorted { $0.target.display < $1.target.display } }
                self?.noteConcerns()
            }
        }
        let center = NSWorkspace.shared.notificationCenter
        for (name, asleep) in [(NSWorkspace.willSleepNotification, true), (NSWorkspace.didWakeNotification, false)] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [monitor] _ in
                Task {
                    await monitor.setAsleep(asleep)
                    await loginMonitor.setAsleep(asleep)
                    await pool.closeAll()
                }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isVisible = NSApp.occlusionState.contains(.visible) }
        })
        pathMonitor.pathUpdateHandler = { [monitor, pretendsToBeOffline = options.pretendsToBeOffline] path in
            let available = path.status == .satisfied && !pretendsToBeOffline
            Task {
                await monitor.setNetworkAvailable(available)
                await loginMonitor.setNetworkAvailable(available)
                if !available { await pool.closeAll() }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "network-path"))
        deck.restore(state.session)
        if state.reconnects { deck.reconnectAll(except: Set(stopped.keys)) }
    }

    private func receive(_ new: [Endpoint: CheckReport]) {
        let old = reports
        reports = new
        if isCheckingAll, !new.values.contains(where: \.isChecking) { isCheckingAll = false }
        noteConcerns()
        // A server that has just come back may have rebooted, so what the last login check said is out of date.
        let back = new.filter { $0.value.outcome?.saysOnline == true && old[$0.key]?.outcome?.saysOffline == true }.keys
        if !back.isEmpty {
            let targets = Set(checkedByLogin.filter { $0.resolved.map { back.contains($0.endpoint) } ?? false }.map(\.target))
            Task { [loginMonitor] in await loginMonitor?.checkSoon(targets) }
        }
    }

    // MARK: Reopening tabs

    /// Waits a moment, because dragging a divider changes the session many times a second.
    func sessionChanged() {
        savingSession?.cancel()
        savingSession = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { self?.saveSession() }
        }
    }

    func saveSession() {
        savingSession?.cancel()
        let session = deck.session
        if session != state.session { change { $0.session = session } }
    }

    func setShowsHiddenFiles(_ shows: Bool) { change { $0.showsHiddenFiles = shows } }

    func setReconnects(_ reconnects: Bool) { change { $0.reconnects = reconnects } }

    // MARK: Snippets

    func save(_ snippet: Snippet) {
        change { state in
            if let index = state.snippets.firstIndex(where: { $0.id == snippet.id }) { state.snippets[index] = snippet } else { state.snippets.append(snippet) }
        }
    }

    func deleteSnippet(_ id: Snippet.ID) { change { $0.snippets.removeAll { $0.id == id } } }

    func moveSnippet(_ id: Snippet.ID, by offset: Int) {
        change { state in
            guard let index = state.snippets.firstIndex(where: { $0.id == id }), state.snippets.indices.contains(index + offset) else { return }
            state.snippets.swapAt(index, index + offset)
        }
    }

    /// Called when the app quits. ssh would close the connections by itself, but only after a minute.
    func closeBackgroundConnections() {
        let done = DispatchSemaphore(value: 0), wasCopying = deck.browsers.contains(where: \.isBusy)
        deck.browsers.forEach { $0.cancelAll() }
        Task.detached { [pool] in
            // Unfinished files on the server are deleted over the same connection.
            if wasCopying { try? await Task.sleep(for: .milliseconds(500)) }
            await pool?.closeAll()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 1.5)
    }

    // MARK: Server list

    func reload() {
        loading?.cancel()
        loading = Task { [weak self, options, added = state.added, knownEnvironment] in
            let loader = CatalogLoader(paths: options.paths, environment: knownEnvironment)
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

    private func reloadNow() async {
        reload()
        await loading?.value
    }

    private func show(_ snapshot: CatalogSnapshot) {
        self.snapshot = snapshot
        hasLoaded = true
        details = RowDetail.all(snapshot.servers)
        // A server that was just typed isn't in the list until the next load.
        if case .server(let id) = page, server(id) == nil { page = .overview }
        updateMonitoredEndpoints()
        noteConcerns()
    }

    /// What tells a server apart from the others, if its name doesn't.
    private(set) var details: [Server.ID: String] = [:]
    var sections: [ServerSection] { ServerSection.all(snapshot.servers, state: state, showsHidden: showsHidden) }
    var visibleServers: [Server] { snapshot.servers.filter { !state.hidden.contains($0.id) } }

    var hiddenCount: Int { snapshot.servers.count { state.hidden.contains($0.id) } }

    func server(_ id: Server.ID?) -> Server? { id.flatMap { id in snapshot.servers.first { $0.id == id } } }

    // MARK: What's shown

    /// The page or tab on screen. The sidebar always agrees with it.
    var shown: Page { deck.currentServerID.map { .server($0) } ?? page }

    /// The server that menus, the inspector and the toolbar are about.
    var current: Server? { if case .server(let id) = shown { server(id) } else { nil } }

    /// Goes to a server's tab if it has one, and to its page if not.
    func show(_ new: Page, takesKeyboard: Bool = false) {
        if case .server(let id) = new, deck.show(server: id, takesKeyboard: takesKeyboard) { return }
        page = new
        deck.show(nil)
    }

    func showOverview() {
        show(.overview)
        overviewFocusRequests += 1
    }

    /// Gives the keyboard back to the page that's shown.
    func focusPage() { overviewFocusRequests += 1 }

    // MARK: What needs attention

    func concerns(of server: Server) -> [Concern] {
        guard !state.hidden.contains(server.id) else { return [] }
        return Concern.all(status: status(of: server), login: lastLogin(of: server), disk: state.fullDisks[server.id])
    }

    func since(_ concern: Concern, _ server: Server) -> Date? { state.concerns.start(of: concern.kind, for: server.id) }

    func mark(of server: Server) -> Mark { mark(of: server, concerns(of: server)) }

    func mark(of server: Server, _ concerns: [Concern]) -> Mark {
        concerns.first.map { .concern($0.kind) } ?? (status(of: server).state == .unknown ? .unknown : .online)
    }

    /// A changed host key counts wherever it was found. Other refusals only matter to login checks, because
    /// a terminal can still ask for a password.
    private func lastLogin(of server: Server) -> LoginReport? {
        if let login = login(of: server) { return login }
        let hasChangedKey = state.loginStops.contains { $0.target == server.target && $0.problem == .hostKeyChanged }
            || deck.panes.values.contains { $0.serverID == server.id && $0.phase == .ended(.hostKeyChanged) }
        return hasChangedKey ? LoginReport(problem: .hostKeyChanged) : nil
    }

    /// Remembers when each problem was first seen. Most checks find nothing new, and then nothing is saved.
    func noteConcerns() {
        var log = state.concerns
        for server in visibleServers {
            let noticeable = Concern.noticeable(status: status(of: server), login: login(of: server), checksLogins: state.loginChecks.contains(server.id))
            log.note(concerns(of: server), noticeable: noticeable, for: server.id)
        }
        if log != state.concerns { change { $0.concerns = log } }
    }

    /// Live numbers are the only thing that looks at disks, so what they saw last is kept.
    func note(_ disks: [StatsFrame.Disk], on target: SSHTarget) {
        guard !disks.isEmpty else { return }
        let warning = DiskWarning(disks, seen: .now)
        for server in snapshot.servers where server.target == target {
            let old = state.fullDisks[server.id]
            // The size changes all the time, but it's only worth saving once it would look different.
            guard old?.mount != warning?.mount || old?.space.fraction.wholePercent != warning?.space.fraction.wholePercent else { continue }
            change { $0.fullDisks[server.id] = warning }
            noteConcerns()
        }
    }

    // MARK: Status

    func status(of server: Server) -> ServerStatus {
        if state.hidden.contains(server.id) { return ServerStatus(state: .unknown, evidence: "Hidden servers aren't checked.") }
        let login = login(of: server), isIndirect = server.resolved?.indirectRoute != nil
        if state.checkInterval == 0, !isIndirect, server.problem == nil, login?.loggedInAt == nil {
            return ServerStatus(state: .unknown, evidence: "Online checks are turned off in Settings.")
        }
        var status = ServerStatus(server: server, report: server.resolved.flatMap { reports[$0.endpoint] }, login: login)
        if isIndirect, status.state != .online, status.state != .rebootNeeded,
           deck.panes.values.contains(where: { $0.serverID == server.id && $0.isConnected }) {
            status = ServerStatus(state: .online, evidence: "A terminal here is connected to it.")
        }
        return status
    }

    /// What login checks know, if they're on or live numbers have just logged in.
    func login(of server: Server) -> LoginReport? {
        state.loginChecks.contains(server.id) || liveStats[server.target] != nil ? logins[server.target] : nil
    }

    /// Login checks of a server have stopped until someone looks at it.
    func hasStoppedLogin(_ server: Server) -> Bool {
        state.loginChecks.contains(server.id) && !state.hidden.contains(server.id) && logins[server.target]?.problem?.needsUser == true
    }

    /// Nil until something has logged in.
    func keyExchange(of server: Server) -> KeyExchange? { keyExchanges[server.target.withoutUser] }

    func note(_ exchange: KeyExchange, for target: SSHTarget) {
        // Most logins bring nothing new, and then no view needs to look again.
        if keyExchanges[target.withoutUser] != exchange { keyExchanges[target.withoutUser] = exchange }
    }

    func isChecking(_ server: Server) -> Bool { server.resolved.flatMap { reports[$0.endpoint] }?.isChecking ?? false }

    func canCheck(_ server: Server) -> Bool {
        state.checkInterval > 0 && !state.hidden.contains(server.id) && server.resolved != nil && server.resolved?.indirectRoute == nil
    }

    private func updateMonitoredEndpoints() {
        let endpoints = Set(snapshot.servers.filter(canCheck).compactMap { $0.resolved?.endpoint })
        let targets = Set(checkedByLogin.map(\.target))
        Task { [loginMonitor] in
            await monitor.setEndpoints(endpoints)
            await loginMonitor?.setTargets(targets)
        }
    }

    func checkNow(_ servers: [Server]) {
        let endpoints = Set(servers.filter(canCheck).compactMap { $0.resolved?.endpoint })
        let targets = Set(servers.map(\.target)).intersection(checkedByLogin.map(\.target))
        Task { [loginMonitor] in
            await monitor.checkNow(endpoints)
            await loginMonitor?.checkSoon(targets)
        }
    }

    // MARK: Login checks

    private var checkedByLogin: [Server] {
        snapshot.servers.filter { state.loginChecks.contains($0.id) && !state.hidden.contains($0.id) && $0.resolved != nil }
    }

    func setLoginChecks(_ enabled: Bool, for server: Server) {
        change { if enabled { $0.loginChecks.insert(server.id) } else { $0.loginChecks.remove(server.id) } }
        updateMonitoredEndpoints()
        // Turning them on is asking for a try, even if an earlier one was refused.
        if enabled { retryLogin(server.target) } else { forgetLogin(server.target) }
    }

    func setLoginInterval(_ interval: TimeInterval) {
        change { $0.loginInterval = interval }
        Task { [loginMonitor] in await loginMonitor?.setInterval(interval) }
    }

    func retryLogin(_ target: SSHTarget) {
        Task { [pool, loginMonitor] in
            await pool?.allow(target)
            await loginMonitor?.checkNow(target)
        }
    }

    /// Whoever changes how to log in wants to know if it works now, so a refused login gets one new try.
    private func loginChanged(for target: SSHTarget, logsInAgain: Bool = false) {
        if checkedByLogin.contains(where: { $0.target == target }) { retryLogin(target) } else { Task { [pool] in await pool?.allow(target) } }
        liveStats[target]?.retry()
        deck.browsers.filter { $0.target == target && ($0.isStopped || logsInAgain) }.forEach { $0.logInAgain() }
    }

    /// A login that was refused before may work with the new key.
    func keyInstalled(on target: SSHTarget) { loginChanged(for: target) }

    /// Nil if ssh should ask in the terminal instead.
    func socketWithSavedPassword(for server: Server) async -> String? {
        guard let resolved = server.resolved, hasPassword(for: PasswordAccount(resolved)) else { return nil }
        return try? await pool.socket(for: server.target)
    }

    var keySetup: KeySetup { KeySetup(paths: options.paths) }

    func keyChoice(for server: Server) async -> KeyChoice {
        // Asking means logging in to a jump host, and one that has refused is left alone.
        let isRefused = server.resolved?.indirectRoute != nil && state.loginStops.contains { $0.target == server.target }
        return await hostKeyTool.keyChoice(for: server, asksServer: !isRefused)
    }

    func checkLogin(_ target: SSHTarget) { Task { [loginMonitor] in await loginMonitor?.checkNow(target) } }

    private func forgetLogin(_ target: SSHTarget) {
        guard !checkedByLogin.contains(where: { $0.target == target }) else { return }
        Task { [loginMonitor] in await loginMonitor?.forget(target) }
    }

    // MARK: Live stats

    /// Every caller has to give it back with `release`.
    func retainStats(for target: SSHTarget, name: String) -> LiveStats {
        let stats = liveStats[target] ?? LiveStats(target: target, name: name, model: self)
        liveStats[target] = stats
        stats.users += 1
        return stats
    }

    func release(_ stats: LiveStats) {
        stats.users -= 1
        guard stats.users <= 0, liveStats[stats.target] === stats else { return }
        stats.stop()
        liveStats[stats.target] = nil
        forgetLogin(stats.target)
    }

    /// From a server's page or its files, they need its terminal first.
    func toggleNumbers() {
        if deck.pane != nil { deck.toggleNumbers() } else if let server = current { showNumbers(of: server) }
    }

    func showNumbers(of server: Server) {
        open(server)
        deck.setShowsNumbers(true)
    }

    func setNumbersWidth(_ width: Double) { change { $0.numbersWidth = width.rounded() } }

    /// With the window closed nobody can see the numbers, so the loop on the server has to stop as well.
    func setWindowOpen(_ isOpen: Bool) { liveStats.values.forEach { isOpen ? $0.start() : $0.stop() } }

    /// Never does nothing: without a server to open again, it asks for one.
    func newTab() { if let current { connect(to: current) } else { showOpener() } }

    func checkAll() {
        isCheckingAll = visibleServers.contains(where: canCheck)
        checkNow(snapshot.servers)
    }

    // MARK: Saved state

    private func change(_ edit: (inout SavedState) -> Void) {
        edit(&state)
        do { try store.save(state) } catch { report("SSHine couldn't save your changes", error) }
    }

    func report(_ title: String, _ error: any Error) { trouble = Trouble(title: title, text: error.localizedDescription) }

    func setCheckInterval(_ interval: TimeInterval) {
        change { $0.checkInterval = interval }
        if interval > 0 { Task { await monitor.setInterval(interval) } }
        updateMonitoredEndpoints()
    }

    func setHidden(_ hidden: Bool, _ server: Server.ID) {
        change { if hidden { $0.hidden.insert(server) } else { $0.hidden.remove(server) } }
        if hidden, !showsHidden, page == .server(server) { page = .overview }
        updateMonitoredEndpoints()
    }

    /// Also takes it out of the pinned ones, because that's where someone dragged it from.
    func move(_ server: Server.ID, toGroup group: UUID?, before next: Server.ID? = nil) {
        change { $0.unpin(server); $0.move(server, toGroup: group, before: next) }
    }

    func pin(_ server: Server.ID, before next: Server.ID? = nil) { change { $0.pin(server, before: next) } }
    func unpin(_ server: Server.ID) { change { $0.unpin(server) } }

    func moveGroup(_ id: UUID, by offset: Int) {
        change { state in
            guard let index = state.groups.firstIndex(where: { $0.id == id }), state.groups.indices.contains(index + offset) else { return }
            state.groups.swapAt(index, index + offset)
        }
    }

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

    /// Connects to something that was typed, which may be a server in the list or a new one.
    func connect(toTyped target: SSHTarget, inSplit: Bool = false) {
        let token = HostToken(host: target.host, port: target.port ?? 22), id: Server.ID
        if let existing = snapshot.servers.first(where: {
            $0.name.lowercased() == token.text || $0.otherNames.contains { $0.lowercased() == token.text } || $0.id == token.text
        }) {
            id = existing.id
        } else {
            change { state in
                state.added.removeAll { HostToken(host: $0.host, port: $0.port ?? 22) == token }
                state.added.append(target)
            }
            reload()
            id = token.text
        }
        // The new row isn't in the list yet, and typed options count even for a known server.
        var server = snapshot.servers.first { $0.id == id } ?? Server(typed: target)
        if target.user != nil || target.port != nil { server.target = target }
        connect(to: server, inSplit: inSplit)
    }

    /// Always a new terminal.
    func connect(to server: Server, inSplit: Bool = false) {
        change { $0.opened(server.id) }
        if inSplit { deck.openInSplit(server) } else { deck.open(server) }
    }

    /// Goes to the terminal that's already open, or opens one.
    func open(_ server: Server) {
        if deck.show(terminalOf: server) { change { $0.opened(server.id) } } else { connect(to: server) }
    }

    func openFiles(_ server: Server) {
        change { $0.opened(server.id) }
        deck.openFiles(server)
    }

    func connect(to server: Server, as user: String) {
        do {
            var server = server
            server.target = try SSHTarget(host: server.target.host, user: user, port: server.target.port)
            connect(to: server)
        } catch { report("SSHine didn't connect", error) }
    }

    func compareKeys(ofServer id: Server.ID) { compareRequest = server(id) }

    /// Stored keys are gone, so what the server offers next is new and gets looked at by a person.
    func removeHostKeys(of server: Server) async {
        do {
            try await hostKeyTool.removeKeys(of: server)
            loginChanged(for: server.target)
        } catch { report("The stored keys weren't removed", error) }
        reload()
    }

    func setShowsTabBar(_ shows: Bool) { change { $0.showsTabBar = shows } }
    func setShowsInspector(_ shows: Bool) { if shows != state.showsInspector { change { $0.showsInspector = shows } } }

    func environment() async -> [String: String] { await loginEnvironment.value }

    var hostKeyTool: HostKeyTool { HostKeyTool(paths: options.paths, environment: knownEnvironment) }

    /// Short, and starting with this app's process id so that leftovers can be recognised.
    func newSocketPath() -> String {
        socketCount += 1
        return "\(socketFolder)/\(getpid())-\(socketCount)"
    }

    // MARK: Settings shared with ssh

    var shared: SharedConfig { SharedConfig(paths: options.paths, environment: knownEnvironment) }

    func draft(of server: Server) -> SettingsDraft {
        if let draft = drafts[server.id] { return draft }
        let draft = SettingsDraft(server)
        drafts[server.id] = draft
        return draft
    }

    /// Once it's saved, the next one starts from what's in the files.
    func forgetDraft(of server: Server) {
        if let new = self.server(server.id), let draft = drafts[server.id] { draft.revert(); draft.refresh(new) } else { drafts[server.id] = nil }
    }

    /// The change to ~/.ssh/config that saving needs, if any, so it can be shown first.
    func neededConfigChange() throws -> SharedConfig.Change? { try shared.planSetUp() }

    func saveSettings(_ settings: ServerSettings, for server: Server, ownName: String?, change: SharedConfig.Change?) async throws {
        var settings = settings, config = try shared.load()
        var names = snapshot.settingNames(for: server)
        if let ownName {
            guard !snapshot.servers.contains(where: { $0.configNames.contains(ownName) }) else {
                throw ResolveError(message: "Another server is already called “\(ownName)”.")
            }
            settings.hostName = server.resolved?.hostname ?? server.target.host
            settings.port = settings.port ?? server.resolved?.port
            names = [ownName]
        } else if let hostName = server.settings?.hostName {
            settings.hostName = hostName
        }
        // Lines added by hand stay, unless everything is being removed.
        if !settings.isEmpty { settings.keepExtraLines(from: config.settings(for: names.first ?? "")) }
        config.set(settings, for: names)
        try await shared.save(config, change: change, edited: names, servers: snapshot.servers)
        if let ownName {
            self.change { $0.rename(server.id, to: ownName) }
            deck.renameServer(server.id, to: ownName)
            if page == .server(server.id) { page = .server(ownName) }
        }
        await reloadNow()
        // The shared connection may still use the old settings, which may even lead to another machine.
        await pool.retire(server.target)
        keyExchanges[server.target.withoutUser] = nil
        loginChanged(for: server.target, logsInAgain: true)
    }

    /// Called after a login with another username has worked.
    func keepUsername(_ user: String, forServer id: Server.ID) {
        guard let server = server(id) else { return }
        var settings = server.settings ?? ServerSettings()
        settings.user = user
        keep(settings, for: server)
    }

    /// Called once a key has been proved to work, if it should be used from now on.
    func keepKey(_ key: KeyFile, usingKeychain: Bool, for server: Server) {
        let server = self.server(server.id) ?? server
        var settings = server.settings ?? ServerSettings()
        settings.identityFile = (key.path as NSString).abbreviatingWithTildeInPath
        // This is how it was proved. With a full agent, ssh might otherwise be thrown out before it gets to this key.
        settings.identitiesOnly = true
        if usingKeychain { settings.useKeychain = true }
        // It was put in this account, which may only have been typed to connect.
        settings.user = settings.user ?? server.target.user
        keep(settings, for: server)
    }

    /// Saves straight away if nobody needs to look at it first.
    private func keep(_ settings: ServerSettings, for server: Server) {
        var settings = settings
        if settings.port == nil { settings.port = server.target.port }
        do {
            // The first change to the config, and a server without a name of its own, need a look first.
            if snapshot.needsOwnName(server) {
                draft(of: server).fields = SettingsFields(settings, target: server.target)
                return editSettings(of: server, .name)
            }
            if let change = try neededConfigChange() {
                configRequest = ConfigRequest(server: server, settings: settings, ownName: nil, change: change)
                return
            }
        } catch { return report("The settings weren't saved", error) }
        Task {
            do { try await saveSettings(settings, for: server, ownName: nil, change: nil) } catch { report("The settings weren't saved", error) }
        }
    }

    func undoSharedConfig(_ change: SharedConfig.Change?) {
        do {
            // The Trash rather than gone, because it holds everything that was set up.
            try shared.undo(change) { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
        } catch { report("Not everything was undone", error) }
        reload()
    }

    /// Puts the Include line back at the top.
    func repairSharedConfig(_ change: SharedConfig.Change) async throws {
        let config = try shared.load()
        try await shared.save(config, change: change, edited: [], servers: [])
        reload()
    }

    // MARK: Passwords

    func hasPassword(for account: PasswordAccount) -> Bool {
        _ = passwordChanges
        return passwords.hasPassword(for: account)
    }

    func savePassword(_ password: String, for account: PasswordAccount) throws {
        try passwords.save(password, for: account)
        passwordChanges += 1
        for server in snapshot.servers where server.resolved.map({ PasswordAccount($0) }) == account { loginChanged(for: server.target) }
    }

    func removePassword(for account: PasswordAccount) {
        do { try passwords.remove(account) } catch { report("The password is still in your Keychain", error) }
        passwordChanges += 1
    }

    // MARK: Terminal settings

    func setFontSize(_ size: Double) {
        change { $0.fontSize = min(40, max(8, size)) }
        deck.setFontSize(state.fontSize)
    }
    func setAllowsClipboard(_ allowed: Bool) { change { $0.allowsClipboard = allowed } }
    func setConfirmsClosing(_ confirms: Bool) { change { $0.confirmsClosing = confirms } }

    // MARK: Commands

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
