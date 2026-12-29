import Foundation

/// The options the app can set for a server. Anything left nil comes from the rest of the ssh config.
public struct ServerSettings: Hashable, Sendable {
    /// Only for names made up in the app. A server that already has a name keeps its own address.
    public var hostName: String?
    public var user: String?
    public var port: Int?
    public var identityFile: String?
    /// True stops ssh offering every key in the agent.
    public var identitiesOnly: Bool?
    /// Lets ssh keep a key's passphrase in the Keychain. Only Apple's ssh knows this.
    public var useKeychain: Bool?
    /// "none" switches off a jump host set elsewhere.
    public var proxyJump: String?
    public var forwardAgent: Bool?
    public var compression: Bool?
    /// Seconds between keep-alive messages. Zero turns them off.
    public var keepAlive: Int?
    /// Lines someone added by hand. They're kept as they are.
    var extra: [String] = []

    public init(hostName: String? = nil, user: String? = nil, port: Int? = nil, identityFile: String? = nil,
                identitiesOnly: Bool? = nil, useKeychain: Bool? = nil, proxyJump: String? = nil, forwardAgent: Bool? = nil,
                compression: Bool? = nil, keepAlive: Int? = nil) {
        self.hostName = hostName; self.user = user; self.port = port; self.identityFile = identityFile
        self.identitiesOnly = identitiesOnly; self.useKeychain = useKeychain; self.proxyJump = proxyJump; self.forwardAgent = forwardAgent
        self.compression = compression; self.keepAlive = keepAlive
    }

    public var isEmpty: Bool { self == ServerSettings() }

    public mutating func keepExtraLines(from old: ServerSettings?) { extra = old?.extra ?? [] }

    /// Every value ends up in a config file, so nothing may break out of its line or mean something else to ssh.
    public func validate() throws {
        if let hostName { try Self.plain(InputCheck.host(hostName), "address") }
        if let user { try Self.plain(InputCheck.user(user), "username") }
        if let port, !(1...65535).contains(port) { throw InputError.invalidPort(String(port)) }
        if let identityFile { try Self.checkPath(identityFile) }
        if let proxyJump { try Self.checkJump(proxyJump) }
        if let keepAlive, !(0...86400).contains(keepAlive) { throw InputError.forbiddenCharacter("keep-alive time") }
    }

    /// ssh expands % and $ in some values, and treats # and * specially.
    @discardableResult private static func plain(_ text: String, _ what: String) throws -> String {
        guard !text.contains(where: { "%$#*?!,\"".contains($0) }) else { throw InputError.forbiddenCharacter(what) }
        return text
    }

