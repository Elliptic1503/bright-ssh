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

    public init() {}

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        groups = try values.decodeIfPresent([Group].self, forKey: .groups) ?? []
        hidden = try values.decodeIfPresent(Set<Server.ID>.self, forKey: .hidden) ?? []
        checkInterval = try values.decodeIfPresent(TimeInterval.self, forKey: .checkInterval) ?? 300
        // Drop only the bad targets if the file was edited by hand.
        added = (try values.decodeIfPresent([Lenient<SSHTarget>].self, forKey: .added) ?? []).compactMap(\.value)
    }

    private struct Lenient<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
    }

    public mutating func move(_ server: Server.ID, toGroup group: Group.ID?) {
        for index in groups.indices { groups[index].servers.removeAll { $0 == server } }
        if let group, let index = groups.firstIndex(where: { $0.id == group }) { groups[index].servers.append(server) }
    }

    public func group(of server: Server.ID) -> Group? { groups.first { $0.servers.contains(server) } }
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
