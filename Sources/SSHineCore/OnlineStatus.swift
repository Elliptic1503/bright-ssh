import Foundation
import Network

public enum ProbeOutcome: Hashable, Sendable {
    case connected(milliseconds: Int)
    /// An open terminal heard from the server lately, so it wasn't contacted again.
    case inUse
    case refused
    case timedOut
    case unreachable(String)
    case nameNotFound
    /// macOS is blocking this app from the local network.
    case localNetworkBlocked
    case macOffline

    public var saysOffline: Bool {
        switch self {
        case .refused, .timedOut, .unreachable: true
        case .connected, .inUse, .nameNotFound, .localNetworkBlocked, .macOffline: false
        }
    }

    public var saysOnline: Bool {
        switch self {
        case .connected, .inUse: true
        default: false
        }
    }
}

public enum ServerState: String, Sendable, CaseIterable {
    case online, offline, rebootNeeded, unknown
}

public struct ServerStatus: Hashable, Sendable {
    /// Something that was learned, and when.
    public struct Evidence: Hashable, Sendable {
        public let text: String
        public let date: Date?
    }

    public var state: ServerState
    public var evidence: String
    public var checkedAt: Date?
    /// What the other kind of check found: the login check next to the online check, or the other way round.
    public var also: Evidence?

    public init(state: ServerState, evidence: String, checkedAt: Date? = nil) {
        self.state = state
        self.evidence = evidence
        self.checkedAt = checkedAt
    }

    public init(server: Server, report: CheckReport?, login: LoginReport? = nil) {
        guard let resolved = server.resolved else {
            self.init(state: .unknown, evidence: server.problem ?? "Reading the ssh settings.")
            return
        }
        let route = resolved.indirectRoute
        self = route.map { ServerStatus(state: .unknown, evidence: "Reached through \($0), so a direct check would prove nothing. Login checks can tell.") }
            ?? Self.online(resolved.endpoint, report)
        guard let login else { return }

        if let system = login.system, let date = login.loggedInAt {
            // An online check that failed after the last login is the newer truth.
            if state == .offline, let checkedAt, checkedAt > date { return }
            // Without a direct check, a failed login after a good one means we no longer know.
            if route != nil, let problem = login.problem {
                self = ServerStatus(state: problem.saysOffline ? .offline : .unknown, evidence: problem.explanation, checkedAt: login.attemptedAt)
                return
            }
            let online = Evidence(text: evidence, date: checkedAt)
            if case .needed(let reason) = system.reboot {
                self = ServerStatus(state: .rebootNeeded, evidence: reason, checkedAt: date)
                if route == nil, online.date != nil { also = online }
            } else {
                if state != .online { self = ServerStatus(state: .online, evidence: "The last login check worked.", checkedAt: date) }
                also = Evidence(text: (system.reboot.isUnknown ? "Can't tell if it needs a reboot. " : "No reboot needed. ") + system.reboot.reason, date: date)
            }
        }
        if let problem = login.problem {
            if route != nil, problem.saysOffline { self = ServerStatus(state: .offline, evidence: problem.explanation, checkedAt: login.attemptedAt) }
            // An unreachable server is already explained by the online check.
            else if problem.needsUser || route != nil { also = Evidence(text: problem.explanation, date: login.attemptedAt) }
        }
    }

