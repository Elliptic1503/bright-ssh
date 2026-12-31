import Foundation
import Testing
@testable import SSHineCore

private func endpoint(_ index: Int) -> Endpoint { Endpoint(host: "host\(index).example", port: 22) }

@Suite struct ScheduleTests {
    let start = Date(timeIntervalSince1970: 1_000_000)

    @Test func neverRunsMoreThanTheLimit() {
        var schedule = CheckSchedule(interval: 300)
        schedule.sync(Set((0..<50).map(endpoint)), now: start) { 0 }
        let first = schedule.start(now: start)
        #expect(first.count == 8)
        #expect(schedule.start(now: start).isEmpty)
        #expect(schedule.nextWake() == nil)
        schedule.finish(first[0], outcome: .refused, now: start) { 0.5 }
        #expect(schedule.start(now: start).count == 1)
    }

    @Test func jitterStaysWithinFifteenPerCent() {
        for (random, expected) in [(0.0, 255.0), (0.5, 300.0), (1.0, 345.0)] {
            var schedule = CheckSchedule(interval: 300)
            schedule.sync([endpoint(1)], now: start) { 0 }
            _ = schedule.start(now: start)
            schedule.finish(endpoint(1), outcome: .connected(milliseconds: 1), now: start) { random }
            #expect(abs(schedule.due[endpoint(1)]!.timeIntervalSince(start) - expected) < 0.001)
        }
    }

    /// fail2ban's strict modes ban after 5 contacts in 10 minutes by default.
    @Test func defaultIntervalStaysBelowFail2banLimit() {
        var schedule = CheckSchedule(interval: 300), now = start, contacts: [Date] = []
        schedule.sync([endpoint(1)], now: now) { 0 }
        for _ in 0..<50 {
            now = schedule.nextWake()!
            _ = schedule.start(now: now)
            contacts.append(now)
            schedule.finish(endpoint(1), outcome: .connected(milliseconds: 1), now: now) { 0 }
        }
        for contact in contacts {
            #expect(contacts.count { $0 >= contact && $0 < contact.addingTimeInterval(600) } < 5)
        }
    }

    @Test func removedServersAreForgotten() {
        var schedule = CheckSchedule(interval: 300)
        schedule.sync([endpoint(1), endpoint(2)], now: start) { 0 }
        _ = schedule.start(now: start)
        schedule.sync([endpoint(2)], now: start) { 0 }
        schedule.finish(endpoint(1), outcome: .refused, now: start) { 0 }
        #expect(Set(schedule.due.keys) == [endpoint(2)])
    }
}

private actor FakeProber: TCPProbing {
    var outcomes: [ProbeOutcome]
    private(set) var count = 0
    init(_ outcomes: [ProbeOutcome]) { self.outcomes = outcomes }
    func probe(_ endpoint: Endpoint, timeout: TimeInterval) async -> ProbeOutcome {
        count += 1
        return outcomes.count > 1 ? outcomes.removeFirst() : outcomes[0]
    }
}

