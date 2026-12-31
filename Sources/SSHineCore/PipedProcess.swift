import Foundation

/// An ssh that the app talks to through pipes. It ends when its input does, so nothing stays behind on the
/// server, whatever happens to the app.
final class PipedProcess: Sendable {
    private let process = Process()
    private let input: FileHandle
    private let errors = Locked(Data())
    /// Writing waits when the server is slow, so it happens here, one piece after the other.
    private let writing = DispatchQueue(label: "piped-process")

    /// `received` gets the output piece by piece, and an empty piece at the end. Returning false stops the process.
    init(_ executable: String, _ arguments: [String], environment: [String: String]?, output: Pipe = Pipe(),
         received: @escaping @Sendable (Data) -> Bool) throws {
        let input = Pipe(), errorPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errorPipe
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        // A terminal pane started later must not inherit these, or this process's input would stay open.
        for pipe in [input, output, errorPipe] {
            for handle in [pipe.fileHandleForReading, pipe.fileHandleForWriting] { _ = fcntl(handle.fileDescriptor, F_SETFD, FD_CLOEXEC) }
        }
        self.input = input.fileHandleForWriting
        try process.run()
        // Only now: an answer may stop the process, and stopping one that hasn't been launched ends the whole app.
        // Until someone reads it, the pipe keeps what arrives.
        output.fileHandleForReading.readabilityHandler = { [process] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            if !received(data), !data.isEmpty { process.terminate() }
        }
        errorPipe.fileHandleForReading.readabilityHandler = { [errors] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else if errors.value.count < 65536 { errors.value += data }
        }
    }

    func send(_ data: Data) { writing.async { [input] in try? input.write(contentsOf: data) } }

    /// What ssh said last, once it has ended.
    var problem: LoginProblem { LoginProblem(errors: errorText) }
    var errorText: String { String(decoding: errors.value, as: UTF8.self) }

    /// Ending the input ends the other side. If the server doesn't react, ssh is stopped, which has the same effect there.
    func stop() {
        writing.async { [input] in try? input.close() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [process] in if process.isRunning { process.terminate() } }
    }

    func kill() { if process.isRunning { process.terminate() } }

    deinit { stop() }
}
