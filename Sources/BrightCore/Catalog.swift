import Foundation

public struct Server: Identifiable, Hashable, Sendable {
    public enum Origin: Hashable, Sendable {
        case config(file: String, line: Int)
        case knownHosts
        case added
    }

    /// Stays the same when a known host later gets an entry in the config.
    public let id: String
    public let name: String
    public var otherNames: [String]
    public var target: SSHTarget
    public var resolved: ResolvedHost?
    public var origin: Origin
    /// Every known_hosts line that applies to this server.
    public var keys: [KnownHostEntry]
    public var problem: String?

    public var displayName: String { Self.displayName(name) }

    /// "[host]:2222" from known_hosts reads better as "host:2222".
    public static func displayName(_ name: String) -> String {
        guard name.hasPrefix("["), let token = HostToken(name) else { return name }
        return Endpoint(host: token.host, port: token.port).description
    }

    public func matches(search: String) -> Bool {
        let words = search.split(separator: " ")
        guard !words.isEmpty else { return true }
        let fields = [name, displayName] + otherNames + [resolved?.hostname, resolved?.user ?? target.user].compactMap { $0 }
        return words.allSatisfy { word in fields.contains { $0.localizedCaseInsensitiveContains(word) } }
    }
}

public struct CatalogSnapshot: Sendable {
    public var servers: [Server] = []
    public var hashedTotal = 0
    public var hashedUnmatched = 0
    public var watchedFiles: [String] = []
    public var watchedFolders: [String] = []
    public var problems: [String] = []
    var entries: [KnownHostEntry] = []
    public init() {}
}

/// Names in known_hosts that belong to one machine, with the lines they came from.
struct KnownHostCluster: Hashable {
    var names: [HostToken]
    var entries: [KnownHostEntry]

    /// A hostname reads better than an address, so prefer the first one.
    var primary: HostToken { names.first { !$0.isIPAddress } ?? names[0] }

    static func make(from entries: [KnownHostEntry]) -> [KnownHostCluster] {
        // Names that share a line are the same machine.
        var clusters: [KnownHostCluster] = []
        for entry in entries where entry.marker != .revoked {
            let names = entry.concreteNames
            guard !names.isEmpty else { continue }
            let hits = clusters.indices.filter { !Set(clusters[$0].names).isDisjoint(with: names) }
            guard let first = hits.first else {
                clusters.append(KnownHostCluster(names: names.removingDuplicates(), entries: [entry]))
                continue
            }
            for index in hits.dropFirst().reversed() {
                let other = clusters.remove(at: index)
                clusters[first].names += other.names
                clusters[first].entries += other.entries
            }
            clusters[first].names = (clusters[first].names + names).removingDuplicates()
            clusters[first].entries.append(entry)
        }

        // Older ssh versions added a second line for the address. Join it to the hostname with
        // the same keys, but only if there's exactly one: cloned machines can share a key.
        for index in clusters.indices.reversed() where clusters[index].names.allSatisfy(\.isIPAddress) {
            let address = clusters[index]
            let keys = Set(address.entries.filter { $0.marker == nil }.map(\.key))
            guard !keys.isEmpty else { continue }
            let hosts = clusters.indices.filter { other in
                clusters[other].names.contains { !$0.isIPAddress && $0.port == address.primary.port }
                    && keys.isSubset(of: clusters[other].entries.map(\.key))
            }
            guard hosts.count == 1, let host = hosts.first else { continue }
            clusters[host].names += address.names
            clusters[host].entries += address.entries
            clusters.remove(at: index)
        }
        return clusters
    }
}

extension Array where Element: Hashable {
    func removingDuplicates() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

/// Builds the server list from the config, known_hosts and servers added by hand.
public struct CatalogLoader: Sendable {
    let paths: SSHPaths
    let resolver: SSHResolver

    public init(paths: SSHPaths, environment: [String: String]? = nil) {
        self.paths = paths
        resolver = SSHResolver(paths: paths, environment: environment)
    }

    /// Everything, including which hashed lines belong to which server.
    public func load(added: [SSHTarget] = []) async -> CatalogSnapshot {
        await matchHashedEntries(in: loadServers(added: added))
    }

