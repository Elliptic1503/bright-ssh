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
        case .refused(let login): "The login as \(login) was refused, so Bright SSH won't try again until you ask it to."
        case .tooManyKeys: "The server hung up because ssh offered too many keys. Choose one key for it in its settings, then try again."
        case .hostKeyChanged: "The server's key has changed or was revoked, so ssh refused to connect."
        case .hostKeyUnknown: "This Mac doesn't know the server's key yet. Connect in a terminal once, check the key, then try again."
        case .failed(let message): self == .lost || self == .silent ? message : "Couldn't log in: \(message)"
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

    private func arguments(for connection: Connection, _ target: SSHTarget) -> [String] {
        // The impossible ProxyCommand stops ssh from quietly making a connection of its own if the shared one has gone.
        paths.arguments + Self.quiet + ["-S", connection.socket, "-o", "LogLevel=ERROR", "-o", "ControlMaster=no", "-o", "ProxyCommand=/usr/bin/false"] + target.arguments
    }

    /// Nothing from the user's config that would forward ports or run commands.
    private static let quiet = ["-T", "-o", "ClearAllForwardings=yes", "-o", "RemoteCommand=none",
                                "-o", "PermitLocalCommand=no", "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "Tunnel=no"]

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
            if opening[target] == task { opening[target] = nil; connections[target] = connection; heard(connection) }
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
            environment?["BRIGHT_SSH_ASKPASS_ONLY"] = "1"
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
        let result = try await ToolRunner.run(SSHPaths.ssh, arguments + Self.quiet + [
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

    public func close(_ target: SSHTarget) async {
        guard let connection = connections.removeValue(forKey: target) else { return }
        await Self.exit(connection.socket)
    }

    /// After sleep or a change of network the old connections are probably dead, and finding out takes ssh a while.
    public func closeAll() async {
        let sockets = connections.values.map(\.socket)
        connections = [:]
        _ = await mapConcurrently(sockets, limit: 8) { await Self.exit($0) }
    }

    private static func exit(_ socket: String) async {
        guard SocketFolder.contains(socket) else { return }
        // The name isn't used for "-O", but ssh insists on one. -F keeps it from reading any config.
        _ = try? await ToolRunner.run(SSHPaths.ssh, ["-F", "/dev/null", "-S", socket, "-O", "exit", "--", "none"], timeout: 3)
        unlink(socket)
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
}

/// A shell on the server that takes lines and sends lines back. It ends when its input does, so nothing
/// stays behind on the server, whatever happens to the app.
public final class RemoteShell: Sendable {
    /// Finishes when the shell ends.
    public let lines: AsyncStream<String>
    private let process: Process
    private let input: FileHandle
    private let errors = Locked(Data())
    private static let longestLine = 1 << 20

    init(arguments: [String], environment: [String: String]?, heard: @escaping @Sendable () -> Void) throws {
        let process = Process(), input = Pipe(), output = Pipe(), errorPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: SSHPaths.ssh)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errorPipe
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        // A terminal pane started later must not inherit these, or this shell's input would stay open.
        for pipe in [input, output, errorPipe] {
            for handle in [pipe.fileHandleForReading, pipe.fileHandleForWriting] { _ = fcntl(handle.fileDescriptor, F_SETFD, FD_CLOEXEC) }
        }

        let (lines, continuation) = AsyncStream<String>.makeStream()
        let pending = Locked(Data())
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                continuation.finish()
                return
            }
            heard()
            var rest = pending.value + data
            while let end = rest.firstIndex(of: 10) {
                continuation.yield(String(decoding: rest[rest.startIndex..<end], as: UTF8.self))
                rest = rest[rest.index(after: end)...]
            }
            // A server that never ends its line could otherwise fill this Mac's memory.
            if rest.count > Self.longestLine { process.terminate() }
            pending.value = Data(rest)
        }
        errorPipe.fileHandleForReading.readabilityHandler = { [errors] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else if errors.value.count < 65536 { errors.value += data }
        }
        self.lines = lines
        self.process = process
        self.input = input.fileHandleForWriting
        try process.run()
    }

    public func send(_ text: String) { try? input.write(contentsOf: Data(text.utf8)) }

    /// What ssh said last, once the shell has ended.
    var problem: LoginProblem { LoginProblem(errors: String(decoding: errors.value, as: UTF8.self)) }

    /// Ending the input ends the script. If the server doesn't react, ssh is stopped, which has the same effect there.
    public func stop() {
        try? input.close()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [process] in if process.isRunning { process.terminate() } }
    }

    func kill() { if process.isRunning { process.terminate() } }

    deinit { stop() }
}
