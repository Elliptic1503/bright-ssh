import Foundation
import Testing
@testable import SSHineCore

@Suite struct LoginProblemTests {
    @Test(arguments: [
        ("alice@web.example.org: Permission denied (publickey).", LoginProblem.refused(login: "alice@web.example.org")),
        ("bob@jump.example.org: Permission denied (publickey).\nConnection closed by UNKNOWN port 65535", .refused(login: "bob@jump.example.org")),
        ("Received disconnect from 192.0.2.1 port 22:2: Too many authentication failures\nDisconnected from 192.0.2.1", .tooManyKeys),
        ("@@@\n@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\nHost key verification failed.", .hostKeyChanged),
        ("No ED25519 host key is known for web.example.org and you have requested strict checking.\nHost key verification failed.", .hostKeyUnknown),
    ]) func stopsWhenAPersonIsNeeded(errors: String, expected: LoginProblem) {
        #expect(LoginProblem(errors: errors) == expected)
        #expect(expected.needsUser)
    }

    @Test func triesAgainAfterNetworkTrouble() {
        for text in ["ssh: connect to host 192.0.2.1 port 22: Connection refused", "kex_exchange_identification: Connection closed by remote host", ""] {
            #expect(!LoginProblem(errors: text).needsUser)
        }
        #expect(LoginProblem(errors: "", timedOut: true) == .failed("The server didn't answer in time."))
    }

    @Test func aLostConnectionIsntAFailedLogin() {
        #expect(LoginProblem.lost.explanation == "The connection was lost." && !LoginProblem.lost.needsUser)
        #expect(LoginProblem.failed("No route to host").explanation == "Couldn't log in: No route to host.")
        #expect(LoginProblem.failed("Connection timed out.").explanation == "Couldn't log in: Connection timed out.")
    }

    @Test func tellsAJumpHostFromTheServerBehindIt() {
        let behind = LoginProblem(errors: "channel 0: open failed: connect failed: No route to host\nstdio forwarding failed\nConnection closed by UNKNOWN port 65535")
        #expect(behind.saysOffline)
        #expect(!LoginProblem(errors: "ssh: connect to host 192.0.2.1 port 22: Connection refused\nConnection closed by UNKNOWN port 65535").saysOffline)
        #expect(!LoginProblem(errors: "channel 0: open failed: administratively prohibited: open failed\nstdio forwarding failed").saysOffline)
    }
}

private actor FakeChecker: LoginChecking {
    var answers: [Result<SystemReport, LoginProblem>]
    private(set) var count = 0
    private(set) var most = 0
    private var now = 0
    let delay: Duration
    init(_ answers: [Result<SystemReport, LoginProblem>], delay: Duration = .zero) { self.answers = answers; self.delay = delay }
    func check(_ target: SSHTarget) async throws -> SystemReport {
        count += 1; now += 1; most = max(most, now)
        defer { now -= 1 }
        try? await Task.sleep(for: delay)
        return try (answers.count > 1 ? answers.removeFirst() : answers[0]).get()
    }
}

private let fine = SystemReport(system: "Linux", name: "Debian", kernel: "6.12", machine: "x86_64", reboot: .notNeeded("Fine."))
private func target(_ name: String) throws -> SSHTarget { try SSHTarget(host: name) }

@Suite struct LoginMonitorTests {
    /// The rule that keeps this Mac from being banned.
    @Test func oneRefusalIsTheLast() async throws {
        let checker = FakeChecker([.failure(.refused(login: "alice@web"))]), web = try target("web")
        let monitor = LoginMonitor(checker: checker, interval: 0.05)
        await monitor.setTargets([web])
        await monitor.checkSoon([web])
        try await Task.sleep(for: .milliseconds(200))
        for _ in 0..<5 { await monitor.checkSoon([web]); try await Task.sleep(for: .milliseconds(30)) }
        await monitor.setNetworkAvailable(false); await monitor.setNetworkAvailable(true)
        await monitor.setAsleep(true); await monitor.setAsleep(false)
        await monitor.checkSoon([web])
        try await Task.sleep(for: .milliseconds(200))
        #expect(await checker.count == 1)
    }

