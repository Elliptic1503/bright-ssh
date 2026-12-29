import Foundation
import Testing
@testable import BrightCore

private func key(_ name: String) -> String { "ssh-ed25519 " + Data("key-\(name)".utf8).base64EncodedString() }

/// These use the real ssh and ssh-keygen, but only on files in a temporary folder.
@Suite struct CatalogTests {
    final class Folder {
        let paths: SSHPaths
        init(config: String = "", knownHosts: String = "") throws {
            let path = NSTemporaryDirectory() + "bssh-cat-" + UUID().uuidString.prefix(8)
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            paths = .override(path)
            try Data(config.utf8).write(to: URL(fileURLWithPath: paths.config))
            try Data(knownHosts.utf8).write(to: URL(fileURLWithPath: paths.knownHosts))
        }
        deinit { try? FileManager.default.removeItem(atPath: paths.folder) }
    }

    @Test func mergesConfigAndKnownHosts() async throws {
        let folder = try Folder(config: """
        Host web
          HostName web.example.org
          User alice
        Host web-root
          HostName web.example.org
          User root
        Host twin1 twin2
          HostName 192.0.2.7
        Host alpha beta
          User shared
        Host inner
          HostName 10.0.0.5
          ProxyJump web
        Host 192.0.2.*
          User pattern
        """, knownHosts: """
        web.example.org,192.0.2.1 \(key("web"))
        [git.example.org]:2222 \(key("git"))
        192.0.2.50 \(key("fifty"))
        """)
        let snapshot = await CatalogLoader(paths: folder.paths).load()
        let servers = Dictionary(uniqueKeysWithValues: snapshot.servers.map { ($0.id, $0) })
        #expect(Set(servers.keys) == ["web", "web-root", "twin1", "alpha", "beta", "inner", "[git.example.org]:2222", "192.0.2.50"])
        #expect(servers["web"]?.keys.count == 1 && servers["web-root"]?.keys.count == 1)
        #expect(servers["web"]?.otherNames.contains("192.0.2.1") == true)
        #expect(servers["twin1"]?.otherNames == ["twin2"])
        #expect(servers["inner"]?.resolved?.indirectRoute != nil)
        #expect(servers["[git.example.org]:2222"]?.target.port == 2222)
        #expect(servers["192.0.2.50"]?.resolved?.user == "pattern")
    }

    @Test func generalPortSettingDoesNotMoveAKnownServer() async throws {
        let folder = try Folder(config: "Host *\n  Port 2200", knownHosts: "plain.example.org \(key("p"))")
        let server = try #require(await CatalogLoader(paths: folder.paths).load().servers.first)
        #expect(server.resolved?.port == 22 && server.target.port == 22)
    }

    @Test func countsHashedEntriesAndMatchesKnownNames() async throws {
        let folder = try Folder(config: "Host web\n  HostName web.example.org", knownHosts: """
        web.example.org \(key("web"))
        [other.example.org]:2022 \(key("other"))
        secret.example.org \(key("secret"))
        """)
        let hash = try await ToolRunner.run(SSHPaths.sshKeygen, ["-H", "-f", folder.paths.knownHosts])
        #expect(hash.succeeded)
        let snapshot = await CatalogLoader(paths: folder.paths).load(added: [try SSHTarget(host: "other.example.org", port: 2022)])
        #expect(snapshot.hashedTotal == 3 && snapshot.hashedUnmatched == 1)
        #expect(snapshot.servers.count == 2)
        #expect(snapshot.servers.allSatisfy { $0.keys.count == 1 })
    }

    @Test func addedServerKeepsItsUserOnceItIsKnown() async throws {
        let folder = try Folder(knownHosts: "new.example.org \(key("new"))")
        let target = try SSHTarget(host: "new.example.org", user: "alice")
        let servers = await CatalogLoader(paths: folder.paths).load(added: [target]).servers
        #expect(servers.count == 1 && servers[0].origin == .knownHosts)
        #expect(servers[0].resolved?.user == "alice")
    }

    @Test func reportsABrokenConfigOnce() async throws {
        let folder = try Folder(config: "Host a b c\n  Bogus yes")
        let snapshot = await CatalogLoader(paths: folder.paths).load()
        #expect(snapshot.servers.count == 3)
        #expect(snapshot.problems.count == 1)
    }

    @Test func survivesMissingFiles() async throws {
        let folder = try Folder()
        try FileManager.default.removeItem(atPath: folder.paths.config)
        try FileManager.default.removeItem(atPath: folder.paths.knownHosts)
        let snapshot = await CatalogLoader(paths: folder.paths).load()
        #expect(snapshot.servers.isEmpty && snapshot.problems.isEmpty)
    }

    @Test func fiftyServersLoadQuickly() async throws {
        let config = (0..<50).map { "Host server\($0)\n  HostName 192.0.2.\($0)\n  User u\($0)" }.joined(separator: "\n")
        let folder = try Folder(config: config)
        let clock = ContinuousClock()
        let time = await clock.measure { _ = await CatalogLoader(paths: folder.paths).load() }
        #expect(time < .seconds(5), "generous, because CI machines are slow")
    }
}

