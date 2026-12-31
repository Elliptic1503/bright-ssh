import Foundation

/// The open tabs, so that they can be reopened after a restart. Nothing that was on screen is kept.
public struct SavedSession: Codable, Equatable, Sendable {
    public struct Pane: Codable, Equatable, Identifiable, Sendable {
        public let id: UUID
        public let server: Server.ID
        public let name: String
        public let target: SSHTarget
        /// Whether live numbers were shown beside the terminal.
        public let showsStats: Bool

        public init(id: UUID, server: Server.ID, name: String, target: SSHTarget, showsStats: Bool = false) {
            self.id = id; self.server = server; self.name = name; self.target = target; self.showsStats = showsStats
        }
    }

    public struct Tab: Codable, Equatable, Sendable {
        public var tree: PaneTree
        public var focused: UUID
        public var panes: [Pane]
        /// Tabs that don't hold terminals have a single pane, which says whose they are.
        public var kind: Kind
        /// The folder that a file browser showed.
        public var folder: String?

        public enum Kind: String, Codable, Sendable { case terminals, files }

        public init(tree: PaneTree, focused: UUID, panes: [Pane], kind: Kind = .terminals, folder: String? = nil) {
            self.tree = tree; self.focused = focused; self.panes = panes; self.kind = kind; self.folder = folder
        }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            tree = try values.decode(PaneTree.self, forKey: .tree)
            focused = try values.decode(UUID.self, forKey: .focused)
            panes = try values.decode([Lenient<Pane>].self, forKey: .panes).compactMap(\.value)
            // Live numbers once had a tab of their own. Now they're beside a terminal.
            if (try? values.decode(String.self, forKey: .kind)) == "dashboard" {
                kind = .terminals
                panes = panes.map { Pane(id: $0.id, server: $0.server, name: $0.name, target: $0.target, showsStats: true) }
            } else {
                kind = try values.decodeIfPresent(Kind.self, forKey: .kind) ?? .terminals
            }
            folder = try values.decodeIfPresent(String.self, forKey: .folder)
        }
    }

    public var tabs: [Tab]
    /// The number of the tab that was in front. Nil if that was something else, such as the overview.
    public var selected: Int?

    public init(tabs: [Tab] = [], selected: Int? = nil) { self.tabs = tabs; self.selected = selected }

    /// The file may have been edited, or cut short. What doesn't add up is left out, and the rest still opens.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let saved = try values.decodeIfPresent([Lenient<Tab>].self, forKey: .tabs) ?? []
        let selected = try values.decodeIfPresent(Int.self, forKey: .selected)
        tabs = []
        var seen: Set<UUID> = []
        for (index, tab) in saved.enumerated() {
            guard let tab = tab.value?.tidied(), seen.isDisjoint(with: tab.tree.panes) else { continue }
            seen.formUnion(tab.tree.panes)
            if index == selected { self.selected = tabs.count }
            tabs.append(tab)
        }
    }
}

extension SavedSession.Tab {
    /// Makes the layout and the list of panes agree.
    func tidied() -> Self? {
        var tab = self
        let known = Dictionary(panes.map { ($0.id, $0) }) { first, _ in first }
        for id in tree.panes where known[id] == nil {
            guard let rest = tab.tree.removing(id) else { return nil }
            tab.tree = rest
        }
        let ids = tab.tree.panes
        guard Set(ids).count == ids.count, kind == .terminals || ids.count == 1 else { return nil }
        tab.tree = tab.tree.withUsableFractions
        tab.panes = ids.compactMap { known[$0] }
        if !ids.contains(focused) { tab.focused = ids[0] }
        return tab
    }
}

/// Reconnects reopened terminals without repeating a login that a server refuses. Only the first terminal of
/// each server starts. The others follow once it's in, and wait to be clicked if it fails.
public struct ReconnectQueue: Sendable {
    private var first: [UUID: SSHTarget] = [:]
    private var others: [SSHTarget: [UUID]] = [:]
    public let start: [UUID]

    public init(_ panes: [SavedSession.Pane]) {
        var start: [UUID] = []
        for pane in panes {
            if others[pane.target] == nil {
                others[pane.target] = []
                first[pane.id] = pane.target
                start.append(pane.id)
            } else { others[pane.target]?.append(pane.id) }
        }
        self.start = start
    }

    /// The terminals that can follow, now that this one has logged in or failed.
    public mutating func settled(_ pane: UUID, loggedIn: Bool) -> [UUID] {
        guard let target = first.removeValue(forKey: pane), let waiting = others.removeValue(forKey: target) else { return [] }
        return loggedIn ? waiting : []
    }
}
