import Foundation

/// What the app itself remembers. Never holds secrets, and never lives in ~/.ssh.
public struct SavedState: Codable, Equatable, Sendable {
    public struct Group: Codable, Equatable, Identifiable, Sendable {
        public var id = UUID()
        public var name: String
        public var servers: [Server.ID] = []
        public init(name: String) { self.name = name }
    }

    public var groups: [Group] = []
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

    public mutating func move(_ server: Server.ID, toGroup group: Group.ID?) {
        for index in groups.indices { groups[index].servers.removeAll { $0 == server } }
        if let group, let index = groups.firstIndex(where: { $0.id == group }) { groups[index].servers.append(server) }
    }

    /// Keeps a server's place when it gets a name of its own.
    public mutating func rename(_ old: Server.ID, to new: Server.ID) {
        for index in groups.indices { groups[index].servers = groups[index].servers.map { $0 == old ? new : $0 } }
        if hidden.remove(old) != nil { hidden.insert(new) }
        if loginChecks.remove(old) != nil { loginChecks.insert(new) }
    }

    public func group(of server: Server.ID) -> Group? { groups.first { $0.servers.contains(server) } }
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
