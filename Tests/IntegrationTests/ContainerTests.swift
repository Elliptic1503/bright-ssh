import Foundation
import Testing
@testable import SSHineCore

/// Real logins to Debian, Ubuntu and Rocky. Only runs through scripts/test-containers.sh.
private let containerFolder = ProcessInfo.processInfo.environment["SSHINE_CONTAINERS"]

struct Container: Sendable, CustomTestStringConvertible {
    let system: String, port: Int, pamPort: Int, hostKey: String
    var testDescription: String { system }

    static let all: [Container] = {
        guard let containerFolder, let text = try? String(contentsOfFile: containerFolder + "/servers", encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map { line in
            let parts = line.split(separator: " ").map(String.init)
            return Container(system: parts[0], port: Int(parts[1])!, pamPort: Int(parts[2])!, hostKey: parts[3...].joined(separator: " "))
        }
    }()
}

@Suite(.enabled(if: containerFolder != nil)) struct ContainerTests {
    private let folder = containerFolder ?? ""
    private var password: String { (try? String(contentsOfFile: folder + "/password", encoding: .utf8)) ?? "" }

    /// Starts ssh exactly as a terminal pane does.
    private final class Pane {
        let process: PTYProcess
        let box: AskpassServerBox
        let socket: String
        let config: String
        var isLoggedIn: Bool { FileManager.default.fileExists(atPath: socket) }

        init(_ settings: String, name: String = "box", known: [String], saved: String?) async throws {
            config = NSTemporaryDirectory() + "bssh-box-" + UUID().uuidString.prefix(8)
            try FileManager.default.createDirectory(atPath: config, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let paths = SSHPaths.override(config)
            // Repeated in the config because options don't reach the second ssh that a jump host needs.
            let isolation = "\nHost *\n  UserKnownHostsFile \"\(paths.knownHosts)\"\n  GlobalKnownHostsFile /dev/null\n"
            try Data((settings + isolation).utf8).write(to: URL(fileURLWithPath: paths.config))
            try Data((known.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: paths.knownHosts))
            socket = try SocketFolder.prepare() + "/\(getpid())-p\(UUID().uuidString.prefix(6))"
            box = try makeAskpassServer()
            let target = try SSHTarget(host: name)
            let resolved = try await SSHResolver(paths: paths).resolve(target).get()
            process = try PTYProcess(SSHPaths.ssh, PaneCommand.arguments(paths: paths, target: target, socket: socket),
                                     environment: saved == nil ? [:] : box.server.environment)
            if let saved { box.expect(user: resolved.user, host: resolved.promptHost, password: saved, from: process.pid) }
        }

        func waitForLogin() async -> Bool {
            for _ in 0..<400 { if isLoggedIn { return true }; try? await Task.sleep(for: .milliseconds(20)) }
            return false
        }

        deinit { process.stop(); try? FileManager.default.removeItem(atPath: config); unlink(socket) }
    }

    private func settings(port: Int, _ extra: String = "") -> String {
        "Host box\n  HostName 127.0.0.1\n  Port \(port)\n  User alice\n  IdentityAgent none\n  IdentityFile none\n\(extra)"
    }
    private func known(_ container: Container) -> [String] {
        [container.port, container.pamPort].map { "[127.0.0.1]:\($0) \(container.hostKey)" }
    }

    @Test(arguments: Container.all, [false, true]) func savedPasswordLogsIn(container: Container, pam: Bool) async throws {
        let pane = try await Pane(settings(port: pam ? container.pamPort : container.port), known: known(container), saved: password)
        #expect(await pane.waitForLogin())
        pane.process.type("echo in-$((40+2)) on $(hostname)\n")
        #expect(await pane.process.waitFor("in-42 on \(container.system)"))
        #expect(!pane.process.output.contains(password))
        pane.process.type("exit\n")
        #expect(await pane.process.exitStatus() == 0)
        #expect(!pane.isLoggedIn, "ssh removes its socket when it ends")
    }

    @Test(arguments: Container.all) func wrongPasswordIsSentOnceThenAsks(container: Container) async throws {
        let pane = try await Pane(settings(port: container.port), known: known(container), saved: "not-it")
        #expect(await pane.process.waitFor("Permission denied, please try again."))
        #expect(await pane.process.waitFor("alice@127.0.0.1's password: "))
        #expect(!pane.isLoggedIn && pane.box.lookups == 1)
        pane.process.type(password + "\n")
        #expect(await pane.waitForLogin())
        #expect(!pane.process.output.contains(password))
    }

    @Test(arguments: Container.all) func withoutASavedPasswordSshAsksAsUsual(container: Container) async throws {
        let pane = try await Pane(settings(port: container.port), known: known(container), saved: nil)
        #expect(await pane.process.waitFor("alice@127.0.0.1's password: "), "\(pane.process.describe)")
        try await Task.sleep(for: .milliseconds(300))
        #expect(!pane.isLoggedIn, "waiting for a password isn't being logged in")
        pane.process.type(password + "\n")
        #expect(await pane.waitForLogin())
    }

    @Test(arguments: Container.all) func keysComeFirst(container: Container) async throws {
        let pane = try await Pane("IdentityFile \"\(folder)/key\"\nIdentitiesOnly yes\n" + settings(port: container.port).replacingOccurrences(of: "  IdentityFile none\n", with: ""),
                                  known: known(container), saved: password)
        #expect(await pane.waitForLogin())
        #expect(pane.box.lookups == 0, "a key that works means the password stays in the Keychain")
    }

    /// The whole way: a new key, a password typed into the terminal, and a login that needs nothing else.
    @Test(arguments: Container.all, [false, true]) func setsUpAKey(container: Container, hasSavedPassword: Bool) async throws {
        let background = try Background(settings(port: container.port), known: known(container), saved: hasSavedPassword ? password : nil)
        let setup = KeySetup(paths: .override(background.folder)), target = background.target
        let choice = await HostKeyTool(paths: .override(background.folder)).keyChoice(for: Server(typed: target))
        #expect(choice.serverTakesPostQuantum != nil && choice.type != .ed25519, "\(choice)")
        func run(_ command: TerminalCommand) throws -> PTYProcess { try PTYProcess(command.executable, command.arguments, environment: command.environment, folder: command.folder) }
        #expect(try await run(setup.creation(named: "id_new", type: choice.type, asksForPassphrase: false)).exitStatus() == 0)
        let key = try #require(setup.key(named: "id_new")), log = background.folder + "/proof.log"
        func prove() async throws -> KeyProof {
            unlink(log)
            let status = try await run(setup.proof(of: key, on: target, log: log, keepsPassphrase: false)).exitStatus()
            return KeyProof(log: String(decoding: try SafeFile.read(log) ?? Data(), as: UTF8.self), status: status, key: key)
        }
        #expect(try await prove() == .refused)

        // With a saved password, the app's own connection is there already and nothing gets asked.
        let socket = hasSavedPassword ? try await background.pool.socket(for: target) : nil
        if !hasSavedPassword {
            // Whoever gives up at the password shouldn't find ssh-copy-id's scratch folder in ~/.ssh later.
            let scratch = background.folder + "/sshine-home/.ssh", stopped = try run(setup.installation(of: key, on: target, over: nil, path: nil))
            #expect(await stopped.waitFor("alice@127.0.0.1's password: "), "\(stopped.describe)")
            stopped.type(KeySetup.interrupt)
            #expect(await stopped.exitStatus() != nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: scratch) == [], "\(stopped.describe)")
        }
        let copy = try run(setup.installation(of: key, on: target, over: socket, path: nil))
        if !hasSavedPassword {
            #expect(await copy.waitFor("alice@127.0.0.1's password: "), "\(copy.describe)")
            copy.type(password + "\n")
        }
        #expect(await copy.exitStatus() == 0, "\(copy.describe)")
        #expect(!copy.output.contains(password))
        #expect(try await prove() == .works)

        // One line was added, below the one that was there. The other case adds its own key to the same file meanwhile.
        if hasSavedPassword {
            let keys = try await background.pool.run("cat ~/.ssh/authorized_keys\n", on: target)
            let old = try String(contentsOfFile: folder + "/key.pub", encoding: .utf8)
            let line = String(decoding: try SafeFile.read(key.path + ".pub") ?? Data(), as: UTF8.self)
            #expect(keys.hasPrefix(old) && keys.components(separatedBy: "\n" + line).count == 2 && keys.hasSuffix("\n"), "\(keys)")
            #expect(try await background.pool.run("stat -c %a ~/.ssh ~/.ssh/authorized_keys\n", on: target).split(separator: "\n").first == "700")
        }
        await background.pool.closeAll()
    }

    @Test(arguments: Container.all) func copiesFilesAndRespectsOwners(container: Container) async throws {
        let background = try Background(withKey(port: container.port), known: known(container)), pool = background.pool, target = background.target
        let session = try await pool.openFiles(on: target), home = try await session.home(), local = background.folder + "/up"
        #expect(home.text == "/home/alice")
        try FileManager.default.createDirectory(atPath: local + "/site", withIntermediateDirectories: true)
        let data = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try data.write(to: URL(fileURLWithPath: local + "/site/big")); try Data("e".utf8).write(to: URL(fileURLWithPath: local + "/site/e\u{301}"))
        #expect(try await session.run(session.planUpload([local + "/site"], to: home), conflicts: .skip, progress: .init()) == [])
        #expect(try await pool.run("cd site && ls && wc -c < big\n", on: target) == "big\n\u{E9}\n300000\n", "the accent is in one piece")
        // Files in /proc claim to be empty.
        let version = try #require(try await session.list(RemotePath("/proc")!).first { $0.name.text == "version" })
        #expect(version.attributes.size == 0 && version.owner == "root:root")
        #expect(try await session.run(session.planDownload([version], to: local), conflicts: .skip, progress: .init()) == [])
        #expect(try String(contentsOfFile: local + "/version", encoding: .utf8).hasPrefix("Linux version"))

        // root's file in alice's folder: she could swap it for one of her own, but then it wouldn't be root's any more.
        try Data("alice's".utf8).write(to: URL(fileURLWithPath: local + "/owned"))
        _ = try await ToolRunner.run("/usr/bin/env", ["docker", "exec", "sshine-test-\(container.system)", "sh", "-c", "echo root > /home/alice/owned"])
        let issues = try await session.run(session.planUpload([local + "/owned"], to: home), conflicts: .replace, progress: .init())
        #expect(issues.count == 1 && issues[0].reason.contains("belongs to someone else"), "\(issues)")
        #expect(try await pool.run("cat owned; rm -rf site; ls -A | grep sshine\n", on: target) == "root\n", "nothing is left behind")
        await pool.closeAll()
    }

    /// The jump host also takes this password, so only our checks keep it from being sent there.
    @Test func theJumpHostNeverGetsThePassword() async throws {
        let jump = Container.all[0], end = Container.all[1]
        let text = """
        Host box
          HostName \(end.system)
          User alice
          ProxyJump jump
        Host jump
          HostName 127.0.0.1
          Port \(jump.port)
          User alice
        Host *
          IdentityAgent none
          IdentityFile none
        """
        let pane = try await Pane(text, known: known(jump) + ["\(end.system) \(end.hostKey)"], saved: password)
        #expect(await pane.process.waitFor("alice@127.0.0.1's password: "))
        #expect(pane.box.lookups == 0)
        pane.process.type(password + "\n")
        #expect(await pane.waitForLogin(), "the server behind it does get its own password")
        #expect(pane.box.lookups == 1)
        pane.process.type("echo on $(hostname).\n")
        #expect(await pane.process.waitFor("on \(end.system)."))
    }

    @Test func aRefusedUsernameIsRecognised() async throws {
        let container = Container.all[0]
        let text = settings(port: container.port, "  NumberOfPasswordPrompts 1\n").replacingOccurrences(of: "User alice", with: "User mallory")
        let pane = try await Pane(text, known: known(container), saved: "x")
        #expect(await pane.process.exitStatus() == 255)
        let lines = pane.process.output.components(separatedBy: .newlines)
        #expect(PaneEnding(status: 255, loggedIn: false, lines: lines, user: "mallory", host: "127.0.0.1") == .loginRefused(user: "mallory"))
    }

    @Test func anUnknownHostKeyIsAlwaysAsked() async throws {
        let container = Container.all[0]
        let pane = try await Pane(settings(port: container.port), known: [], saved: password)
        #expect(await pane.process.waitFor("(yes/no/[fingerprint])? "))
        #expect(pane.box.lookups == 0)
        pane.process.type("no\n")
        #expect(await pane.process.exitStatus() == 255)
        let lines = pane.process.output.components(separatedBy: .newlines)
        #expect(PaneEnding(status: 255, loggedIn: false, lines: lines, user: "alice", host: "127.0.0.1") == .hostKeyNotAccepted)
    }

    // MARK: Background connections

    /// A folder with a config and known_hosts, and a pool that uses them.
    private final class Background {
        let folder: String
        let pool: ConnectionPool
        let askpass: AskpassServerBox
        let target: SSHTarget
        private let lookups = Locked(0)
        var passwordLookups: Int { lookups.value }

        init(_ settings: String, known: [String], saved: String? = nil, name: String = "box") throws {
            folder = NSTemporaryDirectory() + "bssh-bg-" + UUID().uuidString.prefix(8)
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let paths = SSHPaths.override(folder)
            let isolation = "\nHost *\n  UserKnownHostsFile \"\(paths.knownHosts)\"\n  GlobalKnownHostsFile /dev/null\n"
            try Data((settings + isolation).utf8).write(to: URL(fileURLWithPath: paths.config))
            try Data((known.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: paths.knownHosts))
            askpass = try makeAskpassServer()
            target = try SSHTarget(host: name)
            let sockets = try SocketFolder.prepare()
            let passwords: ConnectionPool.Passwords = { [lookups] _ in
                guard let saved else { return nil }
                return { lookups.value += 1; return saved }
            }
            pool = ConnectionPool(paths: paths, askpass: askpass.server, idleSeconds: 5,
                                  newSocket: { "\(sockets)/\(getpid())-b\(UUID().uuidString.prefix(6))" }, passwords: passwords)
        }
        deinit { try? FileManager.default.removeItem(atPath: folder) }
    }

    private func withKey(port: Int) -> String {
        "Host box\n  HostName 127.0.0.1\n  Port \(port)\n  User alice\n  IdentityAgent none\n  IdentityFile \"\(folder)/key\"\n  IdentitiesOnly yes\n"
    }

    @Test(arguments: Container.all) func loginCheckReadsTheSystem(container: Container) async throws {
        let background = try Background(withKey(port: container.port), known: known(container))
        let report = try await background.pool.check(background.target)
        #expect(report.isLinux && report.name.lowercased().contains(container.system) && !report.kernel.isEmpty)
        // The first two say it's a container. Rocky has no tool for it in this image, so it says the same.
        #expect(report.reboot.isUnknown && report.reboot.reason.contains("container"), "\(report.reboot)")
        #expect(try await background.pool.run("ls -d /var/tmp/dnf-* 2>/dev/null | wc -l\n", on: background.target).trimmingCharacters(in: .whitespacesAndNewlines) == "0",
                "nothing is left on the server")
        await background.pool.closeAll()
    }

    @Test(arguments: Container.all) func liveNumbersAddUpAndStop(container: Container) async throws {
        let background = try Background(withKey(port: container.port), known: known(container))
        let pool = background.pool, target = background.target
        var frames: [StatsFrame] = []
        for await update in pool.stats(for: target, every: 0.3) {
            if case .frame(let frame) = update { frames.append(frame) }
            if frames.count == 4 { break }
        }
        let last = try #require(frames.last)
        #expect(last.uptime > frames[0].uptime && !last.cores.isEmpty && (0...1).contains(last.cpu))
        #expect(last.memory.total > 1e8 && last.memory.used < last.memory.total && last.load.count == 3)
        #expect(last.disks.map(\.mount) == ["/"] && last.disks[0].space.total > 1e9)
        #expect(frames.contains { $0.download > 0 }, "the samples themselves are traffic")
        // The loop ends with the stream. Every shell of one connection has the same parent on the server.
        let shells = "n=0; for f in /proc/[0-9]*/stat; do read -r id name state parent rest <$f && [ \"$parent\" = \"$PPID\" ] && n=$((n+1)); done 2>/dev/null; echo $n\n"
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await pool.run(shells, on: target) == "1\n", "only the shell that's counting")
        await pool.closeAll()
    }

