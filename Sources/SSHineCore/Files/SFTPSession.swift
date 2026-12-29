import Foundation

/// Talks SFTP with a server. Many requests can be on their way at once, and each waits for its own answer.
public final class SFTPSession: Sendable {
    /// Nil once nobody waits for the answer any more.
    private typealias Request = CheckedContinuation<SFTPReply, any Error>?

    /// Apart from the session, so that the process doesn't keep the session alive.
    private final class Inbox: @unchecked Sendable {
        let lock = NSLock()
        var buffer = Data()
        var version: CheckedContinuation<Set<String>, any Error>?
        var requests: [UInt32: Request] = [:]
        var lastID: UInt32 = 0
        var end: (any Error)?
        var isOpen = false
        var watchers: [CheckedContinuation<Void, Never>] = []
        /// Closes a file that was opened for someone who has left.
        var closeOrphan: (@Sendable (Data) -> Void)?

        func register(_ request: Request) -> UInt32 {
            repeat { lastID &+= 1 } while requests[lastID] != nil
            requests[lastID] = request
            return lastID
        }
    }

    private let inbox = Inbox()
    private let process: PipedProcess
    private let extensions = Locked<Set<String>>([])
    let limiter = Limiter(64)

    /// OpenSSH never sends more than a quarter of this.
    private static let longestMessage = 1 << 20

    init(_ executable: String, _ arguments: [String], environment: [String: String]?, heard: @escaping @Sendable () -> Void = {}) throws {
        let ended = Locked<(@Sendable () -> any Error)?>(nil)
        process = try PipedProcess(executable, arguments, environment: environment) { [inbox] data in
            guard !data.isEmpty else {
                // Give ssh a moment to say why.
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { Self.finish(inbox, ended.value?() ?? SFTPError.ended(.lost)) }
                return true
            }
            heard()
            return Self.receive(data, inbox)
        }
        ended.value = { [weak process, inbox] in
            let text = process?.errorText ?? ""
            if text.contains("subsystem request failed") { return SFTPError.unavailable }
            return SFTPError.ended(inbox.lock.withLock { inbox.isOpen } || text.isEmpty ? .lost : LoginProblem(errors: text))
        }
        inbox.closeOrphan = { [weak process, weak inbox] handle in
            guard let id = inbox?.lock.withLock({ inbox?.register(nil) }) else { return }
            process?.send(SFTPPacket(.close).adding(handle).finished(id: id))
        }
    }

    deinit { stop() }

    public func stop() {
        Self.finish(inbox, SFTPError.ended(.lost))
        process.stop()
    }

    /// Set once the connection has gone.
    public var end: (any Error)? { inbox.lock.withLock { inbox.end } }

    /// Returns when the connection has gone, or was stopped.
    public func waitForEnd() async {
        await withCheckedContinuation { watcher in
            let isOver = inbox.lock.withLock {
                if inbox.end == nil { inbox.watchers.append(watcher) }
                return inbox.end != nil
            }
            if isOver { watcher.resume() }
        }
    }

    // MARK: Receiving

    private static func finish(_ inbox: Inbox, _ error: any Error) {
        let (version, waiters, watchers) = inbox.lock.withLock {
            defer { inbox.version = nil; inbox.requests = [:]; inbox.watchers = []; inbox.buffer = Data(); inbox.end = inbox.end ?? error }
            return (inbox.version, inbox.requests.values.compactMap { $0 }, inbox.watchers)
        }
        watchers.forEach { $0.resume() }
        version?.resume(throwing: error)
        waiters.forEach { $0.resume(throwing: error) }
    }

    /// Returns false if this can't go on.
    private static func receive(_ data: Data, _ inbox: Inbox) -> Bool {
        let messages: [Data]? = inbox.lock.withLock {
            guard inbox.end == nil else { return [] }
            inbox.buffer.append(data)
            var messages: [Data] = [], rest = inbox.buffer[...]
            while rest.count >= 4 {
                let length = rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                guard (1...longestMessage).contains(length) else { return nil }
                guard rest.count >= 4 + length else { break }
                messages.append(rest.dropFirst(4).prefix(length))
                rest = rest.dropFirst(4 + length)
            }
            if !messages.isEmpty { inbox.buffer = Data(rest) }
            return messages
        }
        do {
            guard let messages else { throw inbox.lock.withLock { inbox.isOpen } ? SFTPError.malformed : .notSFTP }
            for message in messages { try handle(message, inbox) }
            return true
        } catch {
            finish(inbox, error)
            return false
        }
    }

