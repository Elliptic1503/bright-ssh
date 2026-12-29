import Darwin
import Foundation

/// Recognises ssh's password question for one exact user and host, and nothing else.
public enum PasswordPrompt {
    /// `host` is the name ssh shows: the HostKeyAlias if there is one, otherwise the address in lower case.
    public static func matches(_ prompt: String, user: String, host: String) -> Bool {
        // ssh writes this one itself, so no server can imitate it.
        if prompt == "\(user)@\(host)'s password: " { return true }
        // Here the server chooses the words after the brackets, so accept only the plain question.
        // One-time codes, password changes and anything unusual go to the person at the keyboard.
        let prefix = "(\(user)@\(host)) "
        guard prompt.hasPrefix(prefix) else { return false }
        return ["password:", "password: "].contains(prompt.dropFirst(prefix.count).lowercased())
    }
}

/// Answers the helper that ssh runs for its questions. A password leaves here only if the helper is really
/// ours, was started directly by an ssh process the app launched, and is asking for that login's password.
public final class AskpassServer: @unchecked Sendable {
    public struct Login: Sendable {
        let user: String
        let host: String
        let password: @Sendable () -> String?
        public init(user: String, promptHost: String, password: @escaping @Sendable () -> String?) {
            self.user = user; host = promptHost; self.password = password
        }
    }

    public let socketPath: String
    public let helper: String
    private let helperRealPath: String
    private let listener: Int32
    private let source: any DispatchSourceRead
    private let lock = NSLock()
    private var logins: [pid_t: Login] = [:]

    public init(socketPath: String, helper: String) throws {
        self.socketPath = socketPath
        self.helper = helper
        helperRealPath = try SafeFile.real(helper)
        listener = try Self.listen(at: socketPath)
        source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: DispatchQueue(label: "askpass"))
        source.setEventHandler { [weak self, listener] in
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { return }
            _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
            // Looking up a password may wait for a Keychain question, so don't hold up other panes.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.answer(connection)
                // A pane started at just the wrong moment may have inherited the connection, and then
                // close alone would leave the helper waiting for the end of the answer. Only the sending
                // half: the helper has closed the other one, and macOS refuses SHUT_RDWR after that.
                shutdown(connection, SHUT_WR)
                close(connection)
            }
        }
        source.setCancelHandler { [listener] in close(listener) }
        source.activate()
    }

    private static func listen(at path: String) throws -> Int32 {
        func fail(_ reason: String = String(cString: strerror(errno))) -> FileChangeError { .failed("open the password socket", reason) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw fail("its path is too long") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw fail() }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        unlink(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(descriptor, 16) == 0 else {
            let error = fail()
            close(descriptor)
            throw error
        }
        return descriptor
    }

    deinit {
        source.cancel()
        unlink(socketPath)
    }

    /// Allows one password answer to the ssh process with this id.
    public func expect(_ login: Login, from process: pid_t) { lock.withLock { logins[process] = login } }
    public func forget(_ process: pid_t) { lock.withLock { logins[process] = nil } }

    /// Added to ssh's environment. It holds no secret.
    public var environment: [String: String] {
        ["SSH_ASKPASS": helper, "SSH_ASKPASS_REQUIRE": "force", "BRIGHT_SSH_ASKPASS_SOCKET": socketPath]
    }

    private func answer(_ connection: Int32) {
        var limit = timeval(tv_sec: 5, tv_usec: 0), noSignal: Int32 = 1
        setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var prompt: [UInt8] = [], buffer = [UInt8](repeating: 0, count: 4096)
        while prompt.count < 65536 {
            let count = read(connection, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return }
            if count == 0 { break }
            prompt += buffer[..<count]
        }
        var reply = [UInt8(ascii: "A")]
        if let parent = verifiedParent(of: connection), let login = take(parent, prompt: String(decoding: prompt, as: UTF8.self)),
           let password = login.password() {
            reply = [UInt8(ascii: "P")] + Array(password.utf8)
        }
        _ = reply.withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
        reply.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) }
    }

    /// The ssh process that started the helper, if the caller is our helper.
    private func verifiedParent(of connection: Int32) -> pid_t? {
        var peer: pid_t = 0, size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(connection, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) == 0, peer > 0 else { return nil }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(peer, &path, UInt32(path.count)) > 0,
              String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self) == helperRealPath else { return nil }
        var info = proc_bsdshortinfo()
        let length = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        guard proc_pidinfo(peer, PROC_PIDT_SHORTBSDINFO, 0, &info, length) == length else { return nil }
        return pid_t(info.pbsi_ppid)
    }

    /// Hands out each login once, so a wrong password isn't sent again and again.
    private func take(_ process: pid_t, prompt: String) -> Login? {
        for attempt in 0..<4 {
            // A very quick server can get here just before the app has noted the process id.
            if attempt > 0 { usleep(50_000) }
            let (known, login) = lock.withLock { () -> (Bool, Login?) in
                guard let login = logins[process] else { return (false, nil) }
                guard PasswordPrompt.matches(prompt, user: login.user, host: login.host) else { return (true, nil) }
                logins[process] = nil
                return (true, login)
            }
            if known { return login }
        }
        return nil
    }
}

extension ResolvedHost {
    /// How ssh names this server in its password question.
    public var promptHost: String { hostKeyAlias ?? hostname.lowercased() }
}
