import Foundation

public struct Endpoint: Hashable, Sendable, CustomStringConvertible {
    public let host: String
    public let port: Int
    public init(host: String, port: Int) { self.host = host.lowercased(); self.port = port }
    /// Reads naturally, unlike the "[host]:port" form that known_hosts needs. IPv6 keeps its brackets.
    public var description: String {
        guard port != 22 else { return host }
        return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }
}

/// The settings ssh would really use for a host, as printed by `ssh -G`.
public struct ResolvedHost: Sendable, Hashable {
    public let values: [String: [String]]

    public init(output: String) {
        var values: [String: [String]] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { continue }
            values[parts[0].lowercased(), default: []].append(String(parts[1]))
        }
        self.values = values
    }

    private func value(_ key: String) -> String? {
        values[key]?.first.flatMap { $0.lowercased() == "none" ? nil : $0 }
    }

    public var hostname: String { value("hostname") ?? "" }
    public var port: Int { value("port").flatMap(Int.init) ?? 22 }
    public var user: String { value("user") ?? NSUserName() }
    public var proxyJump: String? { value("proxyjump") }
    public var proxyCommand: String? { value("proxycommand") }
    public var hostKeyAlias: String? { value("hostkeyalias") }
    public var identityFiles: [String] { values["identityfile"] ?? [] }
    public var endpoint: Endpoint { Endpoint(host: hostname, port: port) }

    public var knownHostsFiles: [String] {
        (values["userknownhostsfile"] ?? [])
            // ssh doesn't quote these, so a path containing spaces is only recognisable if it exists.
            .flatMap { FileManager.default.fileExists(atPath: $0) ? [$0] : $0.split(separator: " ").map(String.init) }
            .filter { $0.lowercased() != "none" }
            .map { $0.hasPrefix("~/") ? NSHomeDirectory() + $0.dropFirst() : $0 }
    }

    /// The name ssh looks up in known_hosts. A HostKeyAlias is used as it is, without the port.
    public var knownHostsName: HostToken {
        if let hostKeyAlias { return HostToken(hostKeyAlias) ?? HostToken(host: hostKeyAlias) }
        return HostToken(host: hostname, port: port)
    }

    /// Set when the server can't be reached directly, so a plain TCP check says nothing about it.
    public var indirectRoute: String? {
        if let proxyJump { return "jump host \(proxyJump)" }
        if proxyCommand != nil { return "a ProxyCommand" }
        return nil
    }
}

public struct ResolveError: Error, LocalizedError, Sendable, Hashable {
    public let message: String
    public init(message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct SSHResolver: Sendable {
    let paths: SSHPaths
    let environment: [String: String]?

    public init(paths: SSHPaths, environment: [String: String]? = nil) {
        self.paths = paths
        self.environment = environment
    }

    public func resolve(_ target: SSHTarget) async -> Result<ResolvedHost, ResolveError> {
        await Self.resolve(target, options: paths.arguments, environment: environment)
    }

    static func resolve(_ target: SSHTarget, options: [String], environment: [String: String]?) async -> Result<ResolvedHost, ResolveError> {
        do {
            // -T only silences a warning about there being no terminal.
            let result = try await ToolRunner.run(
                SSHPaths.ssh, options + ["-T", "-G"] + target.arguments, environment: environment)
            guard result.succeeded else {
                let message = result.errors.split(whereSeparator: \.isNewline).first.map(String.init)
                return .failure(ResolveError(message: result.timedOut
                    ? "ssh -G took too long. A Match exec command in your config may be waiting."
                    : message ?? "ssh -G failed with status \(result.status)"))
            }
            return .success(ResolvedHost(output: result.output))
        } catch {
            return .failure(ResolveError(message: error.localizedDescription))
        }
    }
}
