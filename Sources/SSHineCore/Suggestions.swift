import Foundation

/// What the field at the top offers for what's typed in it.
public enum Suggestion: Hashable, Identifiable, Sendable {
    case server(Server.ID)
    case snippet(Snippet.ID)
    /// Somewhere that isn't in the list, or a known server with another username or port.
    case connect(SSHTarget)

    public var id: Self { self }

    /// The best match comes first. With nothing typed, that's what was used last.
    public static func all(for text: String, servers: [Server], snippets: [Snippet], recent: [Server.ID], pinned: [Server.ID] = [], limit: Int = 8) -> [Suggestion] {
        let text = text.trimmingCharacters(in: .whitespaces)
        let age = Dictionary(uniqueKeysWithValues: (recent + pinned).removingRepeats().enumerated().map { ($1, $0) })
        func isBefore(_ a: Server, _ b: Server) -> Bool {
            let (first, second) = (age[a.id] ?? .max, age[b.id] ?? .max)
            return first == second ? a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending : first < second
        }
        guard !text.isEmpty else {
            return servers.sorted(by: isBefore).prefix(limit).map { .server($0.id) }
        }
        let ranked = servers.compactMap { server in rank(server, text).map { (server, $0) } }
            .sorted { $0.1 == $1.1 ? isBefore($0.0, $1.0) : $0.1 < $1.1 }
        let commands = snippets.compactMap { snippet in rank(snippet, text).map { (snippet, $0) } }.sorted { $0.1 < $1.1 }
        // A server wins over a snippet that matches just as well.
        let found = (ranked.map { (Suggestion.server($0.0.id), $0.1 * 2) } + commands.map { (Suggestion.snippet($0.0.id), $0.1 * 2 + 1) })
            .enumerated().sorted { ($0.element.1, $0.offset) < ($1.element.1, $1.offset) }.map(\.element.0)
        guard let target = try? SSHTarget(quickConnect: text), !ranked.contains(where: { $0.1 == 0 }) else { return Array(found.prefix(limit)) }
        // Someone who types an @ or a port has a login in mind and not a search.
        let isExact = target.user != nil || target.port != nil
        return isExact ? [.connect(target)] + found.prefix(limit - 1) : found.prefix(limit - 1) + [.connect(target)]
    }

    /// 0 for the very name, then its start, the start of a word in it, somewhere in it, and at last the address or username.
    private static func rank(_ server: Server, _ text: String) -> Int? {
        ([server.name, server.displayName] + server.otherNames).compactMap { rank($0, text) }.min() ?? (server.matches(search: text) ? 4 : nil)
    }

    private static func rank(_ snippet: Snippet, _ text: String) -> Int? {
        // Even its exact name isn't a reason to leave out a host of that name.
        rank(snippet.name, text).map { max(1, $0) } ?? (snippet.matches(search: text) ? 4 : nil)
    }

    private static func rank(_ name: String, _ text: String) -> Int? {
        guard let range = name.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
        if range.lowerBound == name.startIndex { return range.upperBound == name.endIndex ? 0 : 1 }
        // "web" finds "eu-web-2" before "cobweb".
        return name.hasWord(startingWith: text) ? 2 : 3
    }
}

private extension String {
    func hasWord(startingWith text: String) -> Bool {
        var start = startIndex
        while let range = range(of: text, options: [.caseInsensitive, .diacriticInsensitive], range: start..<endIndex) {
            if range.lowerBound > startIndex, !self[index(before: range.lowerBound)].isLetter, !self[index(before: range.lowerBound)].isNumber { return true }
            start = index(after: range.lowerBound)
        }
        return false
    }
}

extension Array where Element: Hashable {
    public func removingRepeats() -> [Element] { var seen = Set<Element>(); return filter { seen.insert($0).inserted } }
}