    private static func online(_ endpoint: Endpoint, _ report: CheckReport?) -> ServerStatus {
        guard let report, let outcome = report.outcome else { return ServerStatus(state: .unknown, evidence: "Not checked yet.") }
        let (state, evidence): (ServerState, String) = switch outcome {
        case .connected(let ms): (.online, "Port \(endpoint.port) answered in \(ms) ms.")
        case .inUse: (.online, "SSHine is connected to it and heard from it.")
        case .refused: (.offline, "The machine refused the connection on port \(endpoint.port).")
        case .timedOut: (.offline, "No answer from \(endpoint) in time.")
        case .unreachable(let reason): (.offline, "Can't reach \(endpoint): \(reason).")
        case .nameNotFound: (.unknown, "The name \(endpoint.host) can't be found in DNS.")
        case .localNetworkBlocked:
            (.unknown, "macOS is blocking SSHine from your local network. Allow it in System Settings > Privacy & Security > Local Network.")
        case .macOffline: (.unknown, "This Mac has no network connection.")
        }
        return ServerStatus(state: state, evidence: evidence, checkedAt: report.checkedAt)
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

typealias CheckSchedule = Schedule<Endpoint>

/// Decides who is checked when. Pure, so the timing rules can be tested without waiting.
struct Schedule<Key: Hashable & Sendable> {
    var interval: TimeInterval
    /// Spreads checks out so servers aren't all contacted at the same moment.
    var jitter = 0.15
    var limit = 8
    private(set) var due: [Key: Date] = [:]
    private(set) var running: Set<Key> = []

    init(interval: TimeInterval, limit: Int = 8) { self.interval = interval; self.limit = limit }

    mutating func sync(_ keys: Set<Key>, now: Date, spread: TimeInterval = 1.5, random: () -> Double) {
        due = due.filter { keys.contains($0.key) }
        for key in keys where due[key] == nil { due[key] = now.addingTimeInterval(random() * spread) }
    }

    mutating func start(now: Date) -> [Key] {
        let ready = due.filter { $0.value <= now && !running.contains($0.key) }
            .sorted { $0.value < $1.value }.prefix(max(0, limit - running.count)).map(\.key)
        running.formUnion(ready)
        return Array(ready)
    }

    mutating func finish(_ key: Key, wait: TimeInterval, now: Date, random: () -> Double) {
        running.remove(key)
        guard due[key] != nil else { return }
        due[key] = now.addingTimeInterval(wait * (1 + jitter * (2 * random() - 1)))
    }

    mutating func checkSoon(_ keys: some Sequence<Key>, now: Date, spread: TimeInterval = 0, random: () -> Double = { 0 }) {
        for key in keys where due[key] != nil { due[key] = now.addingTimeInterval(spread * random()) }
    }

    /// When the next check is due, or nil if a free slot has to come first.
    func nextWake() -> Date? {
        guard running.count < limit else { return nil }
        return due.filter { !running.contains($0.key) }.values.min()
    }
}

extension Schedule where Key == Endpoint {
    mutating func finish(_ endpoint: Endpoint, outcome: ProbeOutcome, now: Date, random: () -> Double) {
        // A blocked check never left this Mac, so trying again soon costs the server nothing.
        finish(endpoint, wait: outcome == .localNetworkBlocked ? min(20, interval) : interval, now: now, random: random)
    }
}

public protocol TCPProbing: Sendable {
    func probe(_ endpoint: Endpoint, timeout: TimeInterval) async -> ProbeOutcome
}

/// Makes sure one machine gets one check, however many names it has in the list.
/// Otherwise five names for one server would add up to a fail2ban ban.
actor SharedProber {
    struct Result { let outcome: ProbeOutcome, date: Date }
    private let prober: any TCPProbing
    private let addressOf: @Sendable (String) async -> String?
    private var running: [Endpoint: Task<Result, Never>] = [:]
    private var answered: [Endpoint: Result] = [:]

    init(prober: any TCPProbing, addressOf: @escaping @Sendable (String) async -> String?) {
        self.prober = prober
        self.addressOf = addressOf
    }

    /// Uses an answer from the same address if it's newer than `reuse` seconds. Failures are always checked again.
    func probe(_ endpoint: Endpoint, timeout: TimeInterval, reuse: TimeInterval) async -> Result {
        let machine = Endpoint(host: await addressOf(endpoint.host) ?? endpoint.host, port: endpoint.port)
        if let task = running[machine] { return await task.value }
        if let last = answered[machine], last.date.timeIntervalSinceNow > -reuse { return last }
        let task = Task { [prober] in Result(outcome: await prober.probe(endpoint, timeout: timeout), date: .now) }
        running[machine] = task
        let result = await task.value
        running[machine] = nil
        if case .connected = result.outcome { answered[machine] = result } else { answered[machine] = nil }
        return result
    }

    /// The first address a name resolves to. Gives up quickly, because the check itself looks the name up again.
    static func resolve(_ host: String) async -> String? {
        await withCheckedContinuation { continuation in
            let once = Once(continuation)
            DispatchQueue.global().async {
                var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
                hints.ai_socktype = SOCK_STREAM
                guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return once.finish(nil) }
                defer { freeaddrinfo(list) }
                var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let status = getnameinfo(first.pointee.ai_addr, first.pointee.ai_addrlen, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST)
                once.finish(status == 0 ? String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self) : nil)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { once.finish(nil) }
        }
    }
}

/// Resumes a continuation the first time only.
final class Once<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private let cleanUp: () -> Void
    init(_ continuation: CheckedContinuation<Value, Never>, cleanUp: @escaping () -> Void = {}) {
        self.continuation = continuation
        self.cleanUp = cleanUp
    }
    func finish(_ value: Value) {
        let waiting = lock.withLock { defer { continuation = nil }; return continuation }
        guard let waiting else { return }
        cleanUp()
        waiting.resume(returning: value)
    }
}