@Suite struct MonitorTests {
    private func waitFor(
        _ monitor: OnlineMonitor, _ endpoints: [Endpoint], _ condition: @escaping @Sendable (CheckReport) -> Bool
    ) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await reports in monitor.updates where endpoints.allSatisfy({ reports[$0].map(condition) ?? false }) { return true }
                return false
            }
            group.addTask { try? await Task.sleep(for: .seconds(8)); return false }
            defer { group.cancelAll() }
            return await group.next()!
        }
    }

    @Test func oneFailureIsConfirmedBeforeGoingOffline() async {
        let prober = FakeProber([.connected(milliseconds: 5), .timedOut, .connected(milliseconds: 6)])
        let monitor = OnlineMonitor(prober: prober, interval: 300, confirmDelay: 0.05, manualReuse: 0)
        await monitor.setEndpoints([endpoint(1)])
        #expect(await waitFor(monitor, [endpoint(1)]) { $0.outcome == .connected(milliseconds: 5) && !$0.isChecking })
        await monitor.checkNow([endpoint(1)])
        #expect(await waitFor(monitor, [endpoint(1)]) { $0.outcome == .connected(milliseconds: 6) })
        #expect(await prober.count == 3)
    }

    @Test func losingTheNetworkMarksNothingOffline() async {
        let prober = FakeProber([.connected(milliseconds: 5), .timedOut])
        let monitor = OnlineMonitor(prober: prober, interval: 300, confirmDelay: 0.05)
        await monitor.setEndpoints([endpoint(1)])
        _ = await waitFor(monitor, [endpoint(1)]) { $0.outcome == .connected(milliseconds: 5) }
        await monitor.setNetworkAvailable(false)
        #expect(await waitFor(monitor, [endpoint(1)]) { $0.outcome == .macOffline })
        await monitor.checkNow([endpoint(1)])
        try? await Task.sleep(for: .milliseconds(200))
        #expect(await prober.count == 1, "nothing is contacted while the Mac is offline")
    }

    @Test func aMacThatStartsWithoutANetworkSaysSo() async {
        let prober = FakeProber([.connected(milliseconds: 5)])
        let monitor = OnlineMonitor(prober: prober, interval: 300)
        await monitor.setNetworkAvailable(false)
        await monitor.setEndpoints([endpoint(1)])
        #expect(await waitFor(monitor, [endpoint(1)]) { $0.outcome == .macOffline })
        #expect(await prober.count == 0)
    }

    /// Five names for one server must not add up to five contacts.
    @Test func namesForOneMachineShareOneCheck() async {
        let prober = FakeProber([.connected(milliseconds: 5)])
        let monitor = OnlineMonitor(prober: prober, interval: 300, addressOf: { _ in "192.0.2.1" })
        await monitor.setEndpoints(Set((0..<5).map(endpoint)))
        #expect(await waitFor(monitor, (0..<5).map(endpoint)) { $0.outcome == .connected(milliseconds: 5) })
        #expect(await prober.count == 1)
    }

    @Test func differentPortsAreCheckedSeparately() async {
        let prober = FakeProber([.connected(milliseconds: 5)])
        let shared = SharedProber(prober: prober, addressOf: { _ in "192.0.2.1" })
        for port in [22, 2222] { _ = await shared.probe(Endpoint(host: "a", port: port), timeout: 1, reuse: 100) }
        #expect(await prober.count == 2)
        _ = await shared.probe(Endpoint(host: "b", port: 22), timeout: 1, reuse: 0)
        #expect(await prober.count == 3, "a forced check is never answered from memory")
    }

    /// A server that an open terminal is hearing from doesn't need another connection.
    @Test func anOpenTerminalReplacesTheCheck() async {
        let prober = FakeProber([.connected(milliseconds: 5)]), contacts = ContactLog()
        contacts.note(endpoint(1))
        let monitor = OnlineMonitor(prober: prober, interval: 300, contacts: contacts, addressOf: { $0 })
        await monitor.setEndpoints([endpoint(1)])
        #expect(await waitFor(monitor, [endpoint(1)]) { $0.outcome == .inUse })
        #expect(await prober.count == 0)
        // Asking for a check, or losing the connection, brings back the real one.
        await monitor.checkNow([endpoint(1)])
        #expect(await waitFor(monitor, [endpoint(1)]) { $0.outcome == .connected(milliseconds: 5) })
        #expect(await prober.count == 1)
    }

    @Test func sleepingStopsChecks() async {
        let prober = FakeProber([.connected(milliseconds: 5)])
        let monitor = OnlineMonitor(prober: prober, interval: 300)
        await monitor.setAsleep(true)
        await monitor.setEndpoints([endpoint(1)])
        try? await Task.sleep(for: .milliseconds(1800))
        #expect(await prober.count == 0)
    }
}

@Suite struct StatusTextTests {
    private func server(_ output: String) throws -> Server {
        Server(id: "web", name: "web", otherNames: [], target: try SSHTarget(host: "web"),
               resolved: ResolvedHost(output: output), origin: .added, keys: [])
    }

    @Test func mapsOutcomes() throws {
        let web = try server("hostname web\nport 22")
        let expected: [(ProbeOutcome, ServerState)] = [
            (.connected(milliseconds: 4), .online), (.refused, .offline), (.timedOut, .offline), (.unreachable("no route"), .offline),
            (.nameNotFound, .unknown), (.localNetworkBlocked, .unknown), (.macOffline, .unknown),
        ]
        for (outcome, state) in expected {
            let status = ServerStatus(server: web, report: CheckReport(outcome: outcome, checkedAt: .now))
            #expect(status.state == state)
            #expect(status.checkedAt != nil)
        }
        #expect(ServerStatus(server: web, report: nil).state == .unknown)
    }

    @Test(arguments: ["proxyjump bastion", "proxycommand nc %h %p"])
    func indirectServersAreUnknown(option: String) throws {
        let status = ServerStatus(server: try server("hostname web\nport 22\n\(option)"),
                                  report: CheckReport(outcome: .connected(milliseconds: 1), checkedAt: .now))
        #expect(status.state == .unknown)
    }
}

@Suite struct HostKeyComparisonTests {
    private func stored(_ lines: String) -> [KnownHostEntry] { KnownHostsParser.parse(lines, file: "f") }
    let offered = ServerKey(type: "ssh-ed25519", key: fakeKey("new"))

    @Test func recognisesEachCase() {
        #expect(HostKeyComparison.compare(stored: stored("web ssh-ed25519 \(fakeKey("new"))"), offered: offered) == .matches(offered))
        let old = ServerKey(type: "ssh-ed25519", key: fakeKey("old"))
        #expect(HostKeyComparison.compare(stored: stored("web ssh-ed25519 \(old.key)"), offered: offered) == .changed(old: [old], new: offered))
        let rsa = ServerKey(type: "ssh-rsa", key: fakeKey("rsa"))
        #expect(HostKeyComparison.compare(stored: stored("web ssh-rsa \(rsa.key)"), offered: offered) == .differentType(known: [rsa], new: offered))
        #expect(HostKeyComparison.compare(stored: [], offered: offered) == .unknownServer(new: offered))
        #expect(HostKeyComparison.compare(stored: stored("@cert-authority web ssh-ed25519 \(fakeKey("ca"))"), offered: offered)
            == .certificateAuthority(new: offered))
    }

    @Test func revokedBeatsEverything() {
        let lines = "web ssh-ed25519 \(fakeKey("new"))\n@revoked web ssh-ed25519 \(fakeKey("new"))"
        #expect(HostKeyComparison.compare(stored: stored(lines), offered: offered) == .revoked(offered))
    }
}
