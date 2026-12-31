import AppKit
import Observation
import SSHineCore

/// One server's files, and everything that's being copied from or to it.
@Observable
final class FileBrowser: Identifiable {
    enum Phase { case connecting, ready, stopped(LoginProblem), failed(String) }

    enum Sheet: Identifiable {
        case newFolder, goToFolder, permissions([RemoteItem])
        var id: String {
            switch self {
            case .newFolder: "new"
            case .goToFolder: "go"
            case .permissions: "permissions"
            }
        }
    }

    enum Order: String { case name, size, date, permissions, owner }

    /// Some files can't be copied without replacing others.
    struct Question: Identifiable {
        let id = UUID()
        let plan: TransferPlan
        fileprivate let continuation: CheckedContinuation<ConflictChoice?, Never>
    }

    let target: SSHTarget
    let name: String
    let serverID: Server.ID
    private(set) var phase = Phase.connecting
    /// The list on screen, which takes the keyboard.
    @ObservationIgnored weak var list: NSView?
    private(set) var folder: RemotePath?
    private(set) var isLoading = false
    /// Goes up with every change to what the list shows.
    private(set) var version = 0
    private(set) var items: [RemoteItem] = []
    private(set) var hiddenCount = 0
    var selection: Set<RemotePath> = []
    private(set) var order = Order.name
    private(set) var isAscending = true
    /// Set to edit a name in the list.
    var renaming: RemotePath?
    var sheet: Sheet?
    /// Set to ask before deleting.
    var deleting: [RemoteItem]?
    /// Why the last thing didn't work.
    var problem: String?
    private(set) var questions: [Question] = []
    private(set) var transfers: [Transfer] = []
    private(set) var back: [RemotePath] = []
    private(set) var forward: [RemotePath] = []

    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored private var session: SFTPSession?
    /// Settings have changed, but something is still being copied.
    @ObservationIgnored private var isWaitingToLogIn = false
    @ObservationIgnored private var connecting: Task<Void, Never>?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var everything: [RemoteItem] = []
    /// Where to start: the folder from the last time, or the one from before the connection was lost.
    @ObservationIgnored private var start: RemotePath?

    init(target: SSHTarget, name: String, serverID: Server.ID, folder: String? = nil, model: AppModel) {
        self.target = target
        self.name = name
        self.serverID = serverID
        self.model = model
        start = folder.flatMap { RemotePath($0) }
        connect()
    }

    var isReady: Bool { if case .ready = phase { true } else { false } }
    var isStopped: Bool { if case .stopped = phase { true } else { false } }
    var isBusy: Bool { transfers.contains(where: \.isRunning) }
    var selectedItems: [RemoteItem] { items.filter { selection.contains($0.path) } }
    var folderToRestore: String? { (folder ?? start).flatMap { $0.isText ? $0.text : nil } }
    var showsHidden: Bool { model.state.showsHiddenFiles }

    // MARK: Connecting

    /// Also used to try again.
    /// With new settings, but not before what's being copied has arrived.
    func logInAgain() {
        isWaitingToLogIn = isBusy
        if !isBusy { connect() }
    }

    func connect(askingAgain: Bool = false) {
        connecting?.cancel()
        session?.stop()
        session = nil
        phase = .connecting
        problem = nil
        start = folder ?? start
        connecting = Task { [weak self, pool = model.pool!, target] in
            do {
                if askingAgain { await pool.allow(target) }
                let session = try await pool.openFiles(on: target)
                guard let self, !Task.isCancelled else { return session.stop() }
                self.session = session
                let first = try await firstFolder(session)
                guard !Task.isCancelled else { return }
                show(first.folder, first.items)
                phase = .ready
                model.sessionChanged()
                await session.waitForEnd()
                guard !Task.isCancelled, self.session === session else { return }
                self.session = nil
                phase = .failed("The connection to \(name) was lost.")
            } catch {
                guard let self, !Task.isCancelled else { return }
                if let problem = error as? LoginProblem { phase = problem.needsUser ? .stopped(problem) : .failed(problem.explanation) } else { phase = .failed(error.localizedDescription) }
            }
        }
    }

