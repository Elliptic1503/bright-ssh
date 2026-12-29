import Foundation
import Testing
@testable import SSHineCore

@Suite struct SnippetTests {
    @Test func tidiesWhatWasTyped() throws {
        let snippet = try Snippet(name: "  Disk space \n", command: " df -h\r\necho done\n\n  \n")
        #expect(snippet.name == "Disk space")
        #expect(snippet.command == " df -h\necho done", "the space at the start keeps it out of the history, and nothing runs by being inserted")
    }

    @Test func refusesWhatCantWork() {
        #expect(throws: SnippetError.noName) { try Snippet(name: " ", command: "ls") }
        #expect(throws: SnippetError.noCommand) { try Snippet(name: "a", command: " \n ") }
        #expect(throws: SnippetError.controlCharacter) { try Snippet(name: "a", command: "ls\u{1b}[201~") }
        #expect(throws: SnippetError.controlCharacter) { try Snippet(name: "a\u{7}", command: "ls") }
        #expect(throws: Never.self) { try Snippet(name: "a", command: "awk -F'\t' '{print $1}'") }
    }

    @Test func searches() throws {
        let snippet = try Snippet(name: "Größte Ordner", command: "du -sh * | sort -h")
        #expect(snippet.matches(search: "") && snippet.matches(search: "GRÖ") && snippet.matches(search: "gro"))
        #expect(snippet.matches(search: "ordner du") && snippet.matches(search: "sort") && !snippet.matches(search: "ordner df"))
    }

    @Test func savesAndDropsOnlyBadOnes() throws {
        let folder = try TemporaryFolder(), store = StateStore(folder: folder.path)
        var state = SavedState()
        #expect(state.snippets.isEmpty)
        state.snippets = [try Snippet(name: "Uptime", command: "uptime"), try Snippet(name: "Two", command: "a\nb")]
        try store.save(state)
        #expect(store.load() == state)
        try folder.write("state.json", #"{"hidden":["x"],"snippets":[{"id":"6F0E8C1A-0000-4000-8000-000000000001","name":"bad","command":"\u001b[A"},{"id":"nope"},{"id":"6F0E8C1A-0000-4000-8000-000000000002","name":"ok","command":"ls\n"}]}"#)
        #expect(store.load().snippets.map(\.command) == ["ls"] && store.load().hidden == ["x"])
    }
}
