import Foundation
import Testing
@testable import SSHineCore

@Suite struct ServerSettingsTests {
    @Test func writesAndReadsBackEverySetting() throws {
        let settings = ServerSettings(
            hostName: "192.0.2.9", user: "DOMAIN\\alice", port: 2222, identityFile: "~/.ssh/my key 100%", identitiesOnly: true, useKeychain: true,
            proxyJump: "bob@jump.example.org:2200,other", forwardAgent: false, compression: true, keepAlive: 30)
        try settings.validate()
        let config = AppConfig(blocks: [.init(names: ["web", "www"], settings: settings)])
        #expect(try AppConfig(text: config.text) == config)
        #expect(config.text.contains("Host web www\n"))
        #expect(config.text.contains("IdentityFile \"~/.ssh/my key 100%%\""), "ssh would expand a single percent sign")
    }

    @Test(arguments: [
        ServerSettings(user: "a\nProxyCommand evil"), ServerSettings(user: "-oProxyCommand=evil"), ServerSettings(user: "a b"),
        ServerSettings(user: "%h"), ServerSettings(user: "${HOME}"), ServerSettings(user: ""), ServerSettings(user: "a#b"),
        ServerSettings(hostName: "a\nUser root"), ServerSettings(hostName: "*"), ServerSettings(hostName: "%h.example.org"),
        ServerSettings(port: 0), ServerSettings(port: 70000), ServerSettings(keepAlive: -1),
        ServerSettings(identityFile: "id"), ServerSettings(identityFile: "/a\nUser root"), ServerSettings(identityFile: "/a\"b"),
        ServerSettings(identityFile: "/${HOME}/id"), ServerSettings(identityFile: "/a\u{2028}b"), ServerSettings(identityFile: "/a\u{202E}b"),
        ServerSettings(proxyJump: ""), ServerSettings(proxyJump: "a,"), ServerSettings(proxyJump: "a, b"),
        ServerSettings(proxyJump: "ssh://a"), ServerSettings(proxyJump: "-oProxyCommand=evil"), ServerSettings(proxyJump: "a\nb"),
    ])
    func refusesValuesThatCouldDoSomethingElse(settings: ServerSettings) {
        #expect(throws: (any Error).self) { try settings.validate() }
    }

    @Test(arguments: ["*", "a*", "!a", "a?", "a b", "a\nb", "-a", "", "a,b", "#a"])
    func refusesNamesThatAreNotOneServer(name: String) {
        #expect(throws: (any Error).self) { try AppConfig(blocks: [.init(names: [name], settings: .init(user: "a"))]).validate() }
    }

    @Test func keepsUnknownOptionsButNotUnknownStructure() throws {
        let text = "Host web\n  User alice\n  LocalForward 8080 localhost:80\n"
        let config = try AppConfig(text: text)
        #expect(config.text.contains("  LocalForward 8080 localhost:80\n"))
        #expect(throws: ResolveError.self) { try AppConfig(text: "Match all\n  User a\n") }
        #expect(throws: ResolveError.self) { try AppConfig(text: "User a\nHost b\n") }
    }

    @Test func settingANameReplacesItsOldBlock() {
        var config = AppConfig(blocks: [.init(names: ["a", "b"], settings: .init(user: "one"))])
        config.set(.init(user: "two"), for: ["a"])
        #expect(config.settings(for: "a")?.user == "two" && config.settings(for: "b")?.user == "one")
        config.set(.init(), for: ["a", "b"])
        #expect(config.blocks.isEmpty)
    }
}

@Suite struct SettingsFieldsTests {
    private func server(_ settings: ServerSettings? = nil, user: String? = nil, port: Int? = nil) throws -> Server {
        var server = Server(typed: try SSHTarget(host: "web", user: user, port: port))
        server.settings = settings
        return server
    }

    @Test func givesBackWhatWasSaved() throws {
        let settings = ServerSettings(user: "alice", port: 2222, identityFile: "~/.ssh/id_web", identitiesOnly: true, useKeychain: false, proxyJump: "jump",
                                      forwardAgent: false, compression: true, keepAlive: 45)
        let server = try server(settings)
        #expect(try SettingsFields(server).settings(for: server) { _ in true } == settings)
    }

    @Test func emptyFieldsLeaveItToTheRestOfTheConfig() throws {
        let server = try server()
        var fields = SettingsFields(server)
        #expect(try fields.settings(for: server).isEmpty)
        fields.user = "  "; fields.port = " "; fields.jump = ""
        #expect(try fields.settings(for: server).isEmpty)
        fields.port = " 2200 "
        #expect(try fields.settings(for: server) == ServerSettings(port: 2200))
    }

    @Test func whatWasTypedForANewServerBecomesASetting() throws {
        let server = try server(user: "bob", port: 2200)
        #expect(try SettingsFields(server).settings(for: server) == ServerSettings(user: "bob", port: 2200))
    }

