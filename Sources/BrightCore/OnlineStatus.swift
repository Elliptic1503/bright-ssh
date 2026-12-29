import Foundation
import Network

public enum ProbeOutcome: Hashable, Sendable {
    case connected(milliseconds: Int)
    case refused
    case timedOut
    case unreachable(String)
    case nameNotFound
    /// macOS is blocking this app from the local network.
    case localNetworkBlocked
    case macOffline

    var saysOffline: Bool {
        switch self {
        case .refused, .timedOut, .unreachable: true
        case .connected, .nameNotFound, .localNetworkBlocked, .macOffline: false
        }
    }
}

public enum ServerState: String, Sendable, CaseIterable {
    case online, offline, rebootNeeded, unknown
}

public struct ServerStatus: Hashable, Sendable {
    public var state: ServerState
    public var evidence: String
    public var checkedAt: Date?

    public init(state: ServerState, evidence: String, checkedAt: Date? = nil) {
        self.state = state
        self.evidence = evidence
        self.checkedAt = checkedAt
    }

    public init(server: Server, report: CheckReport?) {
        guard let resolved = server.resolved else {
            self.init(state: .unknown, evidence: server.problem ?? "Reading the ssh settings.")
            return
        }
        if let route = resolved.indirectRoute {
            self.init(state: .unknown, evidence: "Reached through \(route), so a direct check would prove nothing.")
            return
        }
        let endpoint = resolved.endpoint
        guard let report, let outcome = report.outcome else {
            self.init(state: .unknown, evidence: "Not checked yet.")
            return
        }
        let (state, evidence): (ServerState, String) = switch outcome {
        case .connected(let ms): (.online, "Port \(endpoint.port) answered in \(ms) ms.")
        case .refused: (.offline, "The machine refused the connection on port \(endpoint.port).")
        case .timedOut: (.offline, "No answer from \(endpoint) in time.")
        case .unreachable(let reason): (.offline, "Can't reach \(endpoint): \(reason).")
        case .nameNotFound: (.unknown, "The name \(endpoint.host) can't be found in DNS.")
        case .localNetworkBlocked:
            (.unknown, "macOS is blocking Bright SSH from your local network. Allow it in System Settings > Privacy & Security > Local Network.")
        case .macOffline: (.unknown, "This Mac has no network connection.")
        }
        self.init(state: state, evidence: evidence, checkedAt: report.checkedAt)
    }
}

public struct CheckReport: Hashable, Sendable {
    public var outcome: ProbeOutcome?
    public var checkedAt: Date?
    public var isChecking = false
    public init(outcome: ProbeOutcome? = nil, checkedAt: Date? = nil, isChecking: Bool = false) {
        self.outcome = outcome; self.checkedAt = checkedAt; self.isChecking = isChecking
    }
}

/// Decides who is checked when. Pure, so the timing rules can be tested without waiting.
struct CheckSchedule {
    var interval: TimeInterval
    /// Spreads checks out so servers aren't all contacted at the same moment.
    var jitter = 0.15
    var limit = 8
    private(set) var due: [Endpoint: Date] = [:]
    private(set) var running: Set<Endpoint> = []

    init(interval: TimeInterval) { self.interval = interval }

    mutating func sync(_ endpoints: Set<Endpoint>, now: Date, random: () -> Double) {
        due = due.filter { endpoints.contains($0.key) }
        for endpoint in endpoints where due[endpoint] == nil { due[endpoint] = now.addingTimeInterval(random() * 1.5) }
    }

    mutating func start(now: Date) -> [Endpoint] {
        let ready = due.filter { $0.value <= now && !running.contains($0.key) }
            .sorted { $0.value < $1.value }.prefix(max(0, limit - running.count)).map(\.key)
        running.formUnion(ready)
        return Array(ready)
    }

    mutating func finish(_ endpoint: Endpoint, outcome: ProbeOutcome, now: Date, random: () -> Double) {
        running.remove(endpoint)
        guard due[endpoint] != nil else { return }
        // A blocked check never left this Mac, so trying again soon costs the server nothing.
        let wait = outcome == .localNetworkBlocked ? min(20, interval) : interval
        due[endpoint] = now.addingTimeInterval(wait * (1 + jitter * (2 * random() - 1)))
    }

    mutating func checkSoon(_ endpoints: some Sequence<Endpoint>, now: Date, spread: TimeInterval = 0, random: () -> Double = { 0 }) {
        for endpoint in endpoints where due[endpoint] != nil { due[endpoint] = now.addingTimeInterval(spread * random()) }
    }

    /// When the next check is due, or nil if a free slot has to come first.
    func nextWake() -> Date? {
        guard running.count < limit else { return nil }
        return due.filter { !running.contains($0.key) }.values.min()
    }
}

public protocol TCPProbing: Sendable {
    func probe(_ endpoint: Endpoint, timeout: TimeInterval) async -> ProbeOutcome
}

