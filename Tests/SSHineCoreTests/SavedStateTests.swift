import Foundation
import Testing
@testable import SSHineCore

@Suite struct SavedStateTests {
    @Test func survivesASaveAndLoad() throws {
        let folder = try TemporaryFolder(), store = StateStore(folder: folder.path)
        #expect(store.load() == SavedState())
        var state = SavedState()
        state.groups = [.init(name: "Home"), .init(name: "Work")]
        state.move("web", toGroup: state.groups[0].id)
        state.move("web", toGroup: state.groups[1].id)
        state.hidden = ["github.com"]
        state.added = [try SSHTarget(host: "web", user: "alice", port: 2222)]
        try store.save(state)
        #expect(store.load() == state)
        #expect(state.groups[0].servers.isEmpty && state.group(of: "web")?.name == "Work")
    }

    @Test func dropsUnsafeTargetsButKeepsTheRest() throws {
        let folder = try TemporaryFolder()
        try folder.write("state.json", #"{"hidden":["a"],"added":[{"host":"-oProxyCommand=evil"},{"host":"ok"}]}"#)
        let state = StateStore(folder: folder.path).load()
        #expect(state.added.map(\.host) == ["ok"] && state.hidden == ["a"] && state.checkInterval == 300)
    }

    @Test func remembersLoginChecksAndRefusals() throws {
        let folder = try TemporaryFolder(), store = StateStore(folder: folder.path)
        #expect(SavedState().loginChecks.isEmpty && SavedState().loginInterval == 900)
        var state = SavedState()
        state.loginChecks = ["web", "db"]
        state.loginInterval = 1800
        let target = try SSHTarget(host: "web")
        state.loginStops = [.init(target: target, problem: .refused(login: "alice@web")), .init(target: target, problem: .hostKeyChanged)]
        try store.save(state)
        #expect(store.load() == state)
        state.rename("web", to: "www")
        #expect(state.loginChecks == ["www", "db"])
    }

    /// Logging in too often can get this Mac banned, whatever the file says.
    @Test func neverLogsInMoreOftenThanEveryFiveMinutes() throws {
        let folder = try TemporaryFolder()
        try folder.write("state.json", #"{"loginInterval":1,"loginStops":[{"target":{"host":"-bad"},"problem":{"tooManyKeys":{}}},{"target":{"host":"ok"},"problem":{"tooManyKeys":{}}}]}"#)
        let state = StateStore(folder: folder.path).load()
        #expect(state.loginInterval == 300 && state.loginStops.map(\.target.host) == ["ok"] && state.loginStops.first?.problem == .tooManyKeys)
    }

    @Test func keepsAnUnreadableFile() throws {
        let folder = try TemporaryFolder()
        try folder.write("state.json", "{ broken")
        #expect(StateStore(folder: folder.path).load() == SavedState())
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.contains("unreadable") })
    }
}
