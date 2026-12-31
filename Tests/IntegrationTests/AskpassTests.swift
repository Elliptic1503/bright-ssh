import Foundation
import Testing
@testable import SSHineCore

/// Counts how often a password was looked up.
final class AskpassServerBox: @unchecked Sendable {
    let server: AskpassServer
    private let lock = NSLock()
    private var count = 0
    var lookups: Int { lock.withLock { count } }

    init(helper: String) throws {
        server = try AskpassServer(socketPath: SocketFolder.prepare() + "/\(getpid())-test-\(UUID().uuidString.prefix(6))", helper: helper)
    }
    func expect(user: String, host: String, password: String, from pid: pid_t) {
        server.expect(.init(user: user, promptHost: host) { [self] in lock.withLock { count += 1 }; return password }, from: pid)
    }
}

/// A shell plays the part of ssh here: what matters is who started the helper and what it was asked.
/// It reads the answer through a pipe, because $(…) would put another process in between.
@Suite struct AskpassTests {
    private static let prompt = "alice@web.example.org's password: "

    /// Waits for Enter first, so the test can register the process id.
    private func run(_ script: String, _ prompt: String = prompt, box: AskpassServerBox, register: Bool = true) throws -> PTYProcess {
        let process = try PTYProcess("/bin/sh", ["-c", "read go; " + script, "sh", box.server.helper, prompt], environment: box.server.environment)
        if register { box.expect(user: "alice", host: "web.example.org", password: "s3cret pä$$", from: process.pid) }
        process.type("\n")
        return process
    }

    @Test func answersTheRightQuestionOnce() async throws {
        let box = try makeAskpassServer()
        let process = try run(#""$1" "$2" | (read -r a; echo "got[$a]"); "$1" "$2" | (read -r b; echo "then[$b]"); echo done"#, box: box)
        #expect(await process.waitFor("got[s3cret pä$$]"))
        // The second time means the first was wrong, so it asks in the pane, without showing what's typed.
        #expect(await process.waitFor(Self.prompt))
        process.type("typed\n")
        #expect(await process.waitFor("then[typed]"))
        #expect(await process.waitFor("done"))
        #expect(!process.output.contains("typed\r\n"), "a typed password must not appear")
        #expect(box.lookups == 1)
    }

    /// ssh runs a second ssh for a jump host, so the helper's parent isn't the process the app launched.
    @Test func neverAnswersAChildOfSsh() async throws {
        let box = try makeAskpassServer()
        let process = try run(#"/bin/sh -c '"$1" "$2" | (read -r a; echo "got[$a]"); true' sh "$1" "$2"; true"#, box: box)
        #expect(await process.waitFor(Self.prompt))
        process.type("mine\n")
        #expect(await process.waitFor("got[mine]"))
        #expect(box.lookups == 0)
    }

    @Test(arguments: [
        "The authenticity of host 'web.example.org (192.0.2.1)' can't be established.\nAre you sure you want to continue connecting (yes/no/[fingerprint])? ",
        "bob@web.example.org's password: ", "alice@jump.example.org's password: ", "Enter passphrase for key '/k': ",
    ])
    func asksInThePaneForAnythingElse(question: String) async throws {
        let box = try makeAskpassServer()
        let process = try run(#""$1" "$2" | (read -r a; echo "got[$a]")"#, question, box: box)
        #expect(await process.waitFor(String(question.suffix(20))))
        process.type("no\n")
        #expect(await process.waitFor("got[no]"))
        #expect(process.output.contains("no\r\ngot") == question.hasPrefix("The authenticity"), "only the host key answer is shown")
        #expect(box.lookups == 0)
    }

    @Test func ignoresUnknownProcessesAndOtherPrograms() async throws {
        let box = try makeAskpassServer()
        let stranger = try run(#""$1" "$2" | (read -r a; echo "got[$a]")"#, box: box, register: false)
        #expect(await stranger.waitFor(Self.prompt))
        stranger.stop()

        // The same program under another path isn't the helper inside the app.
        let copy = NSTemporaryDirectory() + "askpass-copy-\(UUID().uuidString.prefix(6))"
        try FileManager.default.copyItem(atPath: askpassHelper, toPath: copy)
        defer { try? FileManager.default.removeItem(atPath: copy) }
        let impostor = try PTYProcess("/bin/sh", ["-c", #"read go; "$1" "$2" | (read -r a; echo "got[$a]")"#, "sh", copy, Self.prompt], environment: box.server.environment)
        box.expect(user: "alice", host: "web.example.org", password: "x", from: impostor.pid)
        impostor.type("\n")
        #expect(await impostor.waitFor(Self.prompt))
        impostor.stop()
        #expect(box.lookups == 0)
    }

    @Test func asksInThePaneIfTheAppIsGone() async throws {
        let process = try PTYProcess("/bin/sh", ["-c", #""$1" "$2" | (read -r a; echo "got[$a]")"#, "sh", askpassHelper, Self.prompt],
                                     environment: ["SSHINE_ASKPASS_SOCKET": "/nonexistent/socket"])
        #expect(await process.waitFor(Self.prompt))
        process.type("x\n")
        #expect(await process.waitFor("got[x]"))
    }

    @Test func controlCStopsWithoutAnAnswer() async throws {
        let box = try makeAskpassServer()
        let process = try run(#"trap 'echo stopped; stty -a | grep -o -- "-*echo " | head -1; exit 3' INT; "$1" "Other: "; echo "status $?""#, box: box)
        #expect(await process.waitFor("Other: "))
        process.type("\u{3}")
        #expect(await process.waitFor("stopped"))
        #expect(await process.waitFor("echo "))
        #expect(!process.output.contains("-echo "), "the terminal shows typing again afterwards")
    }
}

@Suite struct LoginShellTests {
    @Test func readsTheRealLoginShell() async {
        let start = Date.now
        let environment = await LoginShell.environment()
        #expect(environment["PATH"]?.contains("/usr/bin") == true)
        #expect(environment["LANG"] != nil || environment["LC_ALL"] != nil)
        #expect(start.timeIntervalSinceNow > -12)
    }

    @Test func aBackgroundProgramDoesNotHoldItUp() async throws {
        // Being held up would take all 20 seconds. Anything well below that is only a slow machine.
        var start = Date.now
        let result = try await ToolRunner.run("/bin/sh", ["-c", "sleep 20 & echo ready"], timeout: 15)
        #expect(result.output == "ready\n" && start.timeIntervalSinceNow > -15)
        start = .now
        let stubborn = try await ToolRunner.run("/bin/sh", ["-c", "trap '' TERM; while :; do sleep 0.1; done"], timeout: 0.3)
        #expect(stubborn.timedOut && start.timeIntervalSinceNow > -15)
    }
}