@Suite struct HostKeyTests {
    @Test func readsTheCurrentKeyAndSpotsAChange() async throws {
        let server = try LocalSSHD()
        try server.write("config", "Host probe\n  HostName 127.0.0.1\n  Port \(server.port)\n  ControlMaster auto\n  ControlPath \(server.folder)/cm\n  ControlPersist 60")
        try server.write("known_hosts", "[127.0.0.1]:\(server.port) \(server.hostKey)\n")
        let paths = SSHPaths.override(server.folder)
        let loader = CatalogLoader(paths: paths), tool = HostKeyTool(paths: paths)

        var row = try #require(await loader.load().servers.first)
        let before = server.read("known_hosts")
        let offered = try await tool.currentKey(of: row)
        #expect(HostKeyComparison.compare(stored: row.keys, offered: offered) == .matches(offered))

        // Store a different key, as if the server had been replaced.
        try server.write("known_hosts", "[127.0.0.1]:\(server.port) \(key("old"))\n")
        row = try #require(await loader.load().servers.first)
        let comparison = HostKeyComparison.compare(stored: row.keys, offered: try await tool.currentKey(of: row))
        guard case .changed(let old, let new) = comparison else { Issue.record("expected a change, got \(comparison)"); return }
        #expect(new == offered && old.count == 1)
        #expect(server.read("known_hosts") != before && server.read("known_hosts").contains(key("old")), "the stored key is never replaced")
        #expect(!server.read("sshd.log").contains("Accepted"), "checking a key never logs in")
    }

    @Test func backupKeepsEveryKeyWhenAServerHasSeveralNames() async throws {
        let text = "web.example.org \(key("web"))\n192.0.2.9 \(key("web"))\nother.example.org \(key("other"))\n"
        let folder = try CatalogTests.Folder(knownHosts: text)
        let server = try #require(await CatalogLoader(paths: folder.paths).load().servers.first { $0.name == "web.example.org" })
        #expect(server.keys.count == 2)
        try await HostKeyTool(paths: folder.paths).removeKeys(of: server)
        #expect(try String(contentsOfFile: folder.paths.knownHosts, encoding: .utf8) == "other.example.org \(key("other"))\n")
        #expect(try String(contentsOfFile: folder.paths.knownHosts + ".old", encoding: .utf8) == text)
    }

    @Test func removesOnlyTheNamedServer() async throws {
        let folder = try CatalogTests.Folder(knownHosts: "a.example.org \(key("a"))\n[a.example.org]:2222 \(key("a2"))\nb.example.org \(key("b"))\n")
        let tool = HostKeyTool(paths: folder.paths)
        try await tool.removeKeys(for: "[a.example.org]:2222", in: folder.paths.knownHosts)
        let left = KnownHostsParser.parse(try String(contentsOfFile: folder.paths.knownHosts, encoding: .utf8), file: "f")
        #expect(left.flatMap(\.concreteNames).map(\.text) == ["a.example.org", "b.example.org"])
        #expect(FileManager.default.fileExists(atPath: folder.paths.knownHosts + ".old"))
        await #expect(throws: (any Error).self) { try await tool.removeKeys(for: "nothere.example.org", in: folder.paths.knownHosts) }
        await #expect(throws: (any Error).self) { try await tool.removeKeys(for: "-f/etc/passwd", in: folder.paths.knownHosts) }
    }
}

@Suite struct NetworkTests {
    @Test func probesRealSockets() async throws {
        let server = try LocalSSHD()
        let probe = NetworkProbe()
        guard case .connected = await probe.probe(Endpoint(host: "127.0.0.1", port: server.port), timeout: 5) else {
            Issue.record("expected a connection"); return
        }
        #expect(await SharedProber.resolve("localhost") != nil)
        #expect(await SharedProber.resolve("nope.invalid") == nil)
        server.stop()
        #expect(await probe.probe(Endpoint(host: "127.0.0.1", port: server.port), timeout: 5) == .refused)
        #expect(await probe.probe(Endpoint(host: "nope.invalid", port: 22), timeout: 5) == .nameNotFound)
    }

    @Test func noticesReplacedAndNewFiles() async throws {
        let folder = try CatalogTests.Folder(config: "Host a")
        let (changes, continuation) = AsyncStream<Void>.makeStream()
        let watcher = FileWatcher(files: [folder.paths.config, folder.paths.folder + "/later"], folders: []) { continuation.yield() }
        #expect(watcher != nil)
        func changed(by action: () throws -> Void) async throws -> Bool {
            try await Task.sleep(for: .milliseconds(400))
            try action()
            return await withTaskGroup(of: Bool.self) { group in
                group.addTask { for await _ in changes { return true }; return false }
                group.addTask { try? await Task.sleep(for: .seconds(6)); return false }
                defer { group.cancelAll() }
                return await group.next()!
            }
        }
        #expect(try await changed { try Data("Host b".utf8).write(to: URL(fileURLWithPath: folder.paths.config), options: .atomic) })
        #expect(try await changed { try Data("Host c".utf8).write(to: URL(fileURLWithPath: folder.paths.folder + "/later")) })
        withExtendedLifetime(watcher) {}
    }
}
