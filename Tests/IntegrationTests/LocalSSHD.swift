import Foundation

/// A throwaway sshd on localhost, run as the current user on a high port.
/// Every path is inside a temporary folder and every ssh call is given -F, so ~/.ssh is never used.
final class LocalSSHD {
    let folder: String
    private(set) var port = 0
    private var process = Process()
    /// It can't check them, but it does count them.
    private let asksForPasswords: Bool
    private let offersFiles: Bool
    private let settings: String

    init(asksForPasswords: Bool = false, offersFiles: Bool = true, settings: String = "") throws {
        self.offersFiles = offersFiles
        self.settings = settings
        self.asksForPasswords = asksForPasswords
        // Short, because it also holds control sockets.
        folder = NSTemporaryDirectory() + "bsshd-" + UUID().uuidString.prefix(6)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Self.makeKey(folder + "/host_ed25519", type: "ed25519")
        try Self.makeKey(folder + "/user_key", type: "ed25519")
        try FileManager.default.copyItem(atPath: folder + "/user_key.pub", toPath: folder + "/authorized_keys")
        // Another program can take the free port before sshd does.
        for isLastTry in [false, false, true] {
            port = try Self.freePort()
            do { try start(); break } catch { if isLastTry { throw error } }
        }
    }

    deinit {
        stop()
        try? FileManager.default.removeItem(atPath: folder)
    }

    var hostKey: String { get throws { try String(contentsOfFile: folder + "/host_ed25519.pub", encoding: .utf8).split(separator: " ").prefix(2).joined(separator: " ") } }

    func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: folder + "/" + name)) }
    func read(_ name: String) -> String { (try? String(contentsOfFile: folder + "/" + name, encoding: .utf8)) ?? "" }

    private static func ssh(_ argument: String...) -> String {
        let ssh = Process(), output = Pipe()
        ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        ssh.arguments = argument
        ssh.standardOutput = output
        ssh.standardError = output
        guard (try? ssh.run()) != nil else { return "" }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        waitForExit(of: ssh)
        return String(decoding: data, as: UTF8.self)
    }

    /// macOS 26 came with an ssh that doesn't.
    static let knowsPostQuantumKeys = ssh("-Q", "key").split(separator: "\n").contains("ssh-mldsa44-ed25519")
    /// Since OpenSSH 10.3.
    static let describesConnections: Bool = {
        let version = ssh("-V").drop { !$0.isNumber }.split { !$0.isNumber }.prefix(2).compactMap { Int($0) }
        return version.count == 2 && (version[0], version[1]) >= (10, 3)
    }()

    static func makeKey(_ path: String, type: String) throws {
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: path + ".pub")
        let keygen = Process()
        keygen.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        keygen.arguments = ["-q", "-t", type, "-N", "", "-C", "", "-f", path]
        try keygen.run()
        waitForExit(of: keygen)
        guard !keygen.isRunning, keygen.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private func start() throws {
        try write("sshd_config", """
        Port \(port)
        ListenAddress 127.0.0.1
        HostKey \(folder)/host_ed25519
        PidFile none
        AuthorizedKeysFile \(folder)/authorized_keys
        StrictModes no
        UsePAM no
        PasswordAuthentication \(asksForPasswords ? "yes" : "no")
        KbdInteractiveAuthentication no
        \(offersFiles ? "Subsystem sftp internal-sftp" : "")
        LogLevel VERBOSE
        \(settings)
        """)
        process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        process.arguments = ["-D", "-f", folder + "/sshd_config", "-E", folder + "/sshd.log"]
        try process.run()
        for _ in 0..<100 where process.isRunning && !read("sshd.log").contains("Server listening") { usleep(50_000) }
        guard process.isRunning, read("sshd.log").contains("Server listening") else {
            throw CocoaError(.executableLoad, userInfo: [NSLocalizedDescriptionKey: read("sshd.log")])
        }
    }

    func stop() {
        guard process.isRunning else { return }
        process.terminate()
        // Now and then sshd misses a signal that comes just after it has started.
        Self.waitForExit(of: process, seconds: 1)
        guard process.isRunning else { return }
        kill(process.processIdentifier, SIGKILL)
        Self.waitForExit(of: process)
    }

    /// Foundation's waitUntilExit now and then misses the end of a program, and then waits for ever.
    private static func waitForExit(of process: Process, seconds: Double = 10) {
        let end = Date.now.addingTimeInterval(seconds)
        while process.isRunning, Date.now < end { usleep(5_000) }
    }

    static func freePort() throws -> Int {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound else { throw CocoaError(.featureUnsupported) }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}
