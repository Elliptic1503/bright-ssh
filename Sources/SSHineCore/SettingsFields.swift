import Foundation

/// What's typed in the inspector for one server. Empty fields leave a value to the rest of the ssh config.
public struct SettingsFields: Hashable, Sendable {
    public var user = "", port = "", key = "", jump = ""
    public var onlyThisKey = false
    public var useKeychain: Bool?, forwardAgent: Bool?, compression: Bool?
    public var keepAlive: Int?

    public init(_ settings: ServerSettings?, target: SSHTarget) {
        // A user or port typed for a new server becomes a setting, so plain ssh gets there as well.
        user = settings?.user ?? target.user ?? ""
        port = (settings?.port ?? target.port).map(String.init) ?? ""
        key = settings?.identityFile ?? ""
        jump = settings?.proxyJump ?? ""
        onlyThisKey = settings?.identitiesOnly ?? false
        useKeychain = settings?.useKeychain
        forwardAgent = settings?.forwardAgent
        compression = settings?.compression
        keepAlive = settings?.keepAlive
    }

    public init(_ server: Server) { self.init(server.settings, target: server.target) }

    /// Checks everything that can be checked without asking ssh.
    public func settings(for server: Server, fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) throws -> ServerSettings {
        func text(_ field: String) -> String? {
            let field = field.trimmingCharacters(in: .whitespaces)
            return field.isEmpty ? nil : field
        }
        let settings = ServerSettings(
            user: text(user), port: try text(port).map(InputCheck.port), identityFile: text(key).map { ($0 as NSString).abbreviatingWithTildeInPath },
            identitiesOnly: onlyThisKey ? true : nil, useKeychain: useKeychain, proxyJump: text(jump), forwardAgent: forwardAgent,
            compression: compression, keepAlive: keepAlive)
        try settings.validate()
        if let path = settings.identityFile, !fileExists((path as NSString).expandingTildeInPath) { throw ResolveError(message: "There's no key at \(path).") }
        if let jump = settings.proxyJump, server.configNames.contains(jump) { throw ResolveError(message: "A server can't be its own jump host.") }
        return settings
    }
}

/// Where the value of a setting comes from.
public enum SettingSource: Hashable, Sendable { case app, config, standard }

/// The settings of a server without the app's own, and those of a server that nothing is set for. What ssh prints
/// doesn't say where a value came from, but the difference between the two does.
public struct SettingOrigins: Hashable, Sendable {
    public let inherited: ResolvedHost, standard: ResolvedHost

    public init(inherited: ResolvedHost, standard: ResolvedHost) { self.inherited = inherited; self.standard = standard }

    /// `key` is in lower case, as ssh prints it. The same value as the default counts as the default.
    public func source(of key: String, isSetHere: Bool) -> SettingSource {
        isSetHere ? .app : inherited.values[key] == standard.values[key] ? .standard : .config
    }
}

extension SharedConfig {
    /// Nil if ssh can't read the config.
    public func origins(for target: SSHTarget) async -> SettingOrigins? {
        async let inherited = inherited(for: target), standard = standard(for: target)
        guard let inherited = await inherited, let standard = await standard else { return nil }
        return SettingOrigins(inherited: inherited, standard: standard)
    }
}
