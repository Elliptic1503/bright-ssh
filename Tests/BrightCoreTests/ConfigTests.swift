import Foundation
import Testing
@testable import BrightCore

/// A folder that is removed afterwards. Nothing here goes near ~/.ssh.
final class TemporaryFolder {
    let path: String
    init() throws {
        path = NSTemporaryDirectory() + "bssh-test-" + UUID().uuidString.prefix(8)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    deinit { try? FileManager.default.removeItem(atPath: path) }
    @discardableResult func write(_ name: String, _ text: String) throws -> String {
        let file = path + "/" + name
        try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: file))
        return file
    }
}

@Suite struct ConfigTests {
    private func scan(_ folder: TemporaryFolder, _ text: String) throws -> ConfigScan {
        SSHConfigScanner(home: folder.path, includeBase: folder.path).scan(try folder.write("config", text))
    }

    @Test func findsAliasesAndSkipsPatterns() throws {
        let result = try scan(TemporaryFolder(), """
        # Host commented
        Host web db
          HostName 192.0.2.1
        host=equals
        HOST "quoted name" 'single' # trailing comment
        Host *.example.org !skip w?b *
        Match host other
          User x
        Host -oProxyCommand=evil fine
        """)
        #expect(result.aliases.map(\.name) == ["web", "db", "equals", "single", "fine"])
        #expect(result.aliases.first?.line == 2)
    }

    @Test func negatedAliasIsNotListed() throws {
        #expect(try scan(TemporaryFolder(), "Host web !web db").aliases.map(\.name) == ["db"])
    }

    @Test func followsIncludes() throws {
        let folder = try TemporaryFolder()
        try folder.write("conf.d/a.conf", "Include \(folder.path)/deep\nHost alpha")
        try folder.write("conf.d/b.conf", "Host beta")
        try folder.write("conf.d/skip.txt", "Host nope")
        try folder.write("deep", "Host gamma")
        try folder.write("tilde", "Host delta")
        let result = try scan(folder, "Include conf.d/*.conf missing\nInclude ~/tilde\nHost local")
        #expect(result.aliases.map(\.name) == ["gamma", "alpha", "beta", "delta", "local"])
        #expect(result.files.contains(folder.path + "/missing"))
        #expect(result.folders == [folder.path + "/conf.d"])
    }

    @Test func includeInsideAHostBlockOnlyCountsForThatHost() throws {
        let folder = try TemporaryFolder()
        try folder.write("extra", "Host web\nHost other")
        #expect(try scan(folder, "Host web*\n  Include extra").aliases.map(\.name) == ["web"])
    }

    @Test func includeLoopsEnd() throws {
        let folder = try TemporaryFolder()
        let result = try scan(folder, "Host web\nInclude \(folder.path)/config")
        #expect(result.aliases.map(\.name) == ["web"])
        #expect(!result.problems.isEmpty)
    }

    @Test func readsSSHOutput() {
        let host = ResolvedHost(output: """
        user alice
        hostname Web.Example.org
        port 2222
        proxyjump none
        identityfile ~/.ssh/a
        identityfile ~/.ssh/b
        userknownhostsfile /tmp/one /tmp/two
        """)
        #expect(host.user == "alice")
        #expect(host.endpoint == Endpoint(host: "web.example.org", port: 2222))
        #expect(host.proxyJump == nil && host.indirectRoute == nil)
        #expect(host.identityFiles.count == 2)
        #expect(host.knownHostsFiles == ["/tmp/one", "/tmp/two"])
        #expect(host.knownHostsName.text == "[web.example.org]:2222")
        #expect(ResolvedHost(output: "hostname a\nport 2222\nhostkeyalias B").knownHostsName.text == "b")
    }
}