    private func firstFolder(_ session: SFTPSession) async throws -> (folder: RemotePath, items: [RemoteItem]) {
        // The old folder may have gone in the meantime.
        if let start, let items = try? await session.list(start) { return (start, items) }
        let home = try await session.home()
        return (home, try await session.list(home))
    }

    /// Stops everything, for good.
    func close() {
        connecting?.cancel()
        loading?.cancel()
        let wasBusy = isBusy
        cancelAll()
        guard let session else { return }
        self.session = nil
        // Unfinished files are deleted over the same connection.
        Task {
            if wasBusy { try? await Task.sleep(for: .seconds(2)) }
            session.stop()
        }
    }

    // MARK: Moving around

    func open(_ path: RemotePath) { visit(path) { [folder] in if let folder { $0.back.append(folder); $0.forward = [] } } }
    func goUp() { if let parent = folder?.parent { open(parent) } }
    func goBack() { if let path = back.last { visit(path) { [folder] in $0.back.removeLast(); if let folder { $0.forward.append(folder) } } } }
    func goForward() { if let path = forward.last { visit(path) { [folder] in $0.forward.removeLast(); if let folder { $0.back.append(folder) } } } }

    func reload() { if let folder { visit(folder, keepsSelection: true) { _ in } } }

    /// Takes what someone typed: a path from the top, from the home folder with "~", or from here.
    func open(typed text: String) {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let session, let folder else { return }
        Task {
            await attempt {
                let base = text.hasPrefix("~") ? try await session.home() : folder
                let rest = text.hasPrefix("~") ? String(text.dropFirst()) : text
                guard let path = RemotePath(rest.hasPrefix("/") && !text.hasPrefix("~") ? rest : base.text + "/" + rest) else { return }
                open(path)
            }
        }
    }

    private func visit(_ path: RemotePath, keepsSelection: Bool = false, arrived: @escaping (FileBrowser) -> Void) {
        guard let session else { return }
        loading?.cancel()
        isLoading = true
        loading = Task {
            await attempt {
                let real = try await session.resolve(path), items = try await session.list(real)
                try Task.checkCancellation()
                let isSame = real == folder, previous = folder
                if !isSame { arrived(self) }
                show(real, items, keepsSelection: keepsSelection || isSame)
                // On the way up, the keyboard carries on from the folder it came from, as in Finder.
                if let previous, previous.parent == real, items.contains(where: { $0.path == previous }) { selection = [previous] }
                model.sessionChanged()
            }
            if !Task.isCancelled { isLoading = false }
        }
    }

    /// Runs something that may fail, and says so if it does.
    private func attempt(_ work: () async throws -> Void) async {
        do { problem = nil; try await work() } catch is CancellationError {} catch {
            // Losing the connection is shown in a different way.
            if session?.end == nil { problem = error.localizedDescription }
        }
    }

    // MARK: The list

    private func show(_ folder: RemotePath, _ items: [RemoteItem], keepsSelection: Bool = false) {
        self.folder = folder
        everything = items
        if !keepsSelection { selection = [] }
        arrange()
    }

    func sort(by order: Order, ascending: Bool) {
        self.order = order
        isAscending = ascending
        arrange()
    }

    func toggleHidden() {
        model.setShowsHiddenFiles(!showsHidden)
        model.deck.browsers.forEach { $0.arrange() }
    }