    /// The list without the hashed lines, which take longer to match.
    public func loadServers(added: [SSHTarget] = []) async -> CatalogSnapshot {
        var snapshot = CatalogSnapshot()
        let scan = SSHConfigScanner(includeBase: paths.folder).scan(paths.config)
        let knownText = FileManager.default.contents(atPath: paths.knownHosts).map { String(decoding: $0, as: UTF8.self) }
        let entries = KnownHostsParser.parse(knownText ?? "", file: paths.knownHosts)
        snapshot.watchedFiles = scan.files + [paths.knownHosts]
        snapshot.watchedFolders = scan.folders
        snapshot.problems = scan.problems

        let aliasTargets = scan.aliases.compactMap { alias in (try? SSHTarget(host: alias.name)).map { (alias, $0) } }
        let resolvedAliases = await mapConcurrently(aliasTargets.map(\.1), limit: 8) { await resolver.resolve($0) }
        var servers = Self.aliasRows(Array(zip(aliasTargets, resolvedAliases)).map { ($0.0.0, $0.0.1, $0.1) })

        var remaining: [KnownHostCluster] = []
        for cluster in KnownHostCluster.make(from: entries) {
            let rows = servers.indices.filter { Self.cluster(cluster, belongsTo: servers[$0]) }
            if rows.isEmpty { remaining.append(cluster) }
            for row in rows {
                servers[row].otherNames += cluster.names.map(\.text).filter { $0 != servers[row].name }
            }
        }

        // Servers typed by hand: either they're in the list by now, or they get a row of their own.
        var users: [HostToken: String] = [:], extra: [SSHTarget] = []
        for target in added {
            let token = HostToken(host: target.host, port: target.port ?? 22)
            if remaining.contains(where: { $0.names.contains(token) }) {
                users[token] = target.user
            } else if !servers.contains(where: { $0.resolved?.endpoint == Endpoint(host: token.host, port: token.port)
                || $0.name.lowercased() == token.host }) {
                extra.append(target)
            }
        }

        let knownTargets = remaining.compactMap { cluster -> (KnownHostCluster, SSHTarget)? in
            let name = cluster.primary
            let user = cluster.names.lazy.compactMap { users[$0] }.first
            return (try? SSHTarget(host: name.host, user: user, port: name.port == 22 ? nil : name.port)).map { (cluster, $0) }
        }
        let others = await mapConcurrently(knownTargets.map(\.1) + extra, limit: 8) { target -> (SSHTarget, Result<ResolvedHost, ResolveError>) in
            let result = await resolver.resolve(target)
            // A general "Port" setting in the config would send ssh to a different port than the known one.
            if target.port == nil, case .success(let host) = result, host.port != 22,
               let exact = try? SSHTarget(host: target.host, user: target.user, port: 22) {
                return (exact, await resolver.resolve(exact))
            }
            return (target, result)
        }
        for (index, (target, result)) in others.enumerated() {
            let cluster = index < knownTargets.count ? knownTargets[index].0 : nil
            let token = cluster?.primary ?? HostToken(host: target.host, port: target.port ?? 22)
            servers.append(Server(
                id: token.text, name: token.text,
                otherNames: cluster?.names.map(\.text).filter { $0 != token.text } ?? [],
                target: target, resolved: try? result.get(),
                origin: cluster == nil ? .added : .knownHosts, keys: [], problem: result.failureMessage
            ))
        }

        for index in servers.indices {
            let names = Self.lookupNames(servers[index])
            servers[index].keys = entries.filter { entry in names.contains { entry.matches($0) } }
            servers[index].otherNames = servers[index].otherNames.removingDuplicates()
        }

        // One mistake in the config breaks every host, so say it once rather than on every row.
        let problems = servers.compactMap(\.problem)
        if let first = problems.first, problems.count == servers.count { snapshot.problems.append(first) }
        snapshot.servers = servers
        snapshot.entries = entries
        snapshot.hashedTotal = entries.count(where: \.isHashed)
        return snapshot
    }

    /// Asks ssh-keygen which hashed lines belong to names we already know.
    public func matchHashedEntries(in snapshot: CatalogSnapshot) async -> CatalogSnapshot {
        guard snapshot.hashedTotal > 0 else { return snapshot }
        var snapshot = snapshot
        let names = snapshot.servers.flatMap(Self.lookupNames).removingDuplicates()
        let found = await mapConcurrently(names, limit: 8) { name in
            await HostKeyTool(paths: paths).lines(matching: name, in: paths.knownHosts)
        }
        let linesByName = Dictionary(zip(names, found), uniquingKeysWith: { $0.union($1) })
        let hashed = snapshot.entries.filter(\.isHashed)
        var matched = Set<Int>()
        for index in snapshot.servers.indices {
            let lines = Self.lookupNames(snapshot.servers[index]).reduce(into: Set<Int>()) { $0.formUnion(linesByName[$1] ?? []) }
            snapshot.servers[index].keys += hashed.filter { lines.contains($0.line) }
            matched.formUnion(lines)
        }
        snapshot.hashedUnmatched = hashed.count { !matched.contains($0.line) }
        return snapshot
    }

    /// Aliases that end up at the same place with the same user share a row.
    static func aliasRows(_ aliases: [(HostAlias, SSHTarget, Result<ResolvedHost, ResolveError>)]) -> [Server] {
        struct Destination: Hashable { let endpoint: Endpoint, user: String, route: String?, keyName: HostToken }
        var rows: [Server] = [], rowFor: [Destination: Int] = [:]
        for (alias, target, result) in aliases {
            let resolved = try? result.get()
            if let resolved {
                let destination = Destination(
                    endpoint: resolved.endpoint, user: resolved.user,
                    route: resolved.indirectRoute, keyName: resolved.knownHostsName)
                if let row = rowFor[destination] {
                    rows[row].otherNames.append(alias.name)
                    continue
                }
                rowFor[destination] = rows.count
            }
            rows.append(Server(
                id: alias.name, name: alias.name, otherNames: [], target: target, resolved: resolved,
                origin: .config(file: alias.file, line: alias.line), keys: [], problem: result.failureMessage))
        }
        return rows
    }

    static func cluster(_ cluster: KnownHostCluster, belongsTo server: Server) -> Bool {
        if let resolved = server.resolved, cluster.names.contains(resolved.knownHostsName) { return true }
        // "ssh name" now goes to the alias, so an older plain entry for that name is the same row.
        return cluster.names.contains { name in
            (name.port == 22 || name.port == server.resolved?.port)
                && ([server.name] + server.otherNames).contains { $0.lowercased() == name.host }
        }
    }

    static func lookupNames(_ server: Server) -> [String] {
        var names = server.resolved.map { [$0.knownHostsName.text] } ?? []
        if server.resolved?.hostKeyAlias == nil {
            names += [server.name.lowercased()] + server.otherNames.map { $0.lowercased() }
        }
        return names.removingDuplicates()
    }
}

extension Result where Failure == ResolveError {
    var failureMessage: String? {
        if case .failure(let error) = self { return error.message }
        return nil
    }
}
