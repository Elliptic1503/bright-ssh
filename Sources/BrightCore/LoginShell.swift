import Darwin
import Foundation

/// An app started from Finder doesn't get the PATH and SSH_AUTH_SOCK that a shell would have,
/// and without them custom agents and ProxyCommand don't work.
public enum LoginShell {
    static let wanted: Set = ["PATH", "SSH_AUTH_SOCK", "LANG", "LC_ALL", "LC_CTYPE"]

    /// The environment for ssh: this app's own, with a few values from the user's login shell.
    public static func environment(timeout: TimeInterval = 8) async -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let shell = getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) } ?? "/bin/zsh"
        environment["SHELL"] = shell
        environment.merge(await read(shell: shell, timeout: timeout)) { $1 }
        if environment["LANG"] == nil, environment["LC_ALL"] == nil { environment["LANG"] = defaultLanguage() }
        return environment
    }

    static func read(shell: String, timeout: TimeInterval) async -> [String: String] {
        let marker = "bright-ssh-\(UUID().uuidString)"
        // Interactive as well as login, because many people set these in .zshrc.
        // env does the printing, so the same command works in zsh, bash and fish.
        let result = try? await ToolRunner.run(
            shell, ["-l", "-i", "-c", "echo \(marker); /usr/bin/env -0; echo \(marker)"],
            environment: ProcessInfo.processInfo.environment.merging(["BRIGHT_SSH_READING_ENVIRONMENT": "1", "TERM": "dumb"]) { $1 },
            timeout: timeout)
        return parse(result?.output ?? "", marker: marker)
    }

    /// Startup files can print anything, so only what lies between the markers counts.
    static func parse(_ output: String, marker: String) -> [String: String] {
        let parts = output.components(separatedBy: marker + "\n")
        guard parts.count >= 2 else { return [:] }
        return parts[1].split(separator: "\0").reduce(into: [:]) { values, entry in
            let pair = entry.split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2, wanted.contains(pair[0]) { values[pair[0]] = pair[1] }
        }
    }

    /// Terminal does the same, so that programs on the server know to use UTF-8.
    static func defaultLanguage() -> String {
        let locale = Locale.current
        if let language = locale.language.languageCode?.identifier, let region = locale.region?.identifier {
            let name = "\(language)_\(region).UTF-8"
            if FileManager.default.fileExists(atPath: "/usr/share/locale/\(name)") { return name }
        }
        return "en_GB.UTF-8"
    }
}