    private func arrange() {
        let visible = showsHidden ? everything : everything.filter { !$0.name.isHidden }
        hiddenCount = everything.count - visible.count
        func byName(_ a: RemoteItem, _ b: RemoteItem) -> Bool { a.name.text.localizedStandardCompare(b.name.text) == .orderedAscending }
        func compare<Value: Comparable>(_ value: @escaping (RemoteItem) -> Value) -> (RemoteItem, RemoteItem) -> Bool {
            { a, b in value(a) == value(b) ? byName(a, b) : (value(a) < value(b)) == self.isAscending }
        }
        let areInOrder: (RemoteItem, RemoteItem) -> Bool = switch order {
        case .name: { byName($0, $1) == self.isAscending }
        // Folders don't have a size worth comparing.
        case .size: compare { $0.isFolder ? -1 : Double($0.real.size ?? 0) }
        case .date: compare { $0.attributes.modified ?? 0 }
        case .permissions: compare { $0.attributes.permissionText }
        case .owner: compare(\.owner)
        }
        items = visible.sorted(by: areInOrder)
        selection.formIntersection(items.map(\.path))
        version += 1
    }

    // MARK: Changing files

    func makeFolder(named text: String) {
        guard let session, let folder else { return }
        guard let name = RemoteName(text.trimmingCharacters(in: .whitespaces)) else { problem = "“\(text)” can't be the name of a folder."; return }
        change(selecting: folder.appending(name)) { try await session.makeFolder(folder.appending(name)) }
    }

    func rename(_ item: RemoteItem, to text: String) {
        renaming = nil
        guard let session, let folder, text != item.name.text else { return }
        guard let name = RemoteName(text) else { problem = "“\(text)” can't be a file name."; return }
        change(selecting: folder.appending(name)) { try await session.rename(item.path, to: folder.appending(name)) }
    }

    func setPermissions(_ permissions: UInt32, of items: [RemoteItem]) {
        guard let session else { return }
        change {
            for item in items { do { try await session.setPermissions(permissions, of: item.path) } catch let error as SFTPStatus { throw FileIssue(name: item.name.text, reason: error.localizedDescription) } }
        }
    }

    private func change(selecting path: RemotePath? = nil, _ work: @escaping () async throws -> Void) {
        Task {
            await attempt {
                do { try await work() } catch { reloadQuietly(); throw error }
                if let path { selection = [path] }
                reloadQuietly()
            }
        }
    }

    /// Without taking away the message about what went wrong.
    private func reloadQuietly() {
        guard let session, let folder else { return }
        Task {
            guard let items = try? await session.list(folder), self.folder == folder else { return }
            show(folder, items, keepsSelection: true)
        }
    }

    func delete(_ items: [RemoteItem]) {
        guard let session else { return }
        let transfer = Transfer(.delete, name: Self.title(items.map(\.name.text)))
        begin(transfer) { progress in
            var issues: [FileIssue] = []
            for item in items { issues += try await session.delete(item) { progress.addFile() } }
            return issues
        }
    }

    // MARK: Copying

    func upload(_ files: [URL], to destination: RemotePath? = nil) {
        guard let session, let folder = destination ?? folder, !files.isEmpty else { return }
        let transfer = Transfer(.upload, name: Self.title(files.map(\.lastPathComponent)))
        begin(transfer) { [weak self] progress in
            let plan = try await session.planUpload(files.map(\.path), to: folder)
            guard let choice = await self?.choice(for: plan) else { throw CancellationError() }
            return try await session.run(plan, conflicts: choice, progress: progress)
        }
    }

    func download(_ items: [RemoteItem], to folder: URL) {
        guard let session, !items.isEmpty else { return }
        let transfer = Transfer(.download, name: Self.title(items.map(\.name.text)))
        begin(transfer) { [weak self] progress in
            let plan = try await session.planDownload(items, to: folder.path)
            guard let choice = await self?.choice(for: plan) else { throw CancellationError() }
            return try await session.run(plan, conflicts: choice, progress: progress)
        }
    }

    /// For something dragged to Finder, which has already chosen the place. `done` is told how it went.
    func download(_ item: RemoteItem, as file: URL, done: @escaping @Sendable ((any Error)?) -> Void) {
        guard let session else { return done(SFTPError.ended(.failed("The connection was lost."))) }
        begin(Transfer(.download, name: item.name.text), done: done) { progress in
            let plan = try await session.planDownload(item, as: file.path)
            // Finder doesn't expect to wait for an answer, and nothing may be replaced without one.
            return try await session.run(plan, conflicts: .keepBoth, progress: progress)
        }
    }

