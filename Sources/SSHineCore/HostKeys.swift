import Foundation

public struct ServerKey: Hashable, Sendable {
    public let type: String
    public let key: String
    public init(type: String, key: String) { self.type = type; self.key = key }
    public var fingerprint: String { HostKeyFingerprint.sha256(base64Key: key) ?? "Unreadable key" }
}

public enum HostKeyComparison: Hashable, Sendable {
    case matches(ServerKey)
    /// The server now has a different key of a type we already know. This is the dangerous case.
    case changed(old: [ServerKey], new: ServerKey)
    /// We know this server, but not with this type of key.
    case differentType(known: [ServerKey], new: ServerKey)
    case revoked(ServerKey)
    /// Trusted through a certificate authority, so there's no stored key to compare.
    case certificateAuthority(new: ServerKey)
    case unknownServer(new: ServerKey)

    public static func compare(stored: [KnownHostEntry], offered: ServerKey) -> HostKeyComparison {
        if stored.contains(where: { $0.marker == .revoked && $0.key == offered.key }) { return .revoked(offered) }
        let plain = stored.filter { $0.marker == nil }
        if plain.contains(where: { $0.keyType == offered.type && $0.key == offered.key }) { return .matches(offered) }
        let known = plain.map { ServerKey(type: $0.keyType, key: $0.key) }.removingDuplicates()
        let sameType = known.filter { $0.type == offered.type }
        if !sameType.isEmpty { return .changed(old: sameType, new: offered) }
        if !known.isEmpty { return .differentType(known: known, new: offered) }
        if stored.contains(where: { $0.marker == .certAuthority }) { return .certificateAuthority(new: offered) }
        return .unknownServer(new: offered)
    }
}

public struct HostKeyTool: Sendable {
    let paths: SSHPaths
    let environment: [String: String]?
    public init(paths: SSHPaths, environment: [String: String]? = nil) { self.paths = paths; self.environment = environment }

    /// Line numbers that ssh-keygen says match a name, including hashed lines.
    public func lines(matching name: String, in file: String) async -> Set<Int> {
        guard (try? InputCheck.host(name)) != nil,
              let result = try? await ToolRunner.run(SSHPaths.sshKeygen, ["-F", name, "-f", file]) else { return [] }
        return Set(result.output.split(whereSeparator: \.isNewline).compactMap { line in
            guard line.hasPrefix("# Host "), let range = line.range(of: " found: line ", options: .backwards) else { return nil }
            return Int(line[range.upperBound...].prefix { $0.isNumber })
        })
    }

    /// Removes every key stored for a name. ssh-keygen keeps the previous file as known_hosts.old.
    public func removeKeys(for name: String, in file: String) async throws {
        try InputCheck.host(name)
        let result = try await ToolRunner.run(SSHPaths.sshKeygen, ["-R", name, "-f", file])
        guard result.succeeded, !result.errors.contains("not found in") else {
            throw ResolveError(message: result.errors.split(whereSeparator: \.isNewline).first.map(String.init)
                ?? "ssh-keygen couldn't remove the key.")
        }
    }

    /// Removes the stored keys for every name this server is known by.
    public func removeKeys(of server: Server) async throws {
        let original = FileManager.default.contents(atPath: paths.knownHosts)
        var removed = 0, lastError: (any Error)?
        for name in CatalogLoader.lookupNames(server) {
            // Several names can share one line, so a later name may already be gone.
            do { try await removeKeys(for: name, in: paths.knownHosts); removed += 1 } catch { lastError = error }
        }
        if removed == 0, let lastError { throw lastError }
        // ssh-keygen backs up before each name, so after several the backup would already lack some keys.
        if removed > 1, let original {
            let backup = URL(fileURLWithPath: paths.knownHosts + ".old")
            try original.write(to: backup, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        }
    }

    /// Asks a server for its current key without logging in or changing known_hosts.
    public func currentKey(of server: Server) async throws -> ServerKey {
        let algorithms = await keyAlgorithms(preferring: server.keys.filter { $0.marker == nil }.map(\.keyType))
        let (offered, result) = try await visit(server, ["-o", "HostKeyAlgorithms=\(algorithms)"])
        if let offered { return offered }
        let lines = result.errors.split(whereSeparator: \.isNewline)
        throw ResolveError(message: result.timedOut ? "The server didn't answer in time."
            : NothingInCommon.explanation(in: lines) ?? lines.last.map(String.init) ?? "The server didn't send a host key.")
    }

    /// Asks a server which keys it would take for a login, and works out which one to make for it.
    /// `asksServer` is false if it's better left alone.
    public func keyChoice(for server: Server, asksServer: Bool = true) async -> KeyChoice {
        async let known = ToolRunner.run(SSHPaths.ssh, ["-Q", "key"])
        // Someone in between could shorten the list, but all they'd get is a key of another kind.
        let visit = asksServer ? try? await visit(server, ["-v"]) : nil
        let types = (try? await known)?.output.split(whereSeparator: \.isNewline) ?? []
        return KeyChoice(accepted: visit.flatMap { $0.offered == nil ? nil : KeyChoice.accepted(log: $0.result.errors) },
                         macMakesPostQuantum: types.contains(Substring(KeyType.postQuantum.name)))
    }

    /// Connects without logging in.
    ///
    /// ssh records the server's key in an empty temporary file. It sends no key or password, and
    /// because ssh makes the connection, jump hosts and Match rules still apply.
    private func visit(_ server: Server, _ options: [String]) async throws -> (offered: ServerKey?, result: ToolResult) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sshine-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "offered").path

        // Only the config: the known_hosts file is replaced below.
        let base = server.resolved?.indirectRoute != nil ? Array(try paths.unattendedArguments(writingConfigTo: folder.appending(path: "config").path).prefix(2))
            : paths.isOverride ? Array(paths.arguments.prefix(2)) : []
        let result = try await ToolRunner.run(SSHPaths.ssh, base + options + [
            "-T", "-o", "UserKnownHostsFile=\"\(file)\"", "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "KnownHostsCommand=none", "-o", "StrictHostKeyChecking=accept-new", "-o", "HashKnownHosts=no",
            "-o", "UpdateHostKeys=no", "-o", "VerifyHostKeyDNS=no",
            "-o", "PreferredAuthentications=none", "-o", "PubkeyAuthentication=no", "-o", "BatchMode=yes",
            "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ClearAllForwardings=yes",
            "-o", "PermitLocalCommand=no", "-o", "RemoteCommand=none", "-o", "ConnectTimeout=10",
        ] + server.target.arguments + ["exit"], environment: environment, timeout: 25)

        let offered = FileManager.default.contents(atPath: file).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return (KnownHostsParser.parse(offered, file: file).first.map { ServerKey(type: $0.keyType, key: $0.key) }, result)
    }

    /// Puts the types we already know first, so the answer can be compared like for like.
    private func keyAlgorithms(preferring types: [String]) async -> String {
        let listed = try? await ToolRunner.run(SSHPaths.ssh, ["-Q", "HostKeyAlgorithms"])
        let supported = (listed?.output ?? "").split(whereSeparator: \.isNewline).map(String.init).filter { !$0.contains("-cert-") }
        let known = types.flatMap { $0 == "ssh-rsa" ? ["rsa-sha2-512", "rsa-sha2-256"] : [$0] }
        let ordered = (known.filter(supported.contains) + supported).removingDuplicates()
        return ordered.isEmpty ? "ssh-ed25519" : ordered.joined(separator: ",")
    }
}
