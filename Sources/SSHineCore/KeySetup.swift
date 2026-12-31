import Foundation

/// A key pair in the ssh folder. The app only ever reads the public half.
public struct KeyFile: Hashable, Identifiable, Sendable {
    /// Of the private half.
    public let path: String
    /// As ssh writes it, such as "ssh-ed25519".
    public let algorithm: String
    public let fingerprint: String

    public var id: String { path }
    public var name: String { (path as NSString).lastPathComponent }
    /// For people.
    public var type: String { HostKeyFingerprint.displayName(forKeyType: algorithm) }
}

/// A program for a terminal, so that whatever it asks is answered there and the app never has to keep it.
public struct TerminalCommand: Hashable, Sendable {
    public let executable: String
    public let arguments: [String]
    public let folder: String
    /// On top of the usual environment.
    public let environment: [String: String]
}

/// Makes a key, puts it on a server, and proves that it works. ssh's own tools do all of it, and nothing but
/// the account's authorized_keys file changes on the server.
public struct KeySetup: Sendable {
    let paths: SSHPaths
    public init(paths: SSHPaths) { self.paths = paths }

    public static let copyTool = "/usr/bin/ssh-copy-id"
    /// Ctrl-C. ssh-copy-id then deletes its scratch folder in ~/.ssh, which it doesn't if its terminal just closes.
    public static let interrupt = "\u{3}"

    // MARK: Keys

