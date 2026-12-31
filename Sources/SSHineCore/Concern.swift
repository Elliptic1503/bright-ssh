import Foundation

/// Something about a server that needs a person.
public struct Concern: Hashable, Sendable {
    /// The most urgent comes first.
    public enum Kind: String, CaseIterable, Sendable { case hostKeyChanged, offline, loginStopped, diskNearlyFull, rebootNeeded }

    public let kind: Kind
    public let reason: String
    /// When it was found out.
    public let seen: Date?

    public init(kind: Kind, reason: String, seen: Date? = nil) { self.kind = kind; self.reason = reason; self.seen = seen }

    /// What's known about one server. A server that's offline has only that problem, because the others can't be looked at.
    public static func all(status: ServerStatus, login: LoginReport?, disk: DiskWarning? = nil) -> [Concern] {
        if status.state == .offline { return [Concern(kind: .offline, reason: status.evidence, seen: status.checkedAt)] }
        var found: [Concern] = []
        if let problem = login?.problem, problem.needsUser {
            found.append(Concern(kind: problem == .hostKeyChanged ? .hostKeyChanged : .loginStopped, reason: problem.explanation, seen: login?.attemptedAt))
        }
        if let disk { found.append(Concern(kind: .diskNearlyFull, reason: disk.reason, seen: disk.seen)) }
        if status.state == .rebootNeeded { found.append(Concern(kind: .rebootNeeded, reason: status.evidence, seen: status.checkedAt)) }
        return found
    }

    /// The kinds that would have been noticed. The others may be there without anyone knowing, such as when the Mac is offline.
    public static func noticeable(status: ServerStatus, login: LoginReport?, checksLogins: Bool) -> Set<Kind> {
        if status.state == .offline { return [.offline] }
        var kinds: Set<Kind> = [.diskNearlyFull]
        if status.state != .unknown { kinds.insert(.offline) }
        if !checksLogins || login?.attemptedAt != nil { kinds.formUnion([.hostKeyChanged, .loginStopped]) }
        if !checksLogins || login?.loggedInAt != nil { kinds.insert(.rebootNeeded) }
        return kinds
    }
}

/// A disk that was nearly full when live numbers last showed it.
public struct DiskWarning: Codable, Hashable, Sendable {
    public static let limit = 0.9

    public let mount: String
    public let space: StatsFrame.Usage
    public let seen: Date

    /// Nil if every disk has room.
    public init?(_ disks: [StatsFrame.Disk], seen: Date) {
        guard let fullest = disks.max(by: { $0.space.fraction < $1.space.fraction }), fullest.isNearlyFull else { return nil }
        mount = fullest.mount; space = fullest.space; self.seen = seen
    }

    public var reason: String {
        let sizes = Amount(space)
        return "\(mount) has \(sizes.left) of \(sizes.total) left."
    }
}

extension StatsFrame.Disk {
    public var isNearlyFull: Bool { space.fraction >= DiskWarning.limit }
}

/// "41 of 80 GB": both numbers in the unit of the bigger one, so that they can be compared.
public struct Amount: Hashable, Sendable {
    private static let units = ["bytes", "KB", "MB", "GB", "TB", "PB"]
    public let used: String, total: String, left: String

    public init(_ usage: StatsFrame.Usage, locale: Locale = .current) {
        let power = usage.total < 1024 ? 0 : min(Self.units.count - 1, Int(log(usage.total) / log(1024) + 1e-9)), divisor = pow(1024, Double(power))
        func number(_ value: Double) -> String {
            let value = max(0, value) / divisor
            return value.formatted(.number.precision(.fractionLength(value < 9.95 && value > 0 && value.rounded() != value ? 1 : 0)).locale(locale))
        }
        used = number(usage.used)
        total = "\(number(usage.total)) \(Self.units[power])"
        left = number(usage.total - usage.used)
    }

    public var text: String { "\(used) of \(total)" }
}

/// Remembers since when each server has had each problem.
public struct ConcernLog: Codable, Equatable, Sendable {
    private var started: [Server.ID: [String: Date]] = [:]

    public init() {}

    public func start(of kind: Concern.Kind, for server: Server.ID) -> Date? { started[server]?[kind.rawValue] }

    /// A problem that wouldn't have been noticed this time keeps its date, because nobody has seen it go away.
    public mutating func note(_ found: [Concern], noticeable: Set<Concern.Kind>, for server: Server.ID, now: Date = .now) {
        let gone = noticeable.subtracting(found.map(\.kind)).map(\.rawValue)
        var dates = (started[server] ?? [:]).filter { !gone.contains($0.key) }
        for concern in found where dates[concern.kind.rawValue] == nil { dates[concern.kind.rawValue] = concern.seen ?? now }
        started[server] = dates.isEmpty ? nil : dates
    }

    mutating func rename(_ old: Server.ID, to new: Server.ID) {
        if let dates = started.removeValue(forKey: old) { started[new] = dates }
    }

    public mutating func keepOnly(_ servers: Set<Server.ID>) { started = started.filter { servers.contains($0.key) } }
}