    private static func checkPath(_ path: String) throws {
        guard !path.isEmpty else { throw InputError.empty("key file") }
        guard path.hasPrefix("/") || path.hasPrefix("~/") else { throw ResolveError(message: "Give the key's full path, starting with / or ~/.") }
        let scalars = path.unicodeScalars
        guard !path.contains(where: { "\"'\\".contains($0) }), !path.contains("${"),
              !scalars.contains(where: { [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }) else {
            throw InputError.forbiddenCharacter("key file")
        }
    }

    private static func checkJump(_ text: String) throws {
        if text == "none" { return }
        let hops = text.split(separator: ",", omittingEmptySubsequences: false)
        guard !hops.isEmpty else { throw InputError.empty("jump host") }
        for hop in hops {
            let target = try SSHTarget(quickConnect: String(hop))
            // quickConnect also accepts links and surrounding spaces, which ssh wouldn't take here.
            guard !hop.contains(" "), !hop.contains("/") else { throw InputError.forbiddenCharacter("jump host") }
            try plain(target.host, "jump host")
            if let user = target.user { try plain(user, "jump host") }
        }
    }

    // MARK: Reading and writing

    var lines: [String] {
        func yesNo(_ value: Bool) -> String { value ? "yes" : "no" }
        var lines: [String] = []
        if let hostName { lines.append("HostName \(hostName)") }
        if let user { lines.append("User \(Self.quoted(user))") }
        if let port { lines.append("Port \(port)") }
        // ssh expands %h and so on in this path, so a real percent sign is doubled.
        if let identityFile { lines.append("IdentityFile \(Self.quoted(identityFile.replacingOccurrences(of: "%", with: "%%")))") }
        if let identitiesOnly { lines.append("IdentitiesOnly \(yesNo(identitiesOnly))") }
        // Without the first line, an ssh from Homebrew would refuse to work with this file.
        if let useKeychain { lines += [Self.ignoreKeychain, "UseKeychain \(yesNo(useKeychain))"] }
        if let proxyJump { lines.append("ProxyJump \(proxyJump)") }
        if let forwardAgent { lines.append("ForwardAgent \(yesNo(forwardAgent))") }
        if let compression { lines.append("Compression \(yesNo(compression))") }
        if let keepAlive { lines.append("ServerAliveInterval \(keepAlive)") }
        return lines + extra
    }

    private static let ignoreKeychain = "IgnoreUnknown UseKeychain"

    static func quoted(_ text: String) -> String {
        guard text.contains(where: { " \t\\#=".contains($0) }) else { return text }
        return "\"" + text.replacingOccurrences(of: "\\", with: "\\\\") + "\""
    }

    /// Takes one line of the app's own file. Anything it doesn't know is kept for writing back.
    mutating func read(keyword: String, arguments: [String], raw: String) {
        let value = arguments.count == 1 ? arguments[0] : nil
        let flag: Bool? = value == "yes" ? true : value == "no" ? false : nil
        switch keyword {
        case "hostname" where value != nil: hostName = value
        case "user" where value != nil: user = value
        case "port" where value.flatMap(Int.init) != nil: port = value.flatMap(Int.init)
        case "identityfile" where value != nil && identityFile == nil: identityFile = value?.replacingOccurrences(of: "%%", with: "%")
        case "identitiesonly" where flag != nil: identitiesOnly = flag
        case "usekeychain" where flag != nil: useKeychain = flag
        case "ignoreunknown" where raw == Self.ignoreKeychain: break
        case "proxyjump" where value != nil: proxyJump = value
        case "forwardagent" where flag != nil: forwardAgent = flag
        case "compression" where flag != nil: compression = flag
        case "serveraliveinterval" where value.flatMap(Int.init) != nil: keepAlive = value.flatMap(Int.init)
        default: extra.append(raw)
        }
    }
}

/// The contents of sshine.conf.
public struct AppConfig: Hashable, Sendable {
    public struct Block: Hashable, Sendable {
        /// What someone would type after "ssh" to reach this server.
        public var names: [String]
        public var settings: ServerSettings
        public init(names: [String], settings: ServerSettings) { self.names = names; self.settings = settings }
    }

    public var blocks: [Block] = []
    /// True if there was no ~/.ssh/config before, so undoing removes the one the app made.
    var createdMainConfig = false

    public init(blocks: [Block] = []) { self.blocks = blocks }

    private static let createdNote = "# There was no ssh config before, so SSHine made one."

    public func settings(for name: String) -> ServerSettings? { blocks.first { $0.names.contains(name) }?.settings }

    /// Replaces whatever the names had before. Empty settings remove them.
    public mutating func set(_ settings: ServerSettings, for names: [String]) {
        for index in blocks.indices { blocks[index].names.removeAll(where: names.contains) }
        blocks.removeAll { $0.names.isEmpty }
        if !settings.isEmpty, !names.isEmpty { blocks.append(Block(names: names, settings: settings)) }
    }

    public var text: String {
        var text = """
        # SSHine writes this file, so your changes here may be lost.
        # To undo everything, open Settings in the app and choose Undo.

        """
        if createdMainConfig { text += Self.createdNote + "\n" }
        for block in blocks {
            text += "\nHost \(block.names.joined(separator: " "))\n" + block.settings.lines.map { "  \($0)\n" }.joined()
        }
        return text
    }

    public init(text: String) throws {
        for line in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            if line == Self.createdNote { createdMainConfig = true }
            guard let (keyword, arguments) = SSHConfigScanner.tokenise(line) else { continue }
            if keyword == "host" {
                blocks.append(Block(names: arguments, settings: ServerSettings()))
            } else if keyword == "match" || keyword == "include" || blocks.isEmpty {
                throw ResolveError(message: """
                sshine.conf was changed by hand, and SSHine can't keep the line “\(line.trimmingCharacters(in: .whitespaces))”. \
                Move that line to your own ssh config first.
                """)
            } else {
                blocks[blocks.count - 1].settings.read(
                    keyword: keyword, arguments: arguments, raw: line.trimmingCharacters(in: .whitespaces))
            }
        }
    }

    func validate() throws {
        for block in blocks {
            guard !block.names.isEmpty else { throw InputError.empty("server name") }
            for name in block.names where !SSHConfigScanner.isConcrete(name) || name.contains(where: { "%#,!".contains($0) }) {
                throw InputError.forbiddenCharacter("server name")
            }
            try block.settings.validate()
        }
    }
}