    @Test func refusesWhatCantWork() throws {
        let server = try server()
        func fields(_ edit: (inout SettingsFields) -> Void) -> SettingsFields { var fields = SettingsFields(server); edit(&fields); return fields }
        for broken in [fields { $0.port = "ssh" }, fields { $0.port = "0" }, fields { $0.user = "-oProxyCommand=evil" }, fields { $0.jump = "web" }, fields { $0.key = "id_web" }] {
            #expect(throws: (any Error).self) { try broken.settings(for: server) { _ in true } }
        }
        #expect(throws: ResolveError(message: "There's no key at /nowhere/id.")) { try fields { $0.key = "/nowhere/id" }.settings(for: server) { _ in false } }
    }

    @Test func tellsWhereAValueComesFrom() {
        let origins = SettingOrigins(inherited: ResolvedHost(output: "user bob\nport 22\nidentityfile ~/.ssh/a\nidentityfile ~/.ssh/b\nproxyjump jump\n"),
                                     standard: ResolvedHost(output: "user me\nport 22\nidentityfile ~/.ssh/a\n"))
        #expect(origins.source(of: "user", isSetHere: true) == .app)
        #expect(origins.source(of: "user", isSetHere: false) == .config)
        #expect(origins.source(of: "port", isSetHere: false) == .standard)
        #expect(origins.source(of: "identityfile", isSetHere: false) == .config && origins.source(of: "proxyjump", isSetHere: false) == .config)
        #expect(origins.source(of: "compression", isSetHere: false) == .standard, "ssh doesn't mention it at all")
    }
}

