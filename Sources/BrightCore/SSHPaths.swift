import Foundation

/// Where the ssh files are. ssh finds the home folder from the user database
/// and ignores $HOME, so any other folder has to be named explicitly on every call.
public struct SSHPaths: Sendable, Hashable {
    public let folder: String
    /// True for tests and demos that must stay away from the real ~/.ssh.
    public let isOverride: Bool

    public static let ssh = "/usr/bin/ssh"
    public static let sshKeygen = "/usr/bin/ssh-keygen"

    public static let standard = SSHPaths(folder: NSHomeDirectory() + "/.ssh", isOverride: false)

    public static func override(_ folder: String) -> SSHPaths {
        SSHPaths(folder: URL(fileURLWithPath: folder).standardizedFileURL.path, isOverride: true)
    }

    public var config: String { folder + "/config" }
    public var knownHosts: String { folder + "/known_hosts" }

    /// Nothing for the real folder, so ssh behaves exactly as it does in Terminal.
    /// ssh passes only -F on to the second ssh it starts for a jump host, so a test config with
    /// a ProxyJump must also set UserKnownHostsFile itself, or that one reads the real file.
    public var arguments: [String] {
        guard isOverride else { return [] }
        return ["-F", FileManager.default.fileExists(atPath: config) ? config : "/dev/null",
                "-o", "UserKnownHostsFile=\"\(knownHosts)\"",
                "-o", "GlobalKnownHostsFile=/dev/null"]
    }
}
