import Foundation

/// One part of the server list. Nothing in it depends on a server's status, so rows never move by themselves.
public struct ServerSection: Identifiable, Sendable {
    public enum Kind: Hashable, Sendable { case pinned, group(SavedState.Group.ID), others, hidden }

    public let kind: Kind
    public let title: String
    public let servers: [Server]
    public var id: Kind { kind }

    /// Pinned servers and groups keep the order they were given. A pinned server isn't repeated in its group.
    public static func all(_ servers: [Server], state: SavedState, showsHidden: Bool = false) -> [ServerSection] {
        let visible = Dictionary(servers.filter { !state.hidden.contains($0.id) }.map { ($0.id, $0) }) { first, _ in first }
        let pinned = state.pinned.compactMap { visible[$0] }, isPinned = Set(state.pinned)
        var sections: [ServerSection] = pinned.isEmpty ? [] : [.init(kind: .pinned, title: "Pinned", servers: pinned)]
        // Empty groups stay, so that servers can be dropped on them.
        sections += state.groups.map { group in
            .init(kind: .group(group.id), title: group.name, servers: group.servers.filter { !isPinned.contains($0) }.compactMap { visible[$0] })
        }
        let grouped = Set(state.groups.flatMap(\.servers))
        let rest = sorted(visible.values.filter { !grouped.contains($0.id) && !isPinned.contains($0.id) })
        if !rest.isEmpty { sections.append(.init(kind: .others, title: sections.isEmpty ? "Servers" : "Other servers", servers: rest)) }
        if showsHidden {
            let hidden = sorted(servers.filter { state.hidden.contains($0.id) })
            if !hidden.isEmpty { sections.append(.init(kind: .hidden, title: "Hidden", servers: hidden)) }
        }
        return sections
    }

    private static func sorted(_ servers: [Server]) -> [Server] {
        servers.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }
}

/// What a row says besides the name: only what tells two servers apart, or isn't what most servers have.
public enum RowDetail {
    public static func all(_ servers: [Server]) -> [Server.ID: String] {
        let known = servers.compactMap { server in server.resolved.map { (server, $0) } }
        let users = Dictionary(grouping: known, by: { $0.1.user }).mapValues(\.count)
        // Without a clear favourite, naming the user on every row would only be noise.
        let usualUser = users.max { $0.value < $1.value }.flatMap { $0.value * 2 > known.count ? $0.key : nil }
        let usesStandardPort = known.count { $0.1.port == 22 } * 2 > known.count
        let names = Dictionary(grouping: servers, by: { $0.displayName.lowercased() }).mapValues(\.count)
        let logins = Dictionary(grouping: known, by: { $0.1.endpoint }).mapValues { Set($0.map { $0.1.user }).count }
        return known.reduce(into: [:]) { details, entry in
            let (server, resolved) = entry
            if names[server.displayName.lowercased(), default: 0] > 1 {
                details[server.id] = "\(resolved.user)@\(resolved.endpoint)"
                return
            }
            var parts: [String] = []
            if logins[resolved.endpoint, default: 0] > 1 || (usualUser.map { $0 != resolved.user } ?? false) { parts.append(resolved.user) }
            if usesStandardPort, resolved.port != 22, !server.displayName.hasSuffix(":\(resolved.port)") { parts.append("port \(resolved.port)") }
            if !parts.isEmpty { details[server.id] = parts.joined(separator: ", ") }
        }
    }
}
