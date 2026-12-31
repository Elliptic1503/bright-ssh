import Darwin
import Foundation

/// A private folder for sockets. macOS allows only 104 bytes for a socket path, so it stays short.
public enum SocketFolder {
    public static func prepare() throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0 else {
            throw FileChangeError.failed("find the temporary folder", String(cString: strerror(errno)))
        }
        let folder = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self) + "bssh"
        if mkdir(folder, 0o700) != 0, errno != EEXIST {
            throw FileChangeError.failed("create \(folder)", String(cString: strerror(errno)))
        }
        var info = stat()
        guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), chmod(folder, 0o700) == 0 else {
            throw FileChangeError.notYours(folder)
        }
        removeLeftovers(in: folder)
        return folder
    }

    /// ssh makes a pane's socket when the login has succeeded, and removes it when it ends.
    public static func contains(_ socket: String) -> Bool { access(socket, F_OK) == 0 }

    /// Names start with the process id of the app that made them, so a crash leaves nothing behind for long.
    private static func removeLeftovers(in folder: String) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
            guard let process = name.split(separator: "-").first.flatMap({ pid_t($0) }), process != getpid(),
                  kill(process, 0) != 0, errno == ESRCH else { continue }
            unlink(folder + "/" + name)
        }
    }
}

public enum PaneCommand {
    /// Each pane is its own connection. The private control socket is only there because ssh creates it
    /// at the moment the login succeeds, which nothing in the output could show reliably.
    public static func arguments(paths: SSHPaths, target: SSHTarget, socket: String) -> [String] {
        paths.arguments + ["-M", "-S", socket, "-o", "ControlPersist=no"] + target.arguments
    }
}

/// Why a pane's ssh stopped, worked out from its exit status and last lines.
public enum PaneEnding: Hashable, Sendable {
    /// The shell ended normally after a login.
    case finished
    case loginRefused(user: String)
    /// The agent offered so many keys that the server hung up before trying the right one.
    case tooManyKeys
    case hostKeyChanged
    case hostKeyNotAccepted
    /// ssh's own last message, if it gave one.
    case failed(String?)
    case disconnected(String?)

    public init(status: Int32?, loggedIn: Bool, lines: [String], user: String, host: String) {
        let lines = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.suffix(40)
        let messages = lines.filter { line in
            ["ssh: ", "Connection ", "client_loop: ", "Timeout, server ", "Received disconnect", "kex_exchange_identification: ", "Read from "]
                .contains { line.hasPrefix($0) }
        }
        // ssh ends with "Connection to host closed." whatever the reason was, so that one says nothing.
        let message = messages.last { !($0.hasPrefix("Connection to ") && $0.hasSuffix(" closed.")) }
        if loggedIn {
            // This one often follows the prompt, on the same line.
            let wasClosed = lines.contains { $0.contains("Connection to ") && $0.hasSuffix(" closed by remote host.") }
            self = status == 255 || status == nil ? .disconnected(wasClosed ? "The server closed it." : message) : .finished
        } else if lines.contains(where: { $0.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") }) {
            self = .hostKeyChanged
        } else if lines.contains("Host key verification failed.") {
            self = .hostKeyNotAccepted
        } else if lines.contains(where: { $0.contains("Too many authentication failures") }) {
            self = .tooManyKeys
        } else if lines.contains(where: { $0.hasPrefix("\(user)@\(host): Permission denied (") }) {
            // The full name matters: a jump host's refusal isn't about this server's username.
            self = .loginRefused(user: user)
        } else if let explanation = NothingInCommon.explanation(in: lines) {
            self = .failed(explanation)
        } else {
            self = .failed(message ?? lines.last { $0.contains("Permission denied") })
        }
    }
}