    @Test(arguments: Container.all, [false, true]) func savedPasswordWorksInTheBackground(container: Container, pam: Bool) async throws {
        let background = try Background(settings(port: pam ? container.pamPort : container.port), known: known(container), saved: password)
        #expect(try await background.pool.run("id -un\n", on: background.target) == "alice\n")
        #expect(background.passwordLookups == 1)
        await background.pool.closeAll()
    }

    @Test(arguments: Container.all, [false, true]) func wrongPasswordIsTriedOnceInTheBackground(container: Container, pam: Bool) async throws {
        let background = try Background(settings(port: pam ? container.pamPort : container.port), known: known(container), saved: "not-it")
        for _ in 0..<3 {
            await #expect(throws: LoginProblem.refused(login: "alice@127.0.0.1")) { try await background.pool.run("true\n", on: background.target) }
        }
        #expect(background.passwordLookups == 1)
    }

    @Test func loginCheckReachesBehindAJumpHost() async throws {
        let jump = Container.all[0], end = Container.all[1]
        func text(_ host: String, port: Int = 22) -> String {
            """
            Host box
              HostName \(host)
              Port \(port)
              ProxyJump jump
            Host jump
              HostName 127.0.0.1
              Port \(jump.port)
            Host *
              User alice
              IdentityAgent none
              IdentityFile "\(folder)/key"
              IdentitiesOnly yes
            """
        }
        let background = try Background(text(end.system), known: known(jump) + ["\(end.system) \(end.hostKey)"])
        #expect(try await background.pool.check(background.target).name.contains("Ubuntu"))
        await background.pool.closeAll()
        // Nothing listens there, and the jump host says so.
        let nobody = try Background(text("127.0.0.1", port: 9), known: known(jump))
        do { _ = try await nobody.pool.check(nobody.target); Issue.record("it can't have worked") } catch let problem as LoginProblem {
            #expect(problem.saysOffline, "\(problem)")
        }
    }

    /// Closing the background connection must not touch a terminal, and the other way round.
    @Test func terminalsAndTheBackgroundAreIndependent() async throws {
        let container = Container.all[0]
        let pane = try await Pane(withKey(port: container.port), known: known(container), saved: nil)
        let background = try Background(withKey(port: container.port), known: known(container))
        #expect(await pane.waitForLogin())
        _ = try await background.pool.run("true\n", on: background.target)
        await background.pool.closeAll()
        pane.process.type("echo still-$((40+2))\n")
        #expect(await pane.process.waitFor("still-42"))
        _ = try await background.pool.run("true\n", on: background.target)
        pane.process.type("exit\n")
        #expect(await pane.process.exitStatus() == 0)
        #expect(try await background.pool.run("echo fine\n", on: background.target) == "fine\n")
        await background.pool.closeAll()
    }
}
