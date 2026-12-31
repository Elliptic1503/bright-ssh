import Foundation
import Testing
@testable import SSHineCore

/// The shared background connection, against a throwaway sshd on this Mac.
@Suite struct ConnectionTests {
    private let sshd: LocalSSHD
    private let paths: SSHPaths
    private let box: SSHTarget

    init() throws {
        sshd = try LocalSSHD()
        paths = .override(sshd.folder)
        box = try SSHTarget(host: "box")
        try sshd.write("known_hosts", "[127.0.0.1]:\(sshd.port) \(sshd.hostKey)\n")
        try configure()
    }

    private func configure(key: String = "user_key", _ extra: String = "") throws {
        try sshd.write("config", """
        Host box
          HostName 127.0.0.1
          Port \(sshd.port)
          IdentityFile "\(sshd.folder)/\(key)"
          IdentitiesOnly yes
          IdentityAgent none
        \(extra)
        """)
    }

    private func pool(idle: Int = 60) throws -> ConnectionPool {
        let folder = try SocketFolder.prepare()
        return ConnectionPool(paths: paths, idleSeconds: idle) { "\(folder)/\(getpid())-c\(UUID().uuidString.prefix(6))" }
    }
    private var logins: Int { sshd.read("sshd.log").components(separatedBy: "Accepted publickey").count - 1 }
    private var departures: Int { sshd.read("sshd.log").components(separatedBy: "Disconnected from user").count - 1 }
    private var contacts: Int { sshd.read("sshd.log").components(separatedBy: "Connection from").count - 1 }

