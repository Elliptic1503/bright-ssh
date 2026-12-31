import Foundation

/// Keeps the app's settings where plain ssh sees them too: in sshine.conf, which one
/// Include line at the top of ~/.ssh/config brings in. ssh uses the first value it finds.
public struct SharedConfig: Sendable {
    let paths: SSHPaths
    let environment: [String: String]?

    public init(paths: SSHPaths, environment: [String: String]? = nil) {
        self.paths = paths
        self.environment = environment
    }

    public var appFile: String { paths.folder + "/sshine.conf" }

    /// The only line the app ever adds to the main config.
    public var includeLine: String {
        paths.isOverride ? "Include \"\(appFile)\"" : "Include ~/.ssh/sshine.conf"
    }

    // MARK: Where the Include line is

    public enum Status: Hashable, Sendable {
        case notSetUp
        case active
        /// Something above the line can win over the app's settings. With a block, it's worse: the line
        /// has ended up inside a Host or Match block, and ssh skips it for every server that doesn't match.
        case notFirst(line: Int, above: String, block: String?)
    }

    public func status() -> Status {
        guard let data = try? SafeFile.read(paths.config) else { return .notSetUp }
        return status(of: data)
    }

    func status(of data: Data) -> Status {
        var above: String?, block: String?
        for (index, line) in Self.lines(of: data).enumerated() {
            guard let text = String(data: line, encoding: .utf8),
                  let (keyword, arguments) = SSHConfigScanner.tokenise(Substring(text.trimmingCharacters(in: .newlines))) else { continue }
            if isInclude(line) { return above.map { .notFirst(line: index + 1, above: $0, block: block) } ?? .active }
            let shown = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if above == nil { above = shown }
            switch keyword {
            case "host": block = arguments == ["*"] ? nil : shown
            case "match": block = arguments.map { $0.lowercased() } == ["all"] ? nil : shown
            default: break
            }
        }
        return .notSetUp
    }

    private func isInclude(_ line: Data) -> Bool {
        guard let text = String(data: line, encoding: .utf8),
              let (keyword, arguments) = SSHConfigScanner.tokenise(Substring(text.trimmingCharacters(in: .newlines))),
              keyword == "include", arguments.count == 1 else { return false }
        let path = arguments[0]
        if path == appFile { return true }
        return !paths.isOverride && (path == "~/.ssh/sshine.conf" || path == "sshine.conf")
    }

    /// Lines with their endings, so that joining them again gives back exactly the same bytes.
    static func lines(of data: Data) -> [Data] {
        var lines: [Data] = [], start = data.startIndex
        while let end = data[start...].firstIndex(of: 0x0A) {
            lines.append(Data(data[start...end]))
            start = data.index(after: end)
        }
        if start < data.endIndex { lines.append(Data(data[start...])) }
        return lines
    }

    // MARK: Changing the main config

    /// A change to ~/.ssh/config, worked out but not made, so it can be shown first.
    public struct Change: Hashable, Sendable, Identifiable {
        public enum Kind: Hashable, Sendable { case setUp, moveToTop, undo }
        public let kind: Kind
        public let file: String
        public let added: String?
        public let removed: [String]
        /// What follows the new line, or the removed one in an undo, to show where it is.
        public let context: [String]
        public let backup: String?
        let before: Data?
        /// Nil removes the file.
        let after: Data?
        public var id: Kind { kind }
        public var createsFile: Bool { before == nil }
        public var removesFile: Bool { after == nil && before != nil }
    }

    /// Adds the Include line at the very top, or moves it back there.
    public func planSetUp(now: Date = .now) throws -> Change? {
        let before = try SafeFile.read(try SafeFile.real(paths.config))
        let status = before.map(status(of:)) ?? .notSetUp
        guard status != .active else { return nil }
        let lines = Self.lines(of: before ?? Data())
        let others = lines.filter { !isInclude($0) }
        return Change(
            kind: status == .notSetUp ? .setUp : .moveToTop, file: paths.config, added: includeLine,
            removed: lines.filter(isInclude).map(Self.text), context: others.prefix(4).map(Self.text),
            backup: before == nil ? nil : backupPath(now), before: before,
            after: others.reduce(Data((includeLine + "\n").utf8), +))
    }

    /// Takes out the app's own line and nothing else, because other tools may have edited the file since.
    public func planUndo() throws -> Change? {
        guard let before = try SafeFile.read(try SafeFile.real(paths.config)) else { return nil }
        let lines = Self.lines(of: before)
        let others = lines.filter { !isInclude($0) }
        guard others.count < lines.count else { return nil }
        let after = others.reduce(Data(), +)
        let made = (try? load().createdMainConfig) ?? false
        return Change(kind: .undo, file: paths.config, added: nil, removed: lines.filter(isInclude).map(Self.text),
                      context: lines.drop { !isInclude($0) }.filter { !isInclude($0) }.prefix(4).map(Self.text), backup: nil, before: before,
                      after: made && after.isEmpty ? nil : after)
    }

    private static func text(_ line: Data) -> String { String(decoding: line, as: UTF8.self).trimmingCharacters(in: .newlines) }

    private func backupPath(_ now: Date) -> String {
        let format = Date.VerbatimFormatStyle(
            format: "\(year: .defaultDigits)\(month: .twoDigits)\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)",
            timeZone: .current, calendar: Calendar(identifier: .gregorian))
        return paths.config + ".backup-" + now.formatted(format)
    }