    @Test func aRefusalIsRememberedAfterARestart() async throws {
        let checker = FakeChecker([.success(fine)]), web = try target("web")
        let monitor = LoginMonitor(checker: checker, interval: 0.05, stopped: [web: .refused(login: "alice@web")])
        await monitor.setTargets([web])
        await monitor.checkSoon([web])
        try await Task.sleep(for: .milliseconds(200))
        #expect(await checker.count == 0)
        #expect(await monitor.checkNow(web).system == fine, "until someone tries again")
    }

    @Test func runsAFewAtATimeAndSharesAnswers() async throws {
        let checker = FakeChecker([.success(fine)], delay: .milliseconds(100))
        let monitor = LoginMonitor(checker: checker, interval: 100)
        let targets = Set(try (0..<9).map { try target("host\($0)") })
        await monitor.setTargets(targets)
        await monitor.checkSoon(targets)
        async let again = monitor.checkNow(target("host0"))
        #expect(try await again.system == fine)
        try await Task.sleep(for: .milliseconds(600))
        let count = await checker.count, most = await checker.most
        #expect(count >= 9 && count <= 10 && most <= 4, "three on the timer, and one that was asked for")
    }

    @Test func waitsWhileTheMacSleepsOrIsOffline() async throws {
        let checker = FakeChecker([.success(fine)]), web = try target("web")
        let monitor = LoginMonitor(checker: checker, interval: 0.05)
        await monitor.setNetworkAvailable(false)
        await monitor.setTargets([web])
        await monitor.checkSoon([web])
        try await Task.sleep(for: .milliseconds(200))
        #expect(await checker.count == 0)
    }
}

@Suite struct LoginStatusTests {
    private func server(jump: Bool = false) throws -> Server {
        let resolved = ResolvedHost(output: "hostname web.example.org\nport 22\nuser alice\n" + (jump ? "proxyjump gate\n" : ""))
        return Server(id: "web", name: "web", otherNames: [], target: try SSHTarget(host: "web"), resolved: resolved, origin: .knownHosts, keys: [])
    }
    private let early = Date(timeIntervalSince1970: 1000), late = Date(timeIntervalSince1970: 2000)
    private func system(_ reboot: RebootNeed) -> SystemReport { SystemReport(system: "Linux", name: "Debian", kernel: "6.12", machine: "", reboot: reboot) }

    @Test func rebootNeededShowsItsReason() throws {
        let status = try ServerStatus(server: server(), report: CheckReport(outcome: .connected(milliseconds: 3), checkedAt: late),
                                      login: LoginReport(system: system(.needed("Because.")), loggedInAt: early))
        #expect(status.state == .rebootNeeded && status.evidence == "Because." && status.checkedAt == early)
        #expect(status.also?.text == "Port 22 answered in 3 ms." && status.also?.date == late)
    }

    @Test func anOfflineServerIsOfflineEvenIfItNeededAReboot() throws {
        let login = LoginReport(system: system(.needed("Because.")), loggedInAt: early)
        #expect(try ServerStatus(server: server(), report: CheckReport(outcome: .timedOut, checkedAt: late), login: login).state == .offline)
        #expect(try ServerStatus(server: server(), report: CheckReport(outcome: .timedOut, checkedAt: Date(timeIntervalSince1970: 1)), login: login).state == .rebootNeeded)
    }

    @Test func loginChecksReachBehindAJumpHost() throws {
        #expect(try ServerStatus(server: server(jump: true), report: nil).state == .unknown)
        let good = LoginReport(system: system(.unknown("A container.")), loggedInAt: early, attemptedAt: early)
        let status = try ServerStatus(server: server(jump: true), report: nil, login: good)
        #expect(status.state == .online && status.also?.text == "Can't tell if it needs a reboot. A container.")
        var bad = good
        bad.problem = .failed("ssh: connect to host gate port 22: Connection refused"); bad.attemptedAt = late
        #expect(try ServerStatus(server: server(jump: true), report: nil, login: bad).state == .unknown, "the jump host is down, which says nothing about the server")
        bad.problem = .failed("channel 0: open failed: connect failed: No route to host")
        #expect(try ServerStatus(server: server(jump: true), report: nil, login: bad).state == .offline)
    }

    @Test func aRefusedLoginDoesntHideThatItsOnline() throws {
        let status = try ServerStatus(server: server(), report: CheckReport(outcome: .connected(milliseconds: 3), checkedAt: late),
                                      login: LoginReport(problem: .refused(login: "alice@web.example.org"), attemptedAt: late))
        #expect(status.state == .online && status.also?.text.contains("alice@web.example.org") == true)
    }
}
