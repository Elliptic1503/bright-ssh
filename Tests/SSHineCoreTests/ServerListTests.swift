import Foundation
import Testing
@testable import SSHineCore

private func server(_ name: String, user: String = "alice", host: String? = nil, port: Int = 22, otherNames: [String] = []) -> Server {
    Server(id: name, name: name, otherNames: otherNames, target: try! SSHTarget(host: name),
           resolved: ResolvedHost(output: "hostname \(host ?? "\(name).example.org")\nport \(port)\nuser \(user)"), origin: .added, keys: [])
}

@Suite struct ServerSectionTests {
    private let servers = ["web", "db", "attic", "zoo", "api"].map { server($0) }

    private func titles(_ sections: [ServerSection]) -> [String] { sections.map { "\($0.title): \($0.servers.map(\.name).joined(separator: " "))" } }

    @Test func keepsTheOrderItWasGiven() {
        var state = SavedState()
        state.groups = [.init(name: "Work"), .init(name: "Empty")]
        for name in ["web", "db"] { state.move(name, toGroup: state.groups[0].id) }
        state.pin("zoo"); state.pin("attic")
        #expect(titles(ServerSection.all(servers, state: state)) == ["Pinned: zoo attic", "Work: web db", "Empty: ", "Other servers: api"])
        state.move("db", toGroup: state.groups[0].id, before: "web")
        state.pin("attic", before: "zoo")
        #expect(titles(ServerSection.all(servers, state: state)).prefix(2) == ["Pinned: attic zoo", "Work: db web"])
    }

    @Test func aPinnedServerGoesBackToItsPlace() {
        var state = SavedState()
        state.groups = [.init(name: "Work")]
        for name in ["web", "db", "api"] { state.move(name, toGroup: state.groups[0].id) }
        state.pin("db")
        #expect(titles(ServerSection.all(servers, state: state)).prefix(2) == ["Pinned: db", "Work: web api"])
        state.unpin("db")
        #expect(titles(ServerSection.all(servers, state: state)).first == "Work: web db api")
    }

    @Test func hidesAndSortsTheRest() {
        var state = SavedState()
        state.hidden = ["web"]
        state.pin("web")
        #expect(titles(ServerSection.all(servers, state: state)) == ["Servers: api attic db zoo"])
        #expect(titles(ServerSection.all(servers, state: state, showsHidden: true)).last == "Hidden: web")
    }

    @Test func droppingAServerOnItselfChangesNothing() {
        var state = SavedState()
        state.pin("a"); state.pin("b")
        state.pin("a", before: "a")
        #expect(state.pinned == ["a", "b"])
    }
}

@Suite struct RowDetailTests {
    @Test func saysNothingWhenEverythingIsUsual() {
        #expect(RowDetail.all(["a", "b", "c"].map { server($0) }).isEmpty)
    }

    @Test func namesWhatIsUnusual() {
        let details = RowDetail.all([server("a"), server("b"), server("c"), server("d"), server("e", user: "root", port: 2222), server("f:2200", port: 2200)])
        #expect(details == ["e": "root, port 2222"])
    }

    @Test func staysQuietWithoutAUsualUserOrPort() {
        #expect(RowDetail.all([server("a", user: "x", port: 1), server("b", user: "y", port: 2), server("c", user: "z", port: 3)]).isEmpty)
    }

    @Test func tellsTwoLoginsOnOneMachineApart() {
        let details = RowDetail.all([server("a", host: "h"), server("b", user: "root", host: "h"), server("c"), server("d")])
        #expect(details == ["a": "alice", "b": "root"])
    }
}

@Suite struct SuggestionTests {
    private let servers = [server("web"), server("eu-web-2"), server("cobweb"), server("db", otherNames: ["database"]), server("mail", user: "webmaster")]
    private let snippet = try! Snippet(name: "Web logs", command: "tail -f /var/log/nginx/access.log")

    private func found(_ text: String, recent: [String] = [], pinned: [String] = []) -> [String] {
        Suggestion.all(for: text, servers: servers, snippets: [snippet], recent: recent, pinned: pinned).map {
            switch $0 {
            case .server(let id): id
            case .snippet: "Web logs"
            case .connect(let target): "ssh \(target.display)"
            }
        }
    }

    @Test func putsTheBestMatchFirst() {
        #expect(found("web") == ["web", "Web logs", "eu-web-2", "cobweb", "mail"])
        #expect(found("WE").first == "web")
        #expect(found("database").first == "db")
    }

    @Test func startsWithWhatWasUsedLast() {
        #expect(found("", recent: ["mail", "db"], pinned: ["web", "db"]) == ["mail", "db", "web", "cobweb", "eu-web-2"])
        #expect(found("b").first == "cobweb" && found("b", recent: ["db"]).first == "db")
    }

    @Test func offersToConnectToSomewhereNew() {
        #expect(found("root@web") == ["ssh root@web"])
        #expect(found("new.example.org").last == "ssh new.example.org")
        #expect(found("web:2222").first == "ssh [web]:2222")
        #expect(!found("web").contains("ssh web"), "it's in the list")
        #expect(found("-oProxyCommand=x").isEmpty)
        #expect(found("two words").isEmpty)
    }
}