    @Test func everyoneSharesOneLogin() async throws {
        let pool = try pool(), target = box
        let answers = try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0..<8 { group.addTask { try await pool.run("echo number \(index)\n", on: target) } }
            return try await group.reduce(into: Set<String>()) { $0.insert($1) }
        }
        #expect(answers == Set((0..<8).map { "number \($0)\n" }))
        #expect(logins == 1)
        await pool.closeAll()
    }

    @Test func filesShareTheLoginToo() async throws {
        let pool = try pool()
        _ = try await pool.run("true\n", on: box)
        let first = try await pool.openFiles(on: box), second = try await pool.openFiles(on: box)
        #expect(try await first.home().text == NSHomeDirectory())
        first.stop()
        let names = try await second.list(RemotePath(SafeFile.real(sshd.folder))!).map(\.name.text)
        #expect(names.contains("sshd_config") && logins == 1)
        // With the shared connection gone, the next one logs in again.
        await pool.closeAll()
        await #expect(throws: SFTPError.ended(.lost)) { try await second.home() }
        #expect(try await pool.openFiles(on: box).home().text == NSHomeDirectory())
        #expect(logins == 2)
        await pool.closeAll()
    }

    /// Settings can change in the middle of a copy.
    @Test func aRetiredConnectionFinishesItsWork() async throws {
        let pool = try pool(), socket = try await pool.socket(for: box), old = try await pool.openFiles(on: box)
        func isRunning() async throws -> Bool { try await ToolRunner.run("/usr/bin/pgrep", ["-f", socket]).succeeded }
        await pool.retire(box)
        #expect(try await old.home().text == NSHomeDirectory())
        #expect(try await pool.openFiles(on: box).home().text == NSHomeDirectory() && logins == 2, "new work logs in again")
        #expect(try await isRunning())
        old.stop()
        for _ in 0..<100 where try await isRunning() { try await Task.sleep(for: .milliseconds(50)) }
        #expect(try await !isRunning(), "nothing is left of the old one")
        await pool.closeAll()
    }

    @Test func aServerWithoutSFTPSaysSo() async throws {
        let bare = try LocalSSHD(offersFiles: false)
        try sshd.write("known_hosts", "[127.0.0.1]:\(bare.port) \(bare.hostKey)\n")
        try sshd.write("config", "Host box\n  HostName 127.0.0.1\n  Port \(bare.port)\n  IdentityFile \"\(bare.folder)/user_key\"\n  IdentitiesOnly yes\n  IdentityAgent none\n")
        let pool = try pool(), target = box
        await #expect(throws: SFTPError.unavailable) { try await pool.openFiles(on: target) }
        await pool.closeAll()
    }

    /// Settings meant for terminals would make a background login fail, or do things nobody asked for.
    @Test func ignoresWhatOnlyTerminalsNeed() async throws {
        let marker = sshd.folder + "/local-command-ran"
        try configure("""
          LocalForward 127.0.0.1:\(sshd.port) 127.0.0.1:9
          ExitOnForwardFailure yes
          RemoteCommand echo wrong
          RequestTTY force
          PermitLocalCommand yes
          LocalCommand touch "\(marker)"
          ControlMaster auto
          ControlPath "\(sshd.folder)/own-socket"
          ControlPersist yes
        """)
        let pool = try pool()
        #expect(try await pool.run("echo right\n", on: box) == "right\n")
        #expect(!FileManager.default.fileExists(atPath: marker) && !FileManager.default.fileExists(atPath: sshd.folder + "/own-socket"))
        await pool.closeAll()
    }

    @Test func leavesWhenIdleAndComesBackWhenNeeded() async throws {
        let pool = try pool(idle: 2)
        _ = try await pool.run("true\n", on: box)
        // On a slow machine a connection can leave before it's used, which takes one more login. So the exact number varies.
        let before = logins
        for _ in 0..<200 where departures < before { try await Task.sleep(for: .milliseconds(100)) }
        #expect(before > 0 && departures >= before)
        #expect(try await pool.run("echo back\n", on: box) == "back\n")
        #expect(logins > before)
        await pool.closeAll()
    }

    @Test func oneRefusalStopsEverythingUntilSomeoneRetries() async throws {
        try LocalSSHD.makeKey(sshd.folder + "/stranger", type: "ed25519")
        try configure(key: "stranger")
        let pool = try pool(), login = "\(NSUserName())@127.0.0.1"
        for _ in 0..<4 { await #expect(throws: LoginProblem.refused(login: login)) { try await pool.run("true\n", on: box) } }
        #expect(contacts == 1, "only the first one reached the server")
        try configure()
        await #expect(throws: LoginProblem.refused(login: login)) { try await pool.run("true\n", on: box) }
        await pool.allow(box)
        #expect(try await pool.run("echo in\n", on: box) == "in\n")
        await pool.closeAll()
    }

    @Test func neverAcceptsAKeyItself() async throws {
        let pool = try pool()
        try sshd.write("known_hosts", "")
        await #expect(throws: LoginProblem.hostKeyUnknown) { try await pool.run("true\n", on: box) }
        #expect(sshd.read("known_hosts") == "")
        try LocalSSHD.makeKey(sshd.folder + "/other", type: "ed25519")
        let wrong = "[127.0.0.1]:\(sshd.port) " + sshd.read("other.pub").split(separator: " ").prefix(2).joined(separator: " ") + "\n"
        try sshd.write("known_hosts", wrong)
        await pool.allow(box)
        await #expect(throws: LoginProblem.hostKeyChanged) { try await pool.run("true\n", on: box) }
        #expect(sshd.read("known_hosts") == wrong)
    }

    @Test func anUnreachableServerMayBeTriedAgain() async throws {
        sshd.stop()
        let pool = try pool()
        do { _ = try await pool.run("true\n", on: box); Issue.record("it can't have worked") } catch let problem as LoginProblem {
            #expect(!problem.needsUser && problem.explanation.contains("Connection refused"), "\(problem)")
        }
    }

    @Test(.enabled(if: LocalSSHD.describesConnections), .timeLimit(.minutes(1)), arguments: [("", true), ("KexAlgorithms curve25519-sha256", false)])
    func saysIfAConnectionIsPostQuantum(settings: String, expected: Bool) async throws {
        let other = try LocalSSHD(settings: settings)
        try sshd.write("known_hosts", "[127.0.0.1]:\(other.port) \(other.hostKey)\n")
        try sshd.write("config", "Host box\n  HostName 127.0.0.1\n  Port \(other.port)\n  IdentityFile \"\(other.folder)/user_key\"\n  IdentitiesOnly yes\n  IdentityAgent none\n")
        let pool = try pool()
        #expect(try await pool.run("echo in\n", on: box) == "in\n")
        let (target, exchange) = try #require(await pool.keyExchanges.first { _ in true })
        #expect(target == box && exchange.isPostQuantum == expected, "\(exchange)")
        await pool.closeAll()
    }

    /// What a Mac with a newer ssh will see of servers that never get updates.
    @Test func aServerThatIsTooOldIsNamedAsTheReason() async throws {
        let old = try LocalSSHD(settings: "KexAlgorithms diffie-hellman-group14-sha256")
        try sshd.write("known_hosts", "[127.0.0.1]:\(old.port) \(old.hostKey)\n")
        try sshd.write("config", "Host box\n  HostName 127.0.0.1\n  Port \(old.port)\n  KexAlgorithms curve25519-sha256\n  IdentityFile none\n  IdentityAgent none\n")
        let expected = "The server and this Mac's ssh have no key exchange method in common."
        do { _ = try await pool().run("true\n", on: box); Issue.record("it can't have worked") } catch let problem as LoginProblem {
            #expect(!problem.needsUser && problem.explanation.contains(expected), "\(problem)")
        }
        do { _ = try await HostKeyTool(paths: paths).currentKey(of: Server(typed: box)); Issue.record("it can't have worked") } catch let error as ResolveError {
            #expect(error.message.hasPrefix(expected), "\(error)")
        }
        let folder = try SocketFolder.prepare(), socket = "\(folder)/\(getpid())-o\(UUID().uuidString.prefix(6))"
        let pane = try PTYProcess(SSHPaths.ssh, PaneCommand.arguments(paths: paths, target: box, socket: socket))
        let status = await pane.exitStatus()
        guard case .failed(let reason?) = PaneEnding(status: status, loggedIn: false, lines: pane.output.components(separatedBy: "\r\n"), user: "alice", host: "box") else {
            Issue.record("\(pane.describe)"); return
        }
        #expect(reason.hasPrefix(expected))
    }

    /// macOS has no /proc, which makes this Mac a handy server that isn't Linux.
    @Test func otherSystemsAreToldApart() async throws {
        let pool = try pool()
        let report = try await pool.check(box)
        #expect(report.system == "Darwin" && report.reboot.isUnknown)
        var updates: [String] = []
        for await update in pool.stats(for: box) { if case .unsupported(let system) = update { updates.append(system) } }
        #expect(updates == ["Darwin"])
        #expect(logins == 1)
        await pool.closeAll()
    }

    /// ssh hands a jump host's ssh almost none of its options, which used to send it three empty passwords.
    @Test func aJumpHostThatRefusesIsAskedOnceAndGetsNoPasswords() async throws {
        let gate = try LocalSSHD(asksForPasswords: true)
        try LocalSSHD.makeKey(sshd.folder + "/stranger", type: "ed25519")
        try sshd.write("config", """
        Host box
          HostName 127.0.0.1
          Port \(sshd.port)
          ProxyJump gate
        Host gate
          HostName 127.0.0.1
          Port \(gate.port)
        Host *
          IdentityFile "\(sshd.folder)/stranger"
          IdentitiesOnly yes
          IdentityAgent none
          UserKnownHostsFile "\(sshd.folder)/known_hosts"
          GlobalKnownHostsFile /dev/null
        """)
        try sshd.write("known_hosts", "[127.0.0.1]:\(sshd.port) \(sshd.hostKey)\n[127.0.0.1]:\(gate.port) \(gate.hostKey)\n")
        let pool = try pool()
        for _ in 0..<3 {
            await #expect(throws: LoginProblem.refused(login: "\(NSUserName())@127.0.0.1")) { try await pool.run("true\n", on: box) }
        }
        func count(_ text: String) -> Int { gate.read("sshd.log").components(separatedBy: text).count - 1 }
        #expect(count("Connection from") == 1)
        #expect(count("Failed password") == 0)

        // Asking for a host key goes the same way.
        let resolved = try await SSHResolver(paths: paths).resolve(box).get()
        let server = Server(id: "box", name: "box", otherNames: [], target: box, resolved: resolved, origin: .knownHosts, keys: [])
        await #expect(throws: (any Error).self) { try await HostKeyTool(paths: paths).currentKey(of: server) }
        #expect(count("Connection from") == 2)
        #expect(count("Failed password") == 0)
    }
}
