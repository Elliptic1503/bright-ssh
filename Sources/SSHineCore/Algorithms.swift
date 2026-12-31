import Foundation

/// How a connection agreed on its secret. Quantum computers may undo the older ways one day, and then whatever was
/// recorded until that day can be read.
public struct KeyExchange: Hashable, Sendable {
    /// As ssh calls it, such as "mlkem768x25519-sha256".
    public let name: String

    /// Nil for one that came after this app.
    public var isPostQuantum: Bool? {
        if ["mlkem", "sntrup"].contains(where: name.hasPrefix) { return true }
        return ["curve25519-", "ecdh-sha2-", "diffie-hellman-"].contains(where: name.hasPrefix) ? false : nil
    }

    /// Reads what "ssh -O conninfo" prints.
    init?(connectionInfo: String) {
        // The server's own version text is in there too, so nothing but a line feed ends a line.
        let start = Array("  kexalgorithm ".utf8)
        guard var line = connectionInfo.utf8.split(separator: 10).first(where: { $0.starts(with: start) }) else { return nil }
        // Without a terminal, ssh puts a carriage return at the end.
        if line.last == 13 { line.removeLast() }
        name = String(decoding: line.dropFirst(start.count), as: UTF8.self)
        guard !name.isEmpty, name.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
    }

    /// Asks the ssh behind a control socket, which doesn't trouble the server. Before OpenSSH 10.3 there's no answer.
    public static func of(_ socket: String) async -> KeyExchange? {
        // The name isn't used, but ssh insists on one. -F keeps it from reading any config.
        let result = try? await ToolRunner.run(SSHPaths.ssh, ["-F", "/dev/null", "-S", socket, "-O", "conninfo", "--", "none"], timeout: 3)
        return result.flatMap { $0.succeeded ? KeyExchange(connectionInfo: $0.output) : nil }
    }
}

/// The kinds of key the app makes.
public enum KeyType: Sendable {
    /// ML-DSA and Ed25519 in one, so breaking either isn't enough.
    case postQuantum
    /// Every server takes it, and it should last a little longer than Ed25519.
    case p384
    /// For servers set up to take no other.
    case ed25519

    /// As ssh and servers write it.
    public var name: String {
        switch self {
        case .postQuantum: "ssh-mldsa44-ed25519"
        case .p384: "ecdsa-sha2-nistp384"
        case .ed25519: "ssh-ed25519"
        }
    }

    /// ssh tries these by itself.
    var fileName: String {
        switch self {
        case .postQuantum: "id_mldsa44_ed25519"
        case .p384: "id_ecdsa"
        case .ed25519: "id_ed25519"
        }
    }

    /// For ssh-keygen.
    var arguments: [String] {
        switch self {
        case .postQuantum: ["-t", "mldsa44-ed25519"]
        case .p384: ["-t", "ecdsa", "-b", "384"]
        case .ed25519: ["-t", "ed25519"]
        }
    }
}

/// The best kind of key for a server, and what it depended on.
public struct KeyChoice: Hashable, Sendable {
    /// Nil if the server couldn't be asked.
    public let serverTakesPostQuantum: Bool?
    public let macMakesPostQuantum: Bool
    public let type: KeyType

    /// `accepted` is nil if the server couldn't be asked, and empty if it didn't say.
    init(accepted: Set<String>?, macMakesPostQuantum: Bool) {
        self.macMakesPostQuantum = macMakesPostQuantum
        serverTakesPostQuantum = accepted?.contains(KeyType.postQuantum.name)
        let accepted = accepted ?? []
        type = if macMakesPostQuantum, accepted.contains(KeyType.postQuantum.name) { .postQuantum }
            // Old servers only mention RSA in their list but take P-384 too. One that names Ed25519 names them all.
            else if accepted.contains(KeyType.ed25519.name), !accepted.contains(KeyType.p384.name) { .ed25519 }
            else { .p384 }
    }

    /// Finds the server's list in what "ssh -v" writes.
    static func accepted(log: String) -> Set<String> {
        // A jump host's ssh writes to the same log, but it's done before the server itself has said anything.
        let lines = log.split(whereSeparator: \.isNewline)
        let own = lines.lastIndex { $0.hasPrefix("debug1: Remote protocol version ") }.map { lines[$0...] } ?? []
        let mark = ": server-sig-algs=<"
        guard let line = own.last(where: { $0.hasPrefix("debug1: ") && $0.contains(mark) }), let start = line.range(of: mark)?.upperBound else { return [] }
        return Set(line[start...].prefix { $0 != ">" }.split(separator: ",").map(String.init))
    }
}

/// ssh and the server have no way of doing something in common. One of them is too old for the other, and as ssh drops
/// old methods with every few versions, that's nearly always the server.
enum NothingInCommon {
    static func explanation(in lines: some BidirectionalCollection<some StringProtocol>) -> String? {
        guard let line = lines.last(where: { $0.hasPrefix("Unable to negotiate with ") }), let start = line.range(of: ": no matching ")?.upperBound,
              let end = line.range(of: " found", range: start..<line.endIndex)?.lowerBound else { return nil }
        // ssh doesn't know the address of a server behind a jump host. If it names one, it's the jump host's.
        let isJumpHost = !line.contains(" with UNKNOWN port ") && lines.contains { $0.hasPrefix("Connection closed by UNKNOWN port ") }
        return "\(isJumpHost ? "The jump host" : "The server") and this Mac's ssh have no \(line[start..<end]) in common. "
            + "The ssh on \(isJumpHost ? "the jump host" : "the server") is probably too old and needs an update."
    }
}