    /// The key pairs in the ssh folder, by name.
    public var keys: [KeyFile] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.folder)) ?? []
        return names.filter { $0.hasSuffix(".pub") && !$0.hasSuffix("-cert.pub") }.map { String($0.dropLast(4)) }
            .filter { Self.isPlain($0) }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.compactMap(key(named:))
    }

    public func key(named name: String) -> KeyFile? {
        let path = paths.folder + "/" + name
        guard FileManager.default.fileExists(atPath: path), let data = try? SafeFile.read(path + ".pub"), data.count < 65536 else { return nil }
        let parts = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count >= 2, let fingerprint = HostKeyFingerprint.sha256(base64Key: parts[1]) else { return nil }
        return KeyFile(path: path, algorithm: parts[0], fingerprint: fingerprint)
    }

    /// ssh-copy-id puts the name inside a line of shell, so it can't be just anything.
    static func isPlain(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 100 && !name.hasPrefix("-") && !name.hasPrefix(".")
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-@+".contains($0)) }
    }

    /// Files that mean something else in this folder.
    private static let reserved: Set<String> = ["config", "known_hosts", "known_hosts2", "authorized_keys", "authorized_keys2", "environment", "rc", "sshine.conf"]

    /// The name ssh tries by itself, if it's still free.
    public func suggestedName(for server: String, type: KeyType) -> String {
        let plain = String(server.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" }.prefix(40))
        let first = type.fileName, names = [first, "\(first)_\(plain)"] + (2..<100).map { "\(first)_\(plain)_\($0)" }
        return names.first { (try? check(newName: $0)) != nil } ?? names[1]
    }

    /// Never the name of something that's there, not even of half a pair.
    public func check(newName name: String) throws {
        guard Self.isPlain(name), !name.hasSuffix(".pub") else { throw ResolveError(message: "Use letters, digits, dots, dashes and underscores for the name of a key.") }
        guard !Self.reserved.contains(name.lowercased()) else { throw ResolveError(message: "ssh uses “\(name)” for something else.") }
        var info = stat()
        for file in [name, name + ".pub"] where lstat(paths.folder + "/" + file, &info) == 0 {
            throw ResolveError(message: "There's already a file called \(file) in your ssh folder, and SSHine never replaces a key.")
        }
    }

    /// True if the key needs a passphrase. ssh-keygen finds out by trying an empty one.
    public func isLocked(_ key: KeyFile) async -> Bool {
        (try? await ToolRunner.run(SSHPaths.sshKeygen, ["-y", "-P", "", "-f", key.path], timeout: 5))?.succeeded != true
    }

    // MARK: Commands

    /// Asks for a passphrase in the terminal if one is wanted.
    public func creation(named name: String, type: KeyType, asksForPassphrase: Bool) throws -> TerminalCommand {
        try check(newName: name)
        if !FileManager.default.fileExists(atPath: paths.folder) {
            try FileManager.default.createDirectory(atPath: paths.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        // Without a comment ssh-keygen would add this Mac's name and username, and every server would get to see them.
        return TerminalCommand(executable: SSHPaths.sshKeygen, arguments: type.arguments + ["-C", name, "-f", name] + (asksForPassphrase ? [] : ["-N", ""]),
                               folder: paths.folder, environment: [:])
    }

    /// `socket` is a connection that's logged in already. Without one, ssh asks for the password in the terminal.
    public func installation(of key: KeyFile, on target: SSHTarget, over socket: String?, path: String?) throws -> TerminalCommand {
        guard Self.isPlain(key.name) else { throw InputError.forbiddenCharacter("name of the key") }
        // The proof has shown that the key isn't there yet, so ssh-copy-id doesn't have to try it as well.
        var arguments = ["-f", "-i", key.name + ".pub"] + paths.arguments + SSHPaths.quiet
        if let socket { arguments += ["-o", "ControlPath=\(socket)", "-o", "ControlMaster=no", "-o", "ProxyCommand=/usr/bin/false"] }
        if let port = target.port { arguments += ["-p", String(port)] }
        // It doesn't know "--", but neither name can start with a dash.
        arguments.append((target.user.map { $0 + "@" } ?? "") + target.host)
        // It runs whichever ssh comes first.
        var environment = ["PATH": "/usr/bin:/bin" + (path.map { ":" + $0 } ?? "")]
        if paths.isOverride {
            // It keeps its notes in ~/.ssh, which a test has to stay away from.
            let home = paths.folder + "/sshine-home"
            try FileManager.default.createDirectory(atPath: home + "/.ssh", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            environment["HOME"] = home
        }
        return TerminalCommand(executable: Self.copyTool, arguments: arguments, folder: (key.path as NSString).deletingLastPathComponent, environment: environment)
    }

    /// Logs in with this key and nothing else. Only a passphrase can be asked for. ssh writes what it does to `log`.
    public func proof(of key: KeyFile, on target: SSHTarget, log: String, keepsPassphrase: Bool) -> TerminalCommand {
        TerminalCommand(executable: SSHPaths.ssh, arguments: paths.arguments + SSHPaths.quiet + [
            "-S", "none", "-o", "ControlMaster=no", "-o", "PreferredAuthentications=publickey",
            // Keys from the config are still tried, but only after this one, and the log says which one it was.
            "-o", "IdentitiesOnly=yes", "-i", key.path.replacingOccurrences(of: "%", with: "%%"),
            "-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no", "-o", "ConnectTimeout=15", "-o", "ConnectionAttempts=1",
            "-E", log, "-o", "LogLevel=DEBUG1",
        ] + (keepsPassphrase ? ["-o", "UseKeychain=yes"] : []) + target.arguments + ["exit"], folder: NSHomeDirectory(), environment: [:])
    }
}

/// What a try with one key has shown.
public enum KeyProof: Hashable, Sendable {
    case works
    /// The server let someone in, but with a different key.
    case otherKey
    case refused
    case failed(LoginProblem)

    /// `log` is what ssh wrote. Lines that quote the server start differently, so it can't pretend anything here.
    public init(log: String, status: Int32?, key: KeyFile) {
        let lines = log.split(whereSeparator: \.isNewline)
        let accepted = lines.last { $0.hasPrefix("debug1: Server accepts key: ") }
        if lines.contains(where: { $0.hasPrefix("Authenticated to ") && $0.hasSuffix("using \"publickey\".") }) {
            self = accepted?.split(separator: " ").contains(Substring(key.fingerprint)) == true ? .works : .otherKey
        } else {
            let problem = LoginProblem(errors: log, status: status ?? 255)
            if case .refused = problem { self = .refused } else { self = .failed(problem) }
        }
    }
}