    private func write(_ change: Change) throws {
        guard let after = change.after else {
            let file = try SafeFile.real(change.file)
            guard try SafeFile.read(file) == change.before else { throw FileChangeError.changedMeanwhile(change.file) }
            try FileManager.default.removeItem(atPath: file)
            return
        }
        if let before = change.before {
            try SafeFile.checkReplaceable(try SafeFile.real(change.file))
            if let backup = change.backup { try SafeFile.create(backup, with: before, likePermissionsOf: change.file) }
        }
        try SafeFile.replace(change.file, with: after, expecting: change.before)
    }

    // MARK: The app's own file

    public func load() throws -> AppConfig {
        guard let data = try SafeFile.read(appFile) else { return AppConfig() }
        return try AppConfig(text: String(decoding: data, as: UTF8.self))
    }

    /// Saves settings, and makes `change` to the main config if one is given. Every server is resolved
    /// with the new files before anything is replaced: the edited one must come out as asked,
    /// and the others must not change at all.
    public func save(_ config: AppConfig, change: Change? = nil, edited: [String], servers: [Server]) async throws {
        var config = config
        try config.validate()
        if change?.createsFile == true { config.createdMainConfig = true }
        let oldApp = try SafeFile.read(appFile), newApp = Data(config.text.utf8)
        let oldMain = try SafeFile.read(paths.config) ?? Data()
        let newMain = change?.after ?? oldMain
        guard change == nil || change?.before ?? Data() == oldMain else { throw FileChangeError.changedMeanwhile(paths.config) }

        try await check(config, edited: edited, servers: servers,
                        old: (oldMain, oldApp), new: (newMain, newApp))

        try FileManager.default.createDirectory(
            atPath: paths.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try SafeFile.replace(appFile, with: newApp, expecting: oldApp)
        guard let change else { return }
        do {
            try write(change)
        } catch {
            // Don't leave half of it behind.
            if let oldApp { try? SafeFile.replace(appFile, with: oldApp, expecting: newApp) } else { unlink(appFile) }
            throw error
        }
    }

    /// Removes the Include line and the app's file. It works even if the config has mistakes in it.
    public func undo(_ change: Change?, discard: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }) throws {
        if let change { try write(change) }
        if FileManager.default.fileExists(atPath: appFile) { try discard(URL(fileURLWithPath: appFile)) }
    }

    /// The settings a server would have without the app's own, to show what an empty field means.
    public func inherited(for target: SSHTarget) async -> ResolvedHost? {
        guard let main = try? SafeFile.read(paths.config) ?? Data() else { return nil }
        let trial = try? Trial(self, main: main, app: Data())
        return try? await trial?.resolve(target).get()
    }

    /// The settings a server would have if ~/.ssh/config didn't exist.
    func standard(for target: SSHTarget) async -> ResolvedHost? {
        let trial = try? Trial(self, main: Data(), app: Data())
        return try? await trial?.resolve(target).get()
    }

    private func check(_ config: AppConfig, edited: [String], servers: [Server],
                       old: (main: Data, app: Data?), new: (main: Data, app: Data)) async throws {
        let before = try Trial(self, main: old.main, app: old.app ?? Data()), after = try Trial(self, main: new.main, app: new.app)
        for name in edited {
            let target = try SSHTarget(host: name)
            let resolved = try await after.resolve(target).get()
            guard let wanted = config.settings(for: name) else { continue }
            func compare(_ what: String, _ wanted: String?, _ actual: String) throws {
                guard let wanted, wanted.lowercased() != actual.lowercased() else { return }
                throw ResolveError(message: """
                Nothing was saved. ssh would still use “\(actual)” as the \(what) for \(name), \
                because something above SSHine's line in your ssh config sets it first.
                """)
            }
            try compare("username", wanted.user, resolved.user)
            try compare("port", wanted.port.map(String.init), String(resolved.port))
            try compare("address", wanted.hostName, resolved.hostname)
            if wanted.proxyJump != "none" { try compare("jump host", wanted.proxyJump, resolved.proxyJump ?? "none") }
        }
        let others = servers.filter { $0.configNames.allSatisfy { !edited.contains($0) } }.map(\.target).removingDuplicates()
        let changed = await mapConcurrently(others, limit: 8) { target -> String? in
            async let first = before.resolve(target), second = after.resolve(target)
            // A server that ssh already couldn't resolve isn't this change's fault.
            guard case .success(let old) = await first else { return nil }
            switch await second {
            case .success(let new): return new == old ? nil : "The settings for \(target.host) would change too."
            case .failure(let error): return error.message
            }
        }
        if let problem = changed.compactMap({ $0 }).first { throw ResolveError(message: "Nothing was saved. \(problem)") }
    }

    /// Lets ssh read a possible future config from a private temporary folder.
    private final class Trial: Sendable {
        private let folder: String
        private let environment: [String: String]?

        init(_ shared: SharedConfig, main: Data, app: Data) throws {
            environment = shared.environment
            folder = NSTemporaryDirectory() + "sshine-" + UUID().uuidString
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var text = SharedConfig.lines(of: main).reduce(into: Data()) { text, line in
                text += shared.isInclude(line) ? Data("Include \"\(folder)/app\"\n".utf8) : line
            }
            // -F makes ssh skip the system-wide config, so it's added back at the end, where it belongs.
            if !shared.paths.isOverride { text += Data("\nMatch all\nInclude /etc/ssh/ssh_config\n".utf8) }
            try app.write(to: URL(fileURLWithPath: folder + "/app"))
            try text.write(to: URL(fileURLWithPath: folder + "/config"))
        }

        deinit { try? FileManager.default.removeItem(atPath: folder) }

        func resolve(_ target: SSHTarget) async -> Result<ResolvedHost, ResolveError> {
            await SSHResolver.resolve(target, options: ["-F", folder + "/config"], environment: environment)
        }
    }
}
