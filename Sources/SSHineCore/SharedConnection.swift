import Foundation

/// Why the app couldn't log in by itself.
public enum LoginProblem: Error, Hashable, Codable, Sendable {
    /// `login` is the user and host ssh named, which may be a jump host's.
    case refused(login: String)
    case tooManyKeys
    case hostKeyChanged
    case hostKeyUnknown
    /// Anything that may be better next time, such as a server that's switched off.
    case failed(String)

    /// Both happen after a login that worked.
    static let lost = LoginProblem.failed("The connection was lost."), silent = LoginProblem.failed("The server stopped answering.")

    /// Trying again without a person would only repeat the failure, and get this Mac banned.
    public var needsUser: Bool { if case .failed = self { false } else { true } }

    /// The jump host was reached but couldn't get through to the server behind it.
    var saysOffline: Bool {
        guard case .failed(let message) = self else { return false }
        return message.contains("open failed: connect failed: ") && !message.contains("Name or service not known")
    }

    public var explanation: String {
        switch self {
        case .refused(let login): "The login as \(login) was refused, so SSHine won't try again until you ask it to."
        case .tooManyKeys: "The server hung up because ssh offered too many keys. Choose one key for it in its settings, then try again."
        case .hostKeyChanged: "The server's key has changed or was revoked, so ssh refused to connect."
        case .hostKeyUnknown: "This Mac doesn't know the server's key yet. Connect in a terminal once, check the key, then try again."
        case .failed(let message): (self == .lost || self == .silent ? message : "Couldn't log in: \(message)") + (message.hasSuffix(".") ? "" : ".")
        }
    }

    /// Reads ssh's messages. A server's banner can be among them, but the most it can do is stop checks of that server.
    init(errors: String, status: Int32 = 255, timedOut: Bool = false) {
        let lines = errors.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("debug") }.map { InputCheck.printable($0, limit: 300) }
        if lines.contains(where: { $0.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") || $0.contains("REVOKED HOST KEY") }) {
            self = .hostKeyChanged
        } else if lines.contains(where: { $0.contains("Host key verification failed") }) {
            self = .hostKeyUnknown
        } else if lines.contains(where: { $0.contains("Too many authentication failures") }) {
            self = .tooManyKeys
        } else if let range = lines.lazy.compactMap({ line in line.range(of: ": Permission denied (").map { line[..<$0.lowerBound] } }).first {
            self = .refused(login: String(range))
        } else if let explanation = NothingInCommon.explanation(in: lines) {
            // Not for a person to put right here, and once the server is up to date it works by itself.
            self = .failed(explanation)
        } else if timedOut {
            self = .failed("The server didn't answer in time.")
        } else {
            // With a jump host, the lines after the real reason only say that the connection to it closed.
            let consequences = ["Connection closed by UNKNOWN", "stdio forwarding failed", "kex_exchange_identification: ", "Authenticated to "]
            let reason = lines.last { line in !consequences.contains { line.hasPrefix($0) } }
            self = .failed(reason ?? lines.last ?? "ssh ended with status \(status) and gave no reason.")
        }
    }
}

extension InputCheck {
    /// Text from a server, safe to show on one line.
    static func printable(_ text: some StringProtocol, limit: Int) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.lazy.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
        }.prefix(limit)))
    }
}

