import Foundation

public struct LoginReport: Hashable, Sendable {
    /// From the last login that worked.
    public var system: SystemReport?
    public var loggedInAt: Date?
    /// Set if the last attempt failed.
    public var problem: LoginProblem?
    public var attemptedAt: Date?
    public var isChecking = false
    public init(system: SystemReport? = nil, loggedInAt: Date? = nil, problem: LoginProblem? = nil, attemptedAt: Date? = nil, isChecking: Bool = false) {
        self.system = system; self.loggedInAt = loggedInAt; self.problem = problem; self.attemptedAt = attemptedAt; self.isChecking = isChecking
    }
}

/// Where login checks get their answers, so the timing can be tested without servers.
public protocol LoginChecking: Sendable {
    func check(_ target: SSHTarget) async throws -> SystemReport
}

extension ConnectionPool: LoginChecking {
    public func check(_ target: SSHTarget) async throws -> SystemReport {
        guard let report = RebootCheck.read(try await run(RebootCheck.script, on: target)) else {
            throw LoginProblem.failed("The login worked, but the account can't run commands there.")
        }
        return report
    }
}

/// Logs in to the servers someone has turned login checks on for, now and then.
///
/// A server that refuses the login is left alone from then on, because fail2ban and sshd's own
/// penalties ban whoever keeps trying. One that can't be reached is tried less and less often.
public actor LoginMonitor {
    private let checker: any LoginChecking
    private var schedule: Schedule<SSHTarget>
    private var reports: [SSHTarget: LoginReport]
    private var failures: [SSHTarget: Int] = [:]
    /// Everyone asking about one server at the same moment gets the same answer.
    private var running: [SSHTarget: Task<LoginReport, Never>] = [:]
    private var asleep = false
    private var networkAvailable = true
    private var generation = 0
    private var timer: Task<Void, Never>?
    private let continuation: AsyncStream<[SSHTarget: LoginReport]>.Continuation
    public nonisolated let updates: AsyncStream<[SSHTarget: LoginReport]>
    /// However often a server fails, it's tried again within this time.
    static let longestWait: TimeInterval = 3600

    public init(checker: any LoginChecking, interval: TimeInterval, stopped: [SSHTarget: LoginProblem] = [:]) {
        self.checker = checker
        schedule = Schedule(interval: interval, limit: 3)
        reports = stopped.mapValues { LoginReport(problem: $0) }
        (updates, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    public func setTargets(_ targets: Set<SSHTarget>) {
        // Spread out more than online checks, because a login is more work for everyone.
        schedule.sync(targets, now: .now, spread: 10) { .random(in: 0...1) }
        publish()
        tick()
    }

    public func setInterval(_ interval: TimeInterval) {
        guard interval != schedule.interval else { return }
        schedule.interval = interval
        for (target, report) in reports {
            guard let attemptedAt = report.attemptedAt else { continue }
            schedule.checkSoon([target], now: max(attemptedAt.addingTimeInterval(interval), .now), spread: 10) { .random(in: 0...1) }
        }
        tick()
    }

    /// Does nothing for servers without login checks, or ones that refused us.
    public func checkSoon(_ targets: Set<SSHTarget>) {
        schedule.checkSoon(targets, now: .now)
        tick()
    }

    /// Checks a server whether or not it's on the list. Used when a dashboard opens, and by Try Again.
    @discardableResult public func checkNow(_ target: SSHTarget) async -> LoginReport { await check(target) }

    /// Drops what was learned about a server that's no longer watched, so nothing stale is shown.
    public func forget(_ target: SSHTarget) {
        guard schedule.due[target] == nil, reports[target]?.problem?.needsUser != true else { return }
        reports[target] = nil
        publish()
    }

    public func setAsleep(_ value: Bool) {
        guard asleep != value else { return }
        asleep = value
        generation += 1
        if !value { recheckStale(after: 15) }
        tick()
    }

    public func setNetworkAvailable(_ value: Bool) {
        guard networkAvailable != value else { return }
        networkAvailable = value
        generation += 1
        failures = [:]
        if value { recheckStale(after: 5) }
        tick()
    }

    private func recheckStale(after delay: TimeInterval) {
        let recent = Date.now.addingTimeInterval(-schedule.interval)
        schedule.checkSoon(schedule.due.keys.filter { (reports[$0]?.loggedInAt ?? .distantPast) < recent }, now: .now.addingTimeInterval(delay), spread: 15) { .random(in: 0...1) }
    }

    private func tick() {
        timer?.cancel()
        timer = nil
        guard !asleep, networkAvailable else { return }
        for target in schedule.start(now: .now) {
            if reports[target]?.problem?.needsUser == true {
                schedule.finish(target, wait: Self.longestWait, now: .now) { 0.5 }
            } else {
                Task { await check(target) }
            }
        }
        guard let wake = schedule.nextWake() else { return }
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0.05, wake.timeIntervalSinceNow)), tolerance: .seconds(5))
            guard !Task.isCancelled else { return }
            await self?.tick()
        }
    }

    private func check(_ target: SSHTarget) async -> LoginReport {
        if let task = running[target] { return await task.value }
        let task = Task { await perform(target) }
        running[target] = task
        defer { running[target] = nil }
        return await task.value
    }

    private func perform(_ target: SSHTarget) async -> LoginReport {
        let started = generation
        reports[target, default: LoginReport()].isChecking = true
        publish()
        var report = reports[target] ?? LoginReport()
        report.isChecking = false
        do {
            report.system = try await checker.check(target)
            report.loggedInAt = .now
            report.problem = nil
        } catch {
            report.problem = error as? LoginProblem ?? .failed(error.localizedDescription)
        }
        report.attemptedAt = .now

        var wait = schedule.interval
        if started == generation || report.problem == nil || report.problem?.needsUser == true {
            failures[target] = report.problem == nil ? nil : (failures[target] ?? 0) + 1
            if let count = failures[target] { wait = min(max(wait, Self.longestWait), wait * pow(2, Double(min(count - 1, 6)))) }
            reports[target] = report
        } else {
            // The Mac slept or changed networks meanwhile, so a failure says nothing about the server.
            reports[target]?.isChecking = false
            wait = 15
        }
        schedule.finish(target, wait: wait, now: .now) { .random(in: 0...1) }
        publish()
        tick()
        return report
    }

    private func publish() { continuation.yield(reports) }
}
