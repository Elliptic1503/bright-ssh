import Foundation

public struct ToolResult: Sendable {
    public let status: Int32
    public let output: String
    public let errors: String
    public let timedOut: Bool
    public var succeeded: Bool { status == 0 && !timedOut }
}

/// Runs a system tool with an argument list. There is never a shell involved,
/// so nothing in an argument can be read as a command.
public enum ToolRunner {
    public static func run(
        _ executable: String, _ arguments: [String],
        environment: [String: String]? = nil, input: String? = nil, timeout: TimeInterval = 10,
        started: (@Sendable (pid_t) -> Void)? = nil
    ) async throws -> ToolResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let output = Pipe(), errors = Pipe()
        let inputPipe = input.map { _ in Pipe() }
        process.standardInput = inputPipe ?? FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors

        let box = Handle(process: process)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let exited = DispatchSemaphore(value: 0)
                    process.terminationHandler = { _ in exited.signal() }
                    do { try process.run() } catch { return continuation.resume(throwing: error) }
                    started?(process.processIdentifier)
                    if let input, let handle = inputPipe?.fileHandleForWriting {
                        // A tool that stops early closes its end, which must not take the app with it.
                        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
                        DispatchQueue.global(qos: .userInitiated).async {
                            try? handle.write(contentsOf: Data(input.utf8))
                            try? handle.close()
                        }
                    }
                    let timer = DispatchSource.makeTimerSource(queue: .global())
                    timer.schedule(deadline: .now() + timeout)
                    timer.setEventHandler { box.stop(timedOut: true) }
                    timer.resume()

                    // Read both pipes at once: a full pipe would block the tool.
                    let group = DispatchGroup(), outputData = DataBox(), errorData = DataBox(), finished = Flag()
                    for (pipe, data) in [(output, outputData), (errors, errorData)] {
                        DispatchQueue.global(qos: .userInitiated).async(group: group) {
                            data.value = read(pipe.fileHandleForReading.fileDescriptor, until: finished)
                        }
                    }
                    exited.wait()
                    finished.set()
                    group.wait()
                    timer.cancel()
                    continuation.resume(returning: ToolResult(
                        status: process.terminationStatus,
                        output: String(decoding: outputData.value, as: UTF8.self),
                        errors: String(decoding: errorData.value, as: UTF8.self),
                        timedOut: box.timedOut
                    ))
                }
            }
        } onCancel: {
            box.stop(timedOut: false)
        }
    }

    /// Reads to the end, or until the tool has exited and nothing more is waiting. A program the tool
    /// left in the background, such as an ssh-agent, may hold the pipe open for ever.
    private static func read(_ descriptor: Int32, until finished: Flag) -> Data {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            var state = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let isLast = finished.isSet
            let ready = poll(&state, 1, isLast ? 0 : 50)
            if ready < 0, errno == EINTR { continue }
            if ready == 0 { if isLast { return data } else { continue } }
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard ready > 0, count > 0 else { return data }
            data.append(contentsOf: buffer[..<count])
        }
    }

    private final class DataBox: @unchecked Sendable { var value = Data() }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    private final class Handle: @unchecked Sendable {
        private let lock = NSLock()
        private let process: Process
        private var didTimeOut = false
        init(process: Process) { self.process = process }
        var timedOut: Bool { lock.withLock { didTimeOut } }
        func stop(timedOut: Bool) {
            lock.withLock {
                guard process.isRunning else { return }
                if timedOut { didTimeOut = true }
                process.terminate()
                // An interactive shell ignores the polite request.
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [process] in
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
        }
    }
}

/// Runs work over a list with a limit on how many run at once, keeping the order.
public func mapConcurrently<Input: Sendable, Output: Sendable>(
    _ items: [Input], limit: Int, _ work: @escaping @Sendable (Input) async -> Output
) async -> [Output] {
    await withTaskGroup(of: (Int, Output).self) { group in
        var results = [Output?](repeating: nil, count: items.count)
        var next = 0
        while next < min(limit, items.count) {
            let index = next
            group.addTask { (index, await work(items[index])) }
            next += 1
        }
        while let (index, output) = await group.next() {
            results[index] = output
            if next < items.count {
                let index = next
                group.addTask { (index, await work(items[index])) }
                next += 1
            }
        }
        return results.compactMap { $0 }
    }
}