/// One background connection per server, which login checks, dashboards and file transfers share.
/// Terminals never use it, so closing one can't break the other.
///
/// ssh does the work: it logs in, moves to the background, and leaves by itself once nobody has used
/// the connection for a minute. That holds even if the app crashes.
public actor ConnectionPool {
    /// Returns a way to read the saved password, or nil if there is none.
    public typealias Passwords = @Sendable (PasswordAccount) -> (@Sendable () -> String?)?

    private struct Connection { let socket: String; let endpoint: Endpoint? }

    private let paths: SSHPaths
    private let environment: @Sendable () async -> [String: String]?
    private let newSocket: @Sendable () async -> String
    private let askpass: AskpassServer?
    private let passwords: Passwords
    private let contacts: ContactLog?
    private let idleSeconds: Int

    private var connections: [SSHTarget: Connection] = [:]
    private var opening: [SSHTarget: Task<Connection, any Error>] = [:]
    /// Servers that turned us away. They're left alone until someone asks to try again.
    private var stopped: [SSHTarget: LoginProblem]
    private let stops: AsyncStream<[SSHTarget: LoginProblem]>.Continuation
    public nonisolated let stopUpdates: AsyncStream<[SSHTarget: LoginProblem]>
    private let exchanges: AsyncStream<(SSHTarget, KeyExchange)>.Continuation
    /// How each new connection agreed on its secret, if this Mac's ssh can tell.
    public nonisolated let keyExchanges: AsyncStream<(SSHTarget, KeyExchange)>

    public init(paths: SSHPaths, stopped: [SSHTarget: LoginProblem] = [:], askpass: AskpassServer? = nil, contacts: ContactLog? = nil,
                idleSeconds: Int = 60, environment: @escaping @Sendable () async -> [String: String]? = { nil },
                newSocket: @escaping @Sendable () async -> String, passwords: @escaping Passwords = { _ in nil }) {
        self.paths = paths
        self.stopped = stopped
        self.askpass = askpass
        self.contacts = contacts
        self.idleSeconds = idleSeconds
        self.environment = environment
        self.newSocket = newSocket
        self.passwords = passwords
        (stopUpdates, stops) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        (keyExchanges, exchanges) = AsyncStream.makeStream()
    }

    // MARK: Using a connection

    /// Runs a script in a plain sh on the server. The script goes in through standard input, so no shell
    /// ever has to unpick it from a command line.
    public func run(_ script: String, on target: SSHTarget, timeout: TimeInterval = 60) async throws -> String {
        for isLastTry in [false, true] {
            let connection = try await connect(to: target)
            let result = try await ToolRunner.run(
                SSHPaths.ssh, arguments(for: connection, target) + ["exec /bin/sh"],
                // The last line ends the shell even if something keeps its input open.
                environment: await environment(), input: script + "\nexit\n", timeout: timeout)
            try Task.checkCancellation()
            if result.status != 255, !result.timedOut {
                heard(connection)
                return result.output
            }
            await close(target)
            // The connection may have closed itself just before we used it. That's no reason to report a failure.
            if isLastTry || result.timedOut { throw LoginProblem(errors: result.errors, status: result.status, timedOut: result.timedOut) }
        }
        fatalError("The loop always returns or throws")
    }

    /// Starts a plain sh that stays open.
    public func startShell(on target: SSHTarget) async throws -> RemoteShell {
        let connection = try await connect(to: target), contacts = contacts
        return try RemoteShell(arguments: arguments(for: connection, target) + ["exec /bin/sh"], environment: await environment()) {
            if let endpoint = connection.endpoint { contacts?.note(endpoint) }
        }
    }

    /// Opens the server's files. It has its own channel on the shared connection, and stays until it's stopped.
    public func openFiles(on target: SSHTarget) async throws -> SFTPSession {
        for isLastTry in [false, true] {
            let connection = try await connect(to: target), contacts = contacts
            // "-s" asks for the server's own sftp, whatever its path is there.
            let session = try SFTPSession(SSHPaths.ssh, ["-s"] + arguments(for: connection, target) + ["sftp"], environment: await environment()) {
                if let endpoint = connection.endpoint { contacts?.note(endpoint) }
            }
            do { try await session.start(); return session } catch {
                session.stop()
                if case SFTPError.ended(let problem) = error {
                    // A server without SFTP ends the channel, and over a shared connection ssh doesn't mention why.
                    if await Self.isAlive(connection.socket) { throw SFTPError.unavailable }
                    await close(target)
                    // The connection may have closed itself just before we used it.
                    if isLastTry { throw problem }
                } else { throw error }
            }
        }
        fatalError("The loop always returns or throws")
    }

    /// The socket of a connection that's logged in, for another tool to use.
    public func socket(for target: SSHTarget) async throws -> String { try await connect(to: target).socket }

    private func arguments(for connection: Connection, _ target: SSHTarget) -> [String] {
        // The impossible ProxyCommand stops ssh from quietly making a connection of its own if the shared one has gone.
        paths.arguments + ["-T"] + SSHPaths.quiet + ["-S", connection.socket, "-o", "LogLevel=ERROR", "-o", "ControlMaster=no", "-o", "ProxyCommand=/usr/bin/false"] + target.arguments
    }

    // MARK: Opening and closing

    private func connect(to target: SSHTarget) async throws -> Connection {
        if let problem = stopped[target] { throw problem }
        if let connection = connections[target] {
            if SocketFolder.contains(connection.socket) { return connection }
            connections[target] = nil
        }
        // Everyone who wants the same server waits for the same login.
        let task = opening[target] ?? Task { try await logIn(to: target) }
        opening[target] = task
        do {
            let connection = try await task.value
            if opening[target] == task {
                opening[target] = nil; connections[target] = connection; heard(connection)
                // Nobody has to wait for this.
                Task { [exchanges] in if let exchange = await KeyExchange.of(connection.socket) { exchanges.yield((target, exchange)) } }
            }
            return connection
        } catch {
            if opening[target] == task {
                opening[target] = nil
                if let problem = error as? LoginProblem, problem.needsUser { stopped[target] = problem; stops.yield(stopped) }
            }
            throw error
        }
    }

    private func logIn(to target: SSHTarget) async throws -> Connection {
        var environment = await environment()
        let resolved: ResolvedHost
        do { resolved = try await SSHResolver(paths: paths, environment: environment).resolve(target).get() } catch {
            throw LoginProblem.failed(error.localizedDescription)
        }
        let login = askpass == nil ? nil : passwords(PasswordAccount(resolved)).map {
            AskpassServer.Login(user: resolved.user, promptHost: resolved.promptHost, password: $0)
        }
        if let askpass, login != nil {
            environment = (environment ?? ProcessInfo.processInfo.environment).merging(askpass.environment) { $1 }
            // Nobody is there to answer anything else.
            environment?["SSHINE_ASKPASS_ONLY"] = "1"
        }
        let socket = await newSocket()
        let process = Locked<pid_t?>(nil)
        defer { if let id = process.value { askpass?.forget(id) } }
        var arguments = paths.arguments
        if resolved.indirectRoute != nil {
            // In the background ssh hides what its jump host's ssh says, unless it's asked to be talkative.
            // Without that, nobody would notice that the jump host refused the login.
            do { arguments = try paths.unattendedArguments(writingConfigTo: socket + ".conf") + ["-v"] } catch { throw LoginProblem.failed(error.localizedDescription) }
        }
        defer { unlink(socket + ".conf") }
        let result = try await ToolRunner.run(SSHPaths.ssh, arguments + ["-T"] + SSHPaths.quiet + [
            // At a lower level ssh doesn't mention that the server closed the connection.
            "-f", "-N", "-M", "-S", socket, "-o", "LogLevel=INFO", "-o", "ControlPersist=\(idleSeconds)",
            "-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no",
            // Without a saved password ssh has nothing to ask, so it goes no further than the keys.
            "-o", "BatchMode=\(login == nil ? "yes" : "no")", "-o", "NumberOfPasswordPrompts=1",
            "-o", "ConnectTimeout=15", "-o", "ConnectionAttempts=1", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
        ] + target.arguments, environment: environment, timeout: 45) { [askpass, login] id in
            process.value = id
            if let login { askpass?.expect(login, from: id) }
        }
        guard result.succeeded else {
            unlink(socket)
            throw LoginProblem(errors: result.errors, status: result.status, timedOut: result.timedOut)
        }
        return Connection(socket: socket, endpoint: resolved.indirectRoute == nil ? resolved.endpoint : nil)
    }

    private func heard(_ connection: Connection) { if let endpoint = connection.endpoint { contacts?.note(endpoint) } }

    /// Lets the next use log in again, after someone asked for it.
    public func allow(_ target: SSHTarget) {
        guard stopped.removeValue(forKey: target) != nil else { return }
        stops.yield(stopped)
    }

    func close(_ target: SSHTarget) async {
        guard let connection = connections.removeValue(forKey: target) else { return }
        await Self.exit(connection.socket)
    }

    /// The next use logs in afresh. Whatever is still running over the old connection, such as a copy, gets to finish.
    public func retire(_ target: SSHTarget) async {
        guard let connection = connections.removeValue(forKey: target), SocketFolder.contains(connection.socket) else { return }
        _ = await Self.control(connection.socket, "stop")
        unlink(connection.socket)
    }

    /// After sleep or a change of network the old connections are probably dead, and finding out takes ssh a while.
    public func closeAll() async {
        let sockets = connections.values.map(\.socket)
        connections = [:]
        _ = await mapConcurrently(sockets, limit: 8) { await Self.exit($0) }
    }

    private static func exit(_ socket: String) async {
        guard SocketFolder.contains(socket) else { return }
        _ = await control(socket, "exit")
        unlink(socket)
    }

    private static func isAlive(_ socket: String) async -> Bool { await control(socket, "check") }

    private static func control(_ socket: String, _ command: String) async -> Bool {
        // The name isn't used for "-O", but ssh insists on one. -F keeps it from reading any config.
        let result = try? await ToolRunner.run(SSHPaths.ssh, ["-F", "/dev/null", "-S", socket, "-O", command, "--", "none"], timeout: 3)
        return result?.succeeded == true
    }
}

