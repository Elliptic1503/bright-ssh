import Foundation
import Testing
@testable import SSHineCore

@Suite struct SavedSessionTests {
    private let a = UUID(), b = UUID(), c = UUID()

    private func pane(_ id: UUID, _ host: String, user: String? = nil) throws -> SavedSession.Pane {
        .init(id: id, server: host, name: host, target: try SSHTarget(host: host, user: user))
    }

    private func reloaded(_ session: SavedSession, _ edit: (String) -> String = { $0 }) throws -> SavedSession {
        let text = String(decoding: try JSONEncoder().encode(session), as: UTF8.self)
        return try JSONDecoder().decode(SavedSession.self, from: Data(edit(text).utf8))
    }

    private func sample() throws -> SavedSession {
        let tree = PaneTree.pane(a).splitting(a, .sideBySide, adding: b)
        return SavedSession(tabs: [
            .init(tree: .pane(c), focused: c, panes: [try pane(c, "db")], kind: .files, folder: "/srv/www"),
            .init(tree: tree, focused: b, panes: [try pane(a, "web", user: "alice"), try pane(b, "mail")]),
        ], selected: 1)
    }

    @Test func survivesARestart() throws {
        let folder = try TemporaryFolder(), store = StateStore(folder: folder.path)
        var state = SavedState()
        #expect(state.session.tabs.isEmpty && !state.reconnects, "terminals wait for a click unless told otherwise")
        state.session = try sample()
        state.reconnects = true
        try store.save(state)
        #expect(store.load() == state)
    }

    /// Live numbers had a tab of their own up to version 0.1.0.
    @Test func turnsADashboardIntoATerminalWithNumbers() throws {
        let session = try reloaded(sample()) { $0.replacingOccurrences(of: #""kind":"files""#, with: #""kind":"dashboard""#) }
        #expect(session.tabs[0].kind == .terminals && session.tabs[0].panes.map(\.showsStats) == [true])
        #expect(session.tabs[1].panes.map(\.showsStats) == [false, false])
        let other = try reloaded(sample()) { $0.replacingOccurrences(of: #""kind":"files""#, with: #""kind":"other""#) }
        #expect(other.tabs.count == 1, "from a newer version, so nobody knows what it was")
    }

    @Test func leavesOutAPaneThatCantBeTrusted() throws {
        let session = try reloaded(sample()) { $0.replacingOccurrences(of: #""host":"web""#, with: #""host":"-oProxyCommand=evil""#) }
        #expect(session.tabs.count == 2 && session.selected == 1)
        #expect(session.tabs[1].tree == .pane(b) && session.tabs[1].panes.map(\.name) == ["mail"])
    }

    @Test func dropsATabWithNothingLeft() throws {
        var session = try sample()
        session.tabs[0].panes = []
        let result = try reloaded(session)
        #expect(result.tabs.count == 1 && result.selected == 0, "the tab in front is still the same one")
        session.selected = 0
        #expect(try reloaded(session).selected == nil)
    }

    @Test func repairsALayoutThatDoesntAddUp() throws {
        var session = try sample()
        session.tabs[1].focused = UUID()
        session.tabs[1].panes.append(try pane(UUID(), "stray"))
        session.tabs[1].tree = .split(id: UUID(), axis: .stacked, fraction: 40, first: .pane(a), second: .pane(b))
        let tab = try reloaded(session).tabs[1]
        #expect(tab.focused == a && tab.panes.map(\.name) == ["web", "mail"])
        guard case .split(_, _, let fraction, _, _) = tab.tree else { Issue.record("the split is gone"); return }
        #expect(fraction == 0.9)
    }

    @Test func neverOpensTheSamePaneTwice() throws {
        var session = try sample()
        session.tabs.append(.init(tree: .pane(a), focused: a, panes: [try pane(a, "web")]))
        session.tabs.append(.init(tree: .split(id: UUID(), axis: .stacked, fraction: 0.5, first: .pane(UUID(uuidString: "6F0E8C1A-0000-4000-8000-000000000001")!), second: .pane(UUID(uuidString: "6F0E8C1A-0000-4000-8000-000000000001")!)),
                                  focused: a, panes: [try pane(UUID(uuidString: "6F0E8C1A-0000-4000-8000-000000000001")!, "twice")]))
        #expect(try reloaded(session).tabs.count == 2)
    }

    @Test func aBrokenSessionDoesntTakeTheRestWithIt() throws {
        let folder = try TemporaryFolder()
        try folder.write("state.json", #"{"hidden":["x"],"session":{"tabs":7}}"#)
        #expect(StateStore(folder: folder.path).load().hidden == ["x"])
        try folder.write("state.json", #"{"hidden":["x"],"session":{"tabs":[{"tree":"?"}],"selected":0}}"#)
        #expect(StateStore(folder: folder.path).load().session == SavedSession())
    }
}

@Suite struct ReconnectQueueTests {
    private let panes = ["web", "db", "web", "web", "mail"].map { SavedSession.Pane(id: UUID(), server: $0, name: $0, target: try! SSHTarget(host: $0)) }

    @Test func triesEachServerOnceBeforeTheRest() {
        var queue = ReconnectQueue(panes)
        #expect(queue.start == [panes[0].id, panes[1].id, panes[4].id])
        #expect(queue.settled(panes[1].id, loggedIn: true) == [])
        #expect(queue.settled(panes[0].id, loggedIn: true) == [panes[2].id, panes[3].id])
        #expect(queue.settled(panes[0].id, loggedIn: true) == [], "only once")
    }

    /// Three refused logins in a row can be enough for a ban.
    @Test func aRefusalStopsTheOthers() {
        var queue = ReconnectQueue(panes)
        #expect(queue.settled(panes[0].id, loggedIn: false) == [])
        #expect(queue.settled(panes[0].id, loggedIn: true) == [])
        #expect(queue.settled(panes[2].id, loggedIn: true) == [])
    }

    @Test func anotherUsernameIsAnotherLogin() throws {
        let other = SavedSession.Pane(id: UUID(), server: "web", name: "web", target: try SSHTarget(host: "web", user: "bob"))
        #expect(ReconnectQueue([panes[0], other]).start == [panes[0].id, other.id])
    }
}