    private static func handle(_ message: Data, _ inbox: Inbox) throws {
        var reader = SFTPReader(message)
        let isOpen = inbox.lock.withLock { inbox.isOpen }
        guard let kind = SFTPKind(rawValue: try reader.byte()) else { throw isOpen ? SFTPError.malformed : .notSFTP }
        if !isOpen {
            guard kind == .version, try reader.number() >= 3 else { throw SFTPError.notSFTP }
            var extensions: Set<String> = []
            while !reader.isAtEnd {
                let name = String(decoding: try reader.string(), as: UTF8.self), version = String(decoding: try reader.string(), as: UTF8.self)
                if version == "1" { extensions.insert(name) }
            }
            let waiter = inbox.lock.withLock { () -> CheckedContinuation<Set<String>, any Error>? in
                defer { inbox.version = nil }
                inbox.isOpen = true
                return inbox.version
            }
            waiter?.resume(returning: extensions)
            return
        }
        let id = try reader.number()
        guard let request = inbox.lock.withLock({ inbox.requests.removeValue(forKey: id) }) else { throw SFTPError.malformed }
        do {
            let reply = try SFTPReply(kind, &reader)
            if let request { request.resume(returning: reply) } else if case .handle(let handle) = reply { inbox.closeOrphan?(handle) }
        } catch {
            request?.resume(throwing: error)
            throw error
        }
    }

    // MARK: Sending

    func start() async throws {
        let timeout = Task { [inbox] in
            try await Task.sleep(for: .seconds(20))
            Self.finish(inbox, SFTPError.ended(.silent))
        }
        defer { timeout.cancel() }
        extensions.value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                if let end = inbox.lock.withLock({ () -> (any Error)? in
                    if inbox.end == nil { inbox.version = waiter }
                    return inbox.end
                }) { return waiter.resume(throwing: end) }
                process.send(SFTPPacket.start)
            }
        } onCancel: { [inbox] in Self.finish(inbox, CancellationError()) }
    }

    func supports(_ name: String) -> Bool { extensions.value.contains(name) }

    func send(_ kind: SFTPKind, _ build: (SFTPPacket) -> SFTPPacket) async throws -> SFTPReply {
        try Task.checkCancellation()
        let packet = build(SFTPPacket(kind)), id = Locked<UInt32>(0)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                let end = inbox.lock.withLock { () -> (any Error)? in
                    if let end = inbox.end { return end }
                    id.value = inbox.register(waiter)
                    return nil
                }
                if let end { return waiter.resume(throwing: end) }
                process.send(packet.finished(id: id.value))
                // It may have been cancelled before there was anything to cancel.
                if Task.isCancelled { abandon(id.value) }
            }
        } onCancel: { abandon(id.value) }
    }

    /// The answer still comes, but nobody waits for it.
    private func abandon(_ id: UInt32) {
        let waiter = inbox.lock.withLock { () -> Request in
            // Assigning nil would remove the entry, and then the answer would look like a mistake.
            guard let request = inbox.requests[id] else { return nil }
            inbox.requests.updateValue(nil, forKey: id)
            return request
        }
        waiter?.resume(throwing: CancellationError())
    }

    /// For requests that are only answered with "done" or a reason why not.
    func perform(_ kind: SFTPKind, _ build: (SFTPPacket) -> SFTPPacket) async throws {
        guard case .status(let status) = try await send(kind, build) else { throw SFTPError.malformed }
        if status.code != SFTPStatus.ok { throw status }
    }
}

/// Keeps the number of blocks on their way in check, so that a big transfer doesn't hold up everything else.
actor Limiter {
    private var free: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []
    init(_ count: Int) { free = count }

    func enter() async {
        if free > 0 { free -= 1 } else { await withCheckedContinuation { waiting.append($0) } }
    }

    func leave() { if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() } }
}
