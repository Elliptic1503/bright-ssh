import Foundation

/// What the app itself remembers. Never holds secrets, and never lives in ~/.ssh.
public struct SavedState: Codable, Equatable, Sendable {
    public struct Group: Codable, Equatable, Identifiable, Sendable {
        public var id = UUID()
        public var name: String
        public var servers: [Server.ID] = []
        public init(name: String) { self.name = name }
    }

    /// The last time a server was opened.
    public struct Visit: Codable, Equatable, Sendable {
        public var server: Server.ID, date: Date
        public init(server: Server.ID, date: Date) { self.server = server; self.date = date }
    }

    public var groups: [Group] = []
    /// In the order they were given.
    public var pinned: [Server.ID] = []
    /// The latest first.
    public private(set) var recent: [Visit] = []
    public var concerns = ConcernLog()
    /// From live numbers, because nothing else looks at disks.
    public var fullDisks: [Server.ID: DiskWarning] = [:]
    public var showsInspector = false
    public var showsTabBar = true
    /// Of the live numbers beside a terminal.
    public var numbersWidth: Double = 320
    public var hidden: Set<Server.ID> = []
    public var added: [SSHTarget] = []
    /// Seconds between online checks. Zero turns them off.
    public var checkInterval: TimeInterval = 300
    public var fontSize: Double = 13
    /// Whether programs on servers may put text on the clipboard. They can never read it.
    public var allowsClipboard = false
    public var confirmsClosing = true
    /// Servers the app may log in to by itself.
    public var loginChecks: Set<Server.ID> = []
    public var loginInterval: TimeInterval = 900
    /// Logins that were refused. Remembered, so that starting the app again isn't another try.
    public var loginStops: [LoginStop] = []
    public var snippets: [Snippet] = []
    public var session = SavedSession()
    /// Whether reopened terminals connect by themselves instead of waiting for a click.
    public var reconnects = false
    /// In the file browser.
    public var showsHiddenFiles = false

    public struct LoginStop: Codable, Equatable, Sendable {
        public var target: SSHTarget, problem: LoginProblem
        public init(target: SSHTarget, problem: LoginProblem) { self.target = target; self.problem = problem }
    }

    public init() {}

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        groups = try values.decodeIfPresent([Group].self, forKey: .groups) ?? []
        pinned = (try? values.decodeIfPresent([Server.ID].self, forKey: .pinned)) ?? []
        recent = ((try? values.decodeIfPresent([Lenient<Visit>].self, forKey: .recent)) ?? []).compactMap(\.value)
        concerns = (try? values.decodeIfPresent(ConcernLog.self, forKey: .concerns)) ?? ConcernLog()
        fullDisks = (try? values.decodeIfPresent([Server.ID: DiskWarning].self, forKey: .fullDisks)) ?? [:]
        showsInspector = (try? values.decodeIfPresent(Bool.self, forKey: .showsInspector)) ?? false
        showsTabBar = (try? values.decodeIfPresent(Bool.self, forKey: .showsTabBar)) ?? true
        numbersWidth = min(560, max(280, (try? values.decodeIfPresent(Double.self, forKey: .numbersWidth)) ?? 320))
        hidden = try values.decodeIfPresent(Set<Server.ID>.self, forKey: .hidden) ?? []
        checkInterval = try values.decodeIfPresent(TimeInterval.self, forKey: .checkInterval) ?? 300
        fontSize = min(40, max(8, try values.decodeIfPresent(Double.self, forKey: .fontSize) ?? 13))
        allowsClipboard = try values.decodeIfPresent(Bool.self, forKey: .allowsClipboard) ?? false
        confirmsClosing = try values.decodeIfPresent(Bool.self, forKey: .confirmsClosing) ?? true
        loginChecks = try values.decodeIfPresent(Set<Server.ID>.self, forKey: .loginChecks) ?? []
        loginInterval = max(300, try values.decodeIfPresent(TimeInterval.self, forKey: .loginInterval) ?? 900)
        loginStops = (try values.decodeIfPresent([Lenient<LoginStop>].self, forKey: .loginStops) ?? []).compactMap(\.value)
        // Drop only the bad entries if the file was edited by hand.
        snippets = (try values.decodeIfPresent([Lenient<Snippet>].self, forKey: .snippets) ?? []).compactMap(\.value)
        session = (try? values.decodeIfPresent(SavedSession.self, forKey: .session)) ?? SavedSession()
        reconnects = try values.decodeIfPresent(Bool.self, forKey: .reconnects) ?? false
        showsHiddenFiles = try values.decodeIfPresent(Bool.self, forKey: .showsHiddenFiles) ?? false
        added = (try values.decodeIfPresent([Lenient<SSHTarget>].self, forKey: .added) ?? []).compactMap(\.value)
    }

    /// Goes in front of another server of the group, or to the end.
    public mutating func move(_ server: Server.ID, toGroup group: Group.ID?, before next: Server.ID? = nil) {
        guard server != next else { return }
        for index in groups.indices { groups[index].servers.removeAll { $0 == server } }
        if let group, let index = groups.firstIndex(where: { $0.id == group }) { groups[index].servers.insert(server, before: next) }
    }

    /// Goes in front of another pinned server, or to the end. It stays in its group, for when it's unpinned.
    public mutating func pin(_ server: Server.ID, before next: Server.ID? = nil) {
        guard server != next else { return }
        pinned.removeAll { $0 == server }
        pinned.insert(server, before: next)
    }

    public mutating func unpin(_ server: Server.ID) { pinned.removeAll { $0 == server } }

    public mutating func opened(_ server: Server.ID, at date: Date = .now) {
        recent.removeAll { $0.server == server }
        recent.insert(Visit(server: server, date: date), at: 0)
        recent = Array(recent.prefix(20))
    }

    /// Keeps a server's place when it gets a name of its own.
    public mutating func rename(_ old: Server.ID, to new: Server.ID) {
        for index in groups.indices { groups[index].servers = groups[index].servers.map { $0 == old ? new : $0 } }
        pinned = pinned.map { $0 == old ? new : $0 }
        recent = recent.map { $0.server == old ? Visit(server: new, date: $0.date) : $0 }
        concerns.rename(old, to: new)
        if let disk = fullDisks.removeValue(forKey: old) { fullDisks[new] = disk }
        if hidden.remove(old) != nil { hidden.insert(new) }
        if loginChecks.remove(old) != nil { loginChecks.insert(new) }
    }

    public func group(of server: Server.ID) -> Group? { groups.first { $0.servers.contains(server) } }
}

private extension Array where Element: Equatable {
    mutating func insert(_ element: Element, before next: Element?) { insert(element, at: next.flatMap(firstIndex(of:)) ?? endIndex) }
}

/// Lets one bad entry in a list be dropped without losing the others.
struct Lenient<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
}

public struct StateStore: Sendable {
    let file: URL

    public init(folder: String) { file = URL(fileURLWithPath: folder).appending(path: "state.json") }

    public func load() -> SavedState {
        guard let data = try? Data(contentsOf: file) else { return SavedState() }
        if let state = try? JSONDecoder().decode(SavedState.self, from: data) { return state }
        // Keep an unreadable file for inspection instead of overwriting it.
        try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("unreadable-\(Int(Date.now.timeIntervalSince1970))"))
        return SavedState()
    }

    public func save(_ state: SavedState) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: file, options: .atomic)
    }
}