/// Checks each endpoint on a timer. Rows that share an endpoint share one check.
public actor OnlineMonitor {
    private let prober: any TCPProbing
    private var schedule: CheckSchedule
    private var reports: [Endpoint: CheckReport] = [:]
    private var asleep = false
    private var networkAvailable = true
    /// Results that started before a sleep or a network change are thrown away.
    private var generation = 0
    private var timer: Task<Void, Never>?
    private let continuation: AsyncStream<[Endpoint: CheckReport]>.Continuation
    public nonisolated let updates: AsyncStream<[Endpoint: CheckReport]>
    private let timeout: TimeInterval
    private let confirmDelay: TimeInterval

    public init(prober: any TCPProbing = NetworkProbe(), interval: TimeInterval, timeout: TimeInterval = 8, confirmDelay: TimeInterval = 3) {
        self.prober = prober
        self.timeout = timeout
        self.confirmDelay = confirmDelay
        schedule = CheckSchedule(interval: interval)
        (updates, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    public func setEndpoints(_ endpoints: Set<Endpoint>) {
        schedule.sync(endpoints, now: .now) { .random(in: 0...1) }
        reports = reports.filter { endpoints.contains($0.key) }
        publish()
        tick()
    }

    public func setInterval(_ interval: TimeInterval) {
        guard interval != schedule.interval else { return }
        schedule.interval = interval
        for (endpoint, report) in reports {
            guard let checkedAt = report.checkedAt else { continue }
            let next = checkedAt.addingTimeInterval(interval)
            schedule.checkSoon([endpoint], now: max(next, .now), spread: 5) { .random(in: 0...1) }
        }
        tick()
    }

    public func checkNow(_ endpoints: Set<Endpoint>) {
        schedule.checkSoon(endpoints, now: .now)
        tick()
    }

    public func setAsleep(_ value: Bool) {
        guard asleep != value else { return }
        asleep = value
        generation += 1
        if !value { recheckStale(after: 5) }
        tick()
    }

    public func setNetworkAvailable(_ value: Bool) {
        guard networkAvailable != value else { return }
        networkAvailable = value
        generation += 1
        if value {
            recheckStale(after: 2)
        } else {
            // Nothing can be said about any server now, least of all that it's offline.
            for endpoint in schedule.due.keys { reports[endpoint] = CheckReport(outcome: .macOffline, checkedAt: .now) }
            publish()
        }
        tick()
    }

    /// Leaves recent results alone, so a flapping network doesn't turn into a burst of connections.
    private func recheckStale(after delay: TimeInterval) {
        let recent = Date.now.addingTimeInterval(-60)
        let stale = schedule.due.keys.filter { endpoint in
            guard let report = reports[endpoint], let checkedAt = report.checkedAt else { return true }
            return checkedAt < recent || report.outcome == .macOffline
        }
        schedule.checkSoon(stale, now: .now.addingTimeInterval(delay), spread: 3) { .random(in: 0...1) }
    }

    private func tick() {
        timer?.cancel()
        timer = nil
        guard !asleep, networkAvailable else { return }
        let started = schedule.start(now: .now)
        for endpoint in started {
            reports[endpoint, default: CheckReport()].isChecking = true
            Task { [generation] in await check(endpoint, generation: generation) }
        }
        if !started.isEmpty { publish() }
        guard let wake = schedule.nextWake() else { return }
        timer = Task { [weak self] in
            // The tolerance lets macOS group wake-ups and save power.
            try? await Task.sleep(for: .seconds(max(0.05, wake.timeIntervalSinceNow)), tolerance: .seconds(1))
            guard !Task.isCancelled else { return }
            await self?.tick()
        }
    }

    private func check(_ endpoint: Endpoint, generation started: Int) async {
        var outcome = await prober.probe(endpoint, timeout: timeout)
        if outcome.saysOffline, case .connected = reports[endpoint]?.outcome {
            // One dropped packet shouldn't turn a server red.
            try? await Task.sleep(for: .seconds(confirmDelay))
            outcome = await prober.probe(endpoint, timeout: timeout)
        }
        schedule.finish(endpoint, outcome: outcome, now: .now) { .random(in: 0...1) }
        if started == generation {
            if schedule.due[endpoint] != nil { reports[endpoint] = CheckReport(outcome: outcome, checkedAt: .now) }
        } else {
            reports[endpoint]?.isChecking = false
            schedule.checkSoon([endpoint], now: .now, spread: 5) { .random(in: 0...1) }
        }
        publish()
        tick()
    }

    private func publish() { continuation.yield(reports) }
}

/// Opens a TCP connection and closes it straight away.
public struct NetworkProbe: TCPProbing {
    public init() {}

    public func probe(_ endpoint: Endpoint, timeout: TimeInterval) async -> ProbeOutcome {
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: endpoint.port)) else { return .unreachable("invalid port") }
        let parameters = NWParameters.tcp
        parameters.preferNoProxies = true
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: parameters)
        let queue = DispatchQueue(label: "online-check")
        let started = ContinuousClock.now
        return await withCheckedContinuation { continuation in
            let once = Once(continuation) { connection.cancel() }
            connection.stateUpdateHandler = { [weak connection] state in
                switch state {
                case .ready:
                    let elapsed = started.duration(to: .now)
                    once.finish(.connected(milliseconds: max(1, Int(elapsed / .milliseconds(1)))))
                case .waiting(let error), .failed(let error):
                    if connection?.currentPath?.unsatisfiedReason == .localNetworkDenied {
                        once.finish(.localNetworkBlocked)
                    } else {
                        once.finish(Self.outcome(for: error))
                    }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { once.finish(.timedOut) }
        }
    }

    static func outcome(for error: NWError) -> ProbeOutcome {
        switch error {
        case .posix(.ECONNREFUSED): .refused
        case .posix(.ETIMEDOUT): .timedOut
        case .posix(let code): .unreachable(String(cString: strerror(code.rawValue)).lowercased())
        case .dns: .nameNotFound
        default: .unreachable(error.localizedDescription)
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<ProbeOutcome, Never>?
        private let cleanUp: () -> Void
        init(_ continuation: CheckedContinuation<ProbeOutcome, Never>, cleanUp: @escaping () -> Void) {
            self.continuation = continuation
            self.cleanUp = cleanUp
        }
        func finish(_ outcome: ProbeOutcome) {
            let waiting = lock.withLock { defer { continuation = nil }; return continuation }
            guard let waiting else { return }
            cleanUp()
            waiting.resume(returning: outcome)
        }
    }
}