    func downloadSelection() {
        let items = selectedItems
        guard !items.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.prompt = "Download"
        panel.message = "Choose where to put \(Self.title(items.map(\.name.text)))"
        if panel.runModal() == .OK, let url = panel.url { download(items, to: url) }
    }

    func chooseUpload() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = showsHidden
        panel.prompt = "Upload"
        panel.message = "Choose what to copy to \(folder?.display ?? name)"
        if panel.runModal() == .OK { upload(panel.urls) }
    }

    private func choice(for plan: TransferPlan) async -> ConflictChoice? {
        guard !plan.taken.isEmpty else { return .skip }
        return await withCheckedContinuation { questions.append(Question(plan: plan, continuation: $0)) }
    }

    /// Nil stops the whole copy. Only the first answer to a question counts.
    func answer(_ question: Question, _ choice: ConflictChoice?) {
        guard let index = questions.firstIndex(where: { $0.id == question.id }) else { return }
        questions.remove(at: index).continuation.resume(returning: choice)
    }

    private func begin(_ transfer: Transfer, done: @escaping @Sendable ((any Error)?) -> Void = { _ in },
                       _ work: @escaping @Sendable (TransferProgress) async throws -> [FileIssue]) {
        transfers.append(transfer)
        transfer.start(work) { [weak self] error in
            done(error)
            guard let self else { return }
            // What worked shows in the list. What didn't stays until someone has seen it.
            if isWaitingToLogIn { logInAgain() } else if transfer.kind != .download { reloadQuietly() }
            if transfer.phase != .finished([]) { return }
            Task {
                try? await Task.sleep(for: .seconds(3))
                self.dismiss(transfer)
            }
        }
    }

    func dismiss(_ transfer: Transfer) { transfers.removeAll { $0 === transfer } }

    func cancelAll() {
        questions.forEach { answer($0, nil) }
        transfers.forEach { $0.cancel() }
    }

    private static func title(_ names: [String]) -> String { names.count == 1 ? names[0] : "\(names.count) items" }
}

/// Something that takes a while, as the list at the bottom shows it.
@Observable
final class Transfer: Identifiable {
    enum Kind { case upload, download, delete }
    enum Phase: Equatable { case preparing, running, finished([FileIssue]), failed(String), cancelled }

    let kind: Kind
    let name: String
    private(set) var phase = Phase.preparing
    private(set) var numbers = TransferProgress.Numbers()
    /// Bytes per second.
    private(set) var speed: Double = 0

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var watch: Task<Void, Never>?

    init(_ kind: Kind, name: String) {
        self.kind = kind
        self.name = name
    }

    var isRunning: Bool { phase == .preparing || phase == .running }

    func start(_ work: @escaping @Sendable (TransferProgress) async throws -> [FileIssue], ended: @escaping ((any Error)?) -> Void) {
        let progress = TransferProgress()
        watch = Task { [weak self] in
            // Often enough to look alive, and seldom enough to cost nothing.
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                self?.update(progress.numbers, after: 0.25)
            }
        }
        task = Task {
            var failure: (any Error)?
            do {
                let issues = try await work(progress)
                phase = .finished(issues)
                failure = issues.first
            } catch is CancellationError {
                phase = .cancelled
                failure = CocoaError(.userCancelled)
            } catch {
                phase = .failed(error.localizedDescription)
                failure = error
            }
            watch?.cancel()
            numbers = progress.numbers
            ended(failure)
        }
    }

    func cancel() { if isRunning { task?.cancel() } }

    private func update(_ new: TransferProgress.Numbers, after seconds: Double) {
        guard isRunning else { return }
        let now = Double(new.bytes - numbers.bytes) / seconds
        speed = speed == 0 ? now : speed * 0.8 + now * 0.2
        if new != numbers { numbers = new }
        if new != .init() { phase = .running }
    }
}
