import Foundation
import SwiftTerm
import Synchronization

/// Runs ssh for one terminal. SwiftTerm has a view that does this too, but there typing goes straight to the
/// process, where broadcast can't see it.
///
/// Unchecked, because `process` is set once in `init` and never again. It looks after its own state, and
/// SwiftTerm itself uses it from several threads.
nonisolated final class PaneProcess: LocalProcessDelegate, @unchecked Sendable {
    private struct State {
        var screen: TerminalFeedSender?
        var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
        var onOutput: (@Sendable () -> Void)?
        var onEnd: (@MainActor @Sendable (Int32?) -> Void)?
        var onFailure: (@MainActor @Sendable (LocalProcessError) -> Void)?
    }

    private let state = Mutex(State())
    private var process: LocalProcess!

    init() { process = LocalProcess(delegate: self, dispatchQueue: .main, directDelivery: true) }

    func attach(to screen: TerminalFeedSender, onEnd: @escaping @MainActor @Sendable (Int32?) -> Void,
                onFailure: @escaping @MainActor @Sendable (LocalProcessError) -> Void) {
        state.withLock { $0.screen = screen; $0.onEnd = onEnd; $0.onFailure = onFailure }
    }

    /// Runs on the thread that reads the output, so it has to be quick.
    func setOutputHandler(_ handler: (@Sendable () -> Void)?) { state.withLock { $0.onOutput = handler } }

    var id: pid_t { process.shellPid }
    /// The keys that would interrupt or stop something, which a paste must not contain.
    var specialBytes: Set<UInt8>? { process.terminalControlBytesForPaste() }

    func start(_ executable: String, arguments: [String], environment: [String: String], folder: String) {
        process.startProcess(executable: executable, args: arguments, environment: environment.map { "\($0)=\($1)" }, currentDirectory: folder)
    }

    func send(_ bytes: ArraySlice<UInt8>) { process.send(data: bytes) }
    func terminate() { process.terminate() }

    func resize(_ size: winsize) {
        let isNew = state.withLock { state in
            let old = state.size
            state.size = size
            return (old.ws_row, old.ws_col, old.ws_xpixel, old.ws_ypixel) != (size.ws_row, size.ws_col, size.ws_xpixel, size.ws_ypixel)
        }
        var size = size
        if isNew { process.updateWindowSize(&size) }
    }

    // MARK: LocalProcessDelegate

    func getWindowSize() -> winsize { state.withLock { $0.size } }

    func dataReceived(slice: ArraySlice<UInt8>) {
        let (screen, onOutput) = state.withLock { ($0.screen, $0.onOutput) }
        screen?.feed(byteArray: slice)
        onOutput?()
    }

    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        let handler = state.withLock { $0.onEnd }
        Task { @MainActor in handler?(exitCode) }
    }

    func processFailedToStart(_ source: LocalProcess, error: LocalProcessError) {
        let handler = state.withLock { $0.onFailure }
        Task { @MainActor in handler?(error) }
    }
}
