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
        environment: [String: String]? = nil, timeout: TimeInterval = 10
    ) async throws -> ToolResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let output = Pipe(), errors = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors

        let box = Handle(process: process)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do { try process.run() } catch { return continuation.resume(throwing: error) }
                    let timer = DispatchSource.makeTimerSource(queue: .global())
                    timer.schedule(deadline: .now() + timeout)
                    timer.setEventHandler { box.stop(timedOut: true) }
                    timer.resume()

                    // Read both pipes at once: a full pipe would block the tool.
                    let group = DispatchGroup(), errorData = DataBox()
                    DispatchQueue.global(qos: .userInitiated).async(group: group) {
                        errorData.value = errors.fileHandleForReading.readDataToEndOfFile()
                    }
                    let outputData = output.fileHandleForReading.readDataToEndOfFile()
                    group.wait()
                    process.waitUntilExit()
                    timer.cancel()
                    continuation.resume(returning: ToolResult(
                        status: process.terminationStatus,
                        output: String(decoding: outputData, as: UTF8.self),
                        errors: String(decoding: errorData.value, as: UTF8.self),
                        timedOut: box.timedOut
                    ))
                }
            }
        } onCancel: {
            box.stop(timedOut: false)
        }
    }

    private final class DataBox: @unchecked Sendable { var value = Data() }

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
