import Darwin
import Foundation

/// Runs a program in a pseudo-terminal, as a terminal pane does, and lets a test read and type.
final class PTYProcess: @unchecked Sendable {
    let pid: pid_t
    private let terminal: Int32
    private let lock = NSLock()
    private var bytes: [UInt8] = []
    private var status: Int32?

    init(_ executable: String, _ arguments: [String], environment: [String: String] = [:], folder: String = "/") throws {
        let base = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(), "TERM": "xterm-256color", "USER": NSUserName()]
        let argv = Self.cStrings([executable] + arguments)
        let envp = Self.cStrings(base.merging(environment) { $1 }.map { "\($0)=\($1)" })
        defer { for list in [argv, envp] { list.forEach { free($0) }; list.deallocate() } }
        let place = strdup(folder)
        defer { free(place) }
        let program = argv[0], argvStart = argv.baseAddress, envpStart = envp.baseAddress
        var size = winsize(ws_row: 40, ws_col: 200, ws_xpixel: 0, ws_ypixel: 0), master: Int32 = -1
        var none = sigset_t()
        sigemptyset(&none)
        // Between the fork and execve only plain system calls are safe. Even a for loop over an array can
        // need a lock in the Swift runtime that another test's thread held at the moment of the fork.
        let child = forkpty(&master, nil, nil, &size)
        if child == 0 {
            // Tests run on threads that block or ignore Control-C, and a shell can't undo that.
            // The app starts panes from its main thread, which doesn't.
            signal(SIGINT, SIG_DFL)
            signal(SIGQUIT, SIG_DFL)
            signal(SIGPIPE, SIG_DFL)
            signal(SIGHUP, SIG_DFL)
            signal(SIGTERM, SIG_DFL)
            sigprocmask(SIG_SETMASK, &none, nil)
            if chdir(place) != 0 { _exit(126) }
            execve(program, argvStart, envpStart)
            _exit(127)
        }
        guard child > 0 else { throw CocoaError(.executableLoad) }
        // Or the next test's program would keep this terminal open, and nothing here would ever hang up.
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        pid = child
        terminal = master
        Thread.detachNewThread { [self, terminal] in
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = read(terminal, &buffer, buffer.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                lock.withLock { bytes += buffer[..<count] }
            }
            var raw: Int32 = 0
            while waitpid(child, &raw, 0) < 0, errno == EINTR {}
            lock.withLock { status = raw & 0x7F == 0 ? (raw >> 8) & 0xFF : 128 + (raw & 0x7F) }
        }
    }

    deinit { close(terminal) }

    private static func cStrings(_ strings: [String]) -> UnsafeMutableBufferPointer<UnsafeMutablePointer<CChar>?> {
        let list = UnsafeMutableBufferPointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: strings.count + 1)
        _ = list.initialize(from: strings.map { strdup($0) } + [nil])
        return list
    }

    /// For messages about a failed test.
    var describe: String {
        let state = lock.withLock { status.map { "ended with \($0)" } ?? "still running as \(pid)" }
        return "\(state), and showed: \(output.debugDescription)"
    }
    var output: String { lock.withLock { String(decoding: bytes, as: UTF8.self) } }
    func type(_ text: String) { _ = Array(text.utf8).withUnsafeBytes { write(terminal, $0.baseAddress, $0.count) } }
    func stop() { kill(pid, SIGKILL) }

    /// Waits for text to appear, looking only at what came after the last match.
    private var seen = 0
    func waitFor(_ text: String, seconds: Double = 6) async -> Bool {
        let end = Date.now.addingTimeInterval(seconds)
        while Date.now < end {
            let rest = lock.withLock { String(decoding: bytes[min(seen, bytes.count)...], as: UTF8.self) }
            if let range = rest.range(of: text) {
                seen += rest[..<range.upperBound].utf8.count
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    func exitStatus(seconds: Double = 10) async -> Int32? {
        let end = Date.now.addingTimeInterval(seconds)
        while Date.now < end {
            if let status = lock.withLock({ status }) { return status }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }
}

/// The helper built alongside the tests.
let askpassHelper: String = {
    // The test bundle sits next to it in the build folder.
    final class Marker {}
    return Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appending(path: "sshine-askpass").path
}()

func makeAskpassServer(helper: String = askpassHelper) throws -> AskpassServerBox { try AskpassServerBox(helper: helper) }