/// Checks each endpoint on a timer. Names that lead to the same machine share one check.
public actor OnlineMonitor {
    private let prober: SharedProber
    private var schedule: CheckSchedule
    /// Checks the user asked for, which shouldn't be answered from memory.
    private var requested: Set<Endpoint> = []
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
    /// A second click straight after a check gets the same answer.
    private let manualReuse: TimeInterval
    private let contacts: ContactLog?

    public init(prober: any TCPProbing = NetworkProbe(), interval: TimeInterval, timeout: TimeInterval = 8, confirmDelay: TimeInterval = 3,
                manualReuse: TimeInterval = 3, contacts: ContactLog? = nil, addressOf: (@Sendable (String) async -> String?)? = nil) {
        self.prober = SharedProber(prober: prober, addressOf: addressOf ?? SharedProber.resolve)
        self.timeout = timeout
        self.confirmDelay = confirmDelay
        self.manualReuse = manualReuse
        self.contacts = contacts
        schedule = CheckSchedule(interval: interval)
        (updates, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    public func setEndpoints(_ endpoints: Set<Endpoint>) {
        schedule.sync(endpoints, now: .now) { .random(in: 0...1) }
        reports = reports.filter { endpoints.contains($0.key) }
        if !networkAvailable { for endpoint in endpoints where reports[endpoint] == nil { noteMissingNetwork(endpoint) } }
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
        requested.formUnion(endpoints)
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
            schedule.due.keys.forEach(noteMissingNetwork)
            publish()
        }
        tick()
    }

    private func noteMissingNetwork(_ endpoint: Endpoint) { reports[endpoint] = CheckReport(outcome: .macOffline, checkedAt: .now) }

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
        // Half the interval keeps one machine to a handful of contacts in any ten minutes.
        let wasRequested = requested.remove(endpoint) != nil
        var result: SharedProber.Result
        if !wasRequested, let heard = contacts?.last(endpoint), heard.timeIntervalSinceNow > -schedule.interval {
            result = .init(outcome: .inUse, date: heard)
        } else {
            result = await prober.probe(endpoint, timeout: timeout, reuse: wasRequested ? manualReuse : schedule.interval / 2)
        }
        if result.outcome.saysOffline, reports[endpoint]?.outcome?.saysOnline == true {
            // One dropped packet shouldn't turn a server red.
            try? await Task.sleep(for: .seconds(confirmDelay))
            result = await prober.probe(endpoint, timeout: timeout, reuse: 0)
        }
        schedule.finish(endpoint, outcome: result.outcome, now: .now) { .random(in: 0...1) }
        if started == generation {
            if schedule.due[endpoint] != nil { reports[endpoint] = CheckReport(outcome: result.outcome, checkedAt: result.date) }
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
}

/// When open terminals last heard from their servers. A server that's talking doesn't need checking.
public final class ContactLog: @unchecked Sendable {
    private let lock = NSLock()
    private var dates: [Endpoint: Date] = [:]
    public init() {}
    public func note(_ endpoint: Endpoint) { lock.withLock { dates[endpoint] = .now } }
    public func forget(_ endpoint: Endpoint) { lock.withLock { dates[endpoint] = nil } }
    public func last(_ endpoint: Endpoint) -> Date? { lock.withLock { dates[endpoint] } }
}