@Suite struct SharedConfigTests {
    final class Folder {
        let paths: SSHPaths
        var shared: SharedConfig { SharedConfig(paths: paths) }
        init(_ config: String?) throws {
            let path = NSTemporaryDirectory() + "bssh-cfg-" + UUID().uuidString.prefix(8)
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            paths = .override(path)
            if let config { try write(config) }
        }
        func write(_ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: paths.config)) }
        var config: String? { FileManager.default.contents(atPath: paths.config).map { String(decoding: $0, as: UTF8.self) } }
        var files: [String] { (try? FileManager.default.contentsOfDirectory(atPath: paths.folder).sorted()) ?? [] }
        deinit { try? FileManager.default.removeItem(atPath: paths.folder) }
    }
    private let alice = AppConfig(blocks: [.init(names: ["web"], settings: .init(user: "alice"))])

    /// Odd endings, missing final newlines and bytes that aren't text must all survive.
    @Test(arguments: ["Host web\n  User bob\n", "Host web\n  User bob", "", "\n\n# note\n", "# caf\u{E9}\r\nHost web\r\n  User bob\r\n"])
    func undoRestoresTheExactBytes(original: String) async throws {
        let folder = try Folder(original), shared = folder.shared
        let change = try #require(try shared.planSetUp())
        #expect(shared.status() == .notSetUp && folder.config == original, "planning changes nothing")
        try await shared.save(alice, change: change, edited: ["web"], servers: [])
        #expect(shared.status() == .active)
        #expect(folder.config == shared.includeLine + "\n" + original)
        #expect(try shared.planSetUp() == nil)
        let backup = try #require(change.backup)
        #expect(FileManager.default.contents(atPath: backup) == Data(original.utf8))
        try shared.undo(shared.planUndo())
        #expect(folder.config == original)
        #expect(!FileManager.default.fileExists(atPath: shared.appFile))
        #expect(folder.files.count == 2, "only the config and the backup are left")
    }

    @Test func undoKeepsWhatOtherToolsAdded() async throws {
        let folder = try Folder("Host web\n"), shared = folder.shared
        try await shared.save(alice, change: shared.planSetUp(), edited: ["web"], servers: [])
        try folder.write("Include /tmp/other-tool\n" + folder.config! + "Host later\n")
        guard case .notFirst(2, "Include /tmp/other-tool", nil) = shared.status() else { Issue.record("\(shared.status())"); return }
        try shared.undo(shared.planUndo())
        #expect(folder.config == "Include /tmp/other-tool\nHost web\nHost later\n")
    }

    /// The app's judgement has to match what ssh really does with a line that isn't first.
    @Test(arguments: [
        ("Include /tmp/other-tool", nil, true), ("Host *\n  Compression yes", nil, true), ("Match all\n  Compression yes", nil, true),
        ("Host other\n  User x", "Host other", false), ("Match host other\n  User x", "Match host other", false),
        ("Host other\n  User x\nHost *", nil, true),
    ] as [(String, String?, Bool)])
    func knowsWhenSshSkipsTheLine(above: String, block: String?, applies: Bool) async throws {
        let folder = try Folder("Host web\n"), shared = folder.shared
        try await shared.save(alice, change: shared.planSetUp(), edited: ["web"], servers: [])
        try folder.write(above + "\n" + folder.config!)
        guard case .notFirst(_, _, let found) = shared.status() else { Issue.record("\(shared.status())"); return }
        #expect(found == block)
        let user = try await SSHResolver(paths: folder.paths).resolve(SSHTarget(host: "web")).get().user
        #expect((user == "alice") == applies)
        // The undo shows what follows the line, not the top of the file.
        #expect(try shared.planUndo()?.context == ["Host web"])
    }

    @Test func movesTheLineBackToTheTop() async throws {
        let folder = try Folder(nil), shared = folder.shared
        try folder.write("# mine\nHost web\n  User bob\n\(shared.includeLine)\n")
        let change = try #require(try shared.planSetUp())
        #expect(change.kind == .moveToTop && change.removed == [shared.includeLine])
        try await shared.save(alice, change: change, edited: ["web"], servers: [])
        #expect(folder.config == "\(shared.includeLine)\n# mine\nHost web\n  User bob\n")
    }

    @Test func removesAConfigItMadeItself() async throws {
        let folder = try Folder(nil), shared = folder.shared
        let change = try #require(try shared.planSetUp())
        #expect(change.createsFile && change.backup == nil)
        try await shared.save(alice, change: change, edited: ["web"], servers: [])
        #expect(try FileManager.default.attributesOfItem(atPath: folder.paths.config)[.posixPermissions] as? Int == 0o600)
        // Saving again must not forget who made it.
        try await shared.save(shared.load(), edited: ["web"], servers: [])
        try shared.undo(shared.planUndo())
        #expect(folder.files == [])
    }

    @Test func keepsPermissionsAttributesAndSymlinks() async throws {
        let folder = try Folder(nil), shared = folder.shared
        let real = folder.paths.folder + "/dotfiles-config"
        try Data("Host web\n".utf8).write(to: URL(fileURLWithPath: real))
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: real)
        setxattr(real, "org.example.note", "hi", 2, 0, 0)
        try FileManager.default.createSymbolicLink(atPath: folder.paths.config, withDestinationPath: "dotfiles-config")
        try await shared.save(alice, change: shared.planSetUp(), edited: ["web"], servers: [])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: folder.paths.config) == "dotfiles-config")
        #expect(try FileManager.default.attributesOfItem(atPath: real)[.posixPermissions] as? Int == 0o640)
        #expect(getxattr(real, "org.example.note", nil, 0, 0, 0) == 2)
        #expect(folder.config?.hasPrefix(shared.includeLine + "\n") == true)
        #expect(try FileManager.default.attributesOfItem(atPath: shared.appFile)[.posixPermissions] as? Int == 0o600)
    }

    @Test func refusesToOverwriteAnEditMadeMeanwhile() async throws {
        let folder = try Folder("Host web\n"), shared = folder.shared
        let change = try shared.planSetUp()
        try folder.write("Host web\nHost new\n")
        await #expect(throws: FileChangeError.self) { try await shared.save(alice, change: change, edited: ["web"], servers: []) }
        #expect(folder.config == "Host web\nHost new\n" && folder.files == ["config"])
    }

    @Test func refusesFilesItCannotReplaceSafely() async throws {
        let folder = try Folder("Host web\n"), shared = folder.shared, original = folder.paths.config
        try FileManager.default.linkItem(atPath: original, toPath: original + "-hard")
        await #expect(throws: FileChangeError.hardLinked(try SafeFile.real(original))) {
            try await shared.save(alice, change: shared.planSetUp(), edited: ["web"], servers: [])
        }
        #expect(!FileManager.default.fileExists(atPath: shared.appFile), "half a change is worse than none")
        try FileManager.default.removeItem(atPath: original + "-hard")
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: original)
        await #expect(throws: FileChangeError.notYours(try SafeFile.real(original))) {
            try await shared.save(alice, change: shared.planSetUp(), edited: ["web"], servers: [])
        }
        #expect(folder.config == "Host web\n")
        try FileManager.default.removeItem(atPath: original)
        try FileManager.default.createSymbolicLink(atPath: original, withDestinationPath: "missing")
        #expect(throws: FileChangeError.brokenLink(original)) { try shared.planSetUp() }
    }

    @Test func nothingIsSavedIfSshRejectsTheConfig() async throws {
        let folder = try Folder("Host web\n  Nonsense yes\n"), shared = folder.shared
        await #expect(throws: ResolveError.self) {
            try await shared.save(alice, change: shared.planSetUp(), edited: ["web"], servers: [])
        }
        #expect(folder.files == ["config"])
    }

    @Test func nothingIsSavedIfAnEarlierLineWins() async throws {
        let folder = try Folder(nil), shared = folder.shared
        try folder.write("Host web\n  User bob\nHost *\n\(shared.includeLine)\n")
        let error = await #expect(throws: ResolveError.self) { try await shared.save(alice, edited: ["web"], servers: []) }
        #expect(error?.message.contains("“bob”") == true)
        #expect(folder.files == ["config"])
    }
}
