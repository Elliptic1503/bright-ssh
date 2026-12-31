import Foundation

/// Hostnames, usernames and ports come from files, servers and the keyboard,
/// so everything is checked here before it can reach an ssh argument.
public enum InputError: Error, Equatable, LocalizedError {
    case empty(String)
    case leadingDash(String)
    case forbiddenCharacter(String)
    case invalidPort(String)

    public var errorDescription: String? {
        switch self {
        case .empty(let what): "The \(what) is empty."
        case .leadingDash(let what): "The \(what) can't start with a dash."
        case .forbiddenCharacter(let what): "The \(what) contains a character that isn't allowed."
        case .invalidPort(let text): "“\(text)” isn't a port. Use a number from 1 to 65535."
        }
    }
}

public enum InputCheck {
    /// The same characters OpenSSH refuses in a hostname given on the command line.
    private static let forbiddenInHost = Set("'`\"$\\;&<>|(){}")
    private static let forbiddenInUser = Set("'`\";&<>|(){}")

    private static func isControlOrSpace(_ character: Character) -> Bool {
        character.isWhitespace || character.unicodeScalars.contains {
            // Includes invisible and direction-changing characters, which could disguise a name.
            $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
        }
    }

    @discardableResult
    public static func host(_ text: String) throws -> String {
        guard !text.isEmpty else { throw InputError.empty("host name") }
        guard !text.hasPrefix("-") else { throw InputError.leadingDash("host name") }
        guard !text.contains(where: { forbiddenInHost.contains($0) || isControlOrSpace($0) }) else {
            throw InputError.forbiddenCharacter("host name")
        }
        return text
    }

    @discardableResult
    public static func user(_ text: String) throws -> String {
        guard !text.isEmpty else { throw InputError.empty("username") }
        guard !text.hasPrefix("-") else { throw InputError.leadingDash("username") }
        guard !text.hasSuffix("\\"),
              !text.contains(where: { forbiddenInUser.contains($0) || isControlOrSpace($0) }) else {
            throw InputError.forbiddenCharacter("username")
        }
        return text
    }

    public static func port(_ text: String) throws -> Int {
        guard text.allSatisfy({ $0.isASCII && $0.isNumber }), let port = Int(text), (1...65535).contains(port) else {
            throw InputError.invalidPort(text)
        }
        return port
    }
}

/// What to hand to ssh: a name, plus a user or port only where ssh wouldn't
/// find them in the config by itself.
public struct SSHTarget: Hashable, Codable, Sendable {
    public let host: String
    public let user: String?
    public let port: Int?

    public init(host: String, user: String? = nil, port: Int? = nil) throws {
        self.host = try InputCheck.host(host)
        self.user = try user.map(InputCheck.user)
        if let port, !(1...65535).contains(port) { throw InputError.invalidPort(String(port)) }
        self.port = port
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            host: values.decode(String.self, forKey: .host),
            user: values.decodeIfPresent(String.self, forKey: .user),
            port: values.decodeIfPresent(Int.self, forKey: .port)
        )
    }

    /// Accepts user@host:port, host, [IPv6]:port, a bare IPv6 address, and ssh:// links.
    public init(quickConnect text: String) throws {
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.lowercased().hasPrefix("ssh://") {
            rest.removeFirst("ssh://".count)
            while rest.hasSuffix("/") { rest.removeLast() }
        } else if rest.hasPrefix("ssh ") {
            rest = String(rest.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        }

        var user: String?
        if let at = rest.lastIndex(of: "@") {
            user = String(rest[..<at])
            rest = String(rest[rest.index(after: at)...])
        }

        var host = rest
        var port: Int?
        if rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
            host = String(rest[rest.index(after: rest.startIndex)..<close])
            let tail = rest[rest.index(after: close)...]
            if tail.hasPrefix(":") {
                port = try InputCheck.port(String(tail.dropFirst()))
            } else if !tail.isEmpty {
                throw InputError.forbiddenCharacter("host name")
            }
        } else if let colon = rest.firstIndex(of: ":"), colon == rest.lastIndex(of: ":") {
            host = String(rest[..<colon])
            port = try InputCheck.port(String(rest[rest.index(after: colon)...]))
        }
        guard !host.contains(where: { "[]".contains($0) }) else { throw InputError.forbiddenCharacter("host name") }
        try self.init(host: host, user: user, port: port)
    }

    /// The same server, whoever logs in.
    public var withoutUser: SSHTarget { (try? SSHTarget(host: host, port: port)) ?? self }

    /// The arguments that select this target. "--" stops anything after it being read as an option.
    public var arguments: [String] {
        var arguments: [String] = []
        if let port { arguments += ["-p", String(port)] }
        if let user { arguments += ["-l", user] }
        return arguments + ["--", host]
    }

    public var display: String {
        let name = port.map { HostToken(host: host, port: $0).text } ?? host
        return user.map { "\($0)@\(name)" } ?? name
    }
}