final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    /// Reads and writes in one go, so that nobody else can get in between.
    func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}

/// A shell on the server that takes lines and sends lines back.
public final class RemoteShell: Sendable {
    /// Finishes when the shell ends.
    public let lines: AsyncStream<String>
    private let process: PipedProcess
    private static let longestLine = 1 << 20

    init(arguments: [String], environment: [String: String]?, heard: @escaping @Sendable () -> Void) throws {
        let (lines, continuation) = AsyncStream<String>.makeStream()
        let pending = Locked(Data())
        process = try PipedProcess(SSHPaths.ssh, arguments, environment: environment) { data in
            guard !data.isEmpty else { continuation.finish(); return true }
            heard()
            var rest = pending.value + data
            while let end = rest.firstIndex(of: 10) {
                continuation.yield(String(decoding: rest[rest.startIndex..<end], as: UTF8.self))
                rest = rest[rest.index(after: end)...]
            }
            pending.value = Data(rest)
            // A server that never ends its line could otherwise fill this Mac's memory.
            return rest.count <= Self.longestLine
        }
        self.lines = lines
    }

    public func send(_ text: String) { process.send(Data(text.utf8)) }
    var problem: LoginProblem { process.problem }
    public func stop() { process.stop() }
    func kill() { process.kill() }
}
