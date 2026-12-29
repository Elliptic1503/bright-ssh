import Foundation

public struct HostAlias: Hashable, Sendable {
    public let name: String
    public let file: String
    public let line: Int
}

public struct ConfigScan: Sendable {
    public var aliases: [HostAlias] = []
    /// Every config file that was read, or that an Include names but doesn't exist yet.
    public var files: [String] = []
    /// Folders named by an Include with wildcards, where new files may appear.
    public var folders: [String] = []
    public var problems: [String] = []
}

/// Finds Host aliases in ssh_config and its Includes. It only collects names:
/// ssh itself works out the settings, through `ssh -G`.
public struct SSHConfigScanner {
    let home: String
    /// Where a relative Include is looked up. ssh always uses ~/.ssh for a user's config.
    let includeBase: String
    /// Files to watch but not take names from.
    var ignored: Set<String> = []
    private static let maximumDepth = 16
    private static let maximumSize = 4 << 20

    public init(home: String = NSHomeDirectory(), includeBase: String, ignoring ignored: Set<String> = []) {
        self.home = home
        self.ignored = ignored
        self.includeBase = includeBase
    }

    public func scan(_ path: String) -> ConfigScan {
        var scan = ConfigScan()
        read(path, depth: 0, conditions: [], into: &scan)
        return scan
    }

    private func read(_ path: String, depth: Int, conditions: [[String]], into scan: inout ConfigScan) {
        if !scan.files.contains(path) { scan.files.append(path) }
        if ignored.contains(path) { return }
        guard depth <= Self.maximumDepth else {
            scan.problems.append("Too many nested Includes at \(path)")
            return
        }
        guard let data = FileManager.default.contents(atPath: path) else {
            if FileManager.default.fileExists(atPath: path) { scan.problems.append("Can't read \(path)") }
            return
        }
        guard data.count <= Self.maximumSize else {
            scan.problems.append("\(path) is too large to read")
            return
        }

        // Patterns of the Host block we're in, if any. An Include inside a block only applies to matching hosts.
        var block: [String]?
        for (index, line) in String(decoding: data, as: UTF8.self)
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            guard let (keyword, arguments) = Self.tokenise(line) else { continue }
            switch keyword {
            case "host":
                block = arguments
                for name in arguments where Self.isConcrete(name) {
                    guard conditions.allSatisfy({ HostPattern.list($0, matches: name) }),
                          HostPattern.list(arguments, matches: name),
                          !scan.aliases.contains(where: { $0.name == name }) else { continue }
                    scan.aliases.append(HostAlias(name: name, file: path, line: index + 1))
                }
            case "match":
                // Only ssh can evaluate Match, so aliases included from inside one are listed.
                block = nil
            case "include":
                for argument in arguments {
                    for file in expand(argument, scan: &scan) {
                        read(file, depth: depth + 1, conditions: conditions + (block.map { [$0] } ?? []), into: &scan)
                    }
                }
            default:
                break
            }
        }
    }

    static func isConcrete(_ name: String) -> Bool {
        !name.contains("*") && !name.contains("?") && !name.hasPrefix("!") && (try? InputCheck.host(name)) != nil
    }

    private func expand(_ argument: String, scan: inout ConfigScan) -> [String] {
        var path = argument
        if path == "~" || path.hasPrefix("~/") {
            path = home + path.dropFirst(1)
        } else if !path.hasPrefix("/") && !path.hasPrefix("~") {
            path = includeBase + "/" + path
        }
        if path.contains("${") {
            for (name, value) in ProcessInfo.processInfo.environment {
                path = path.replacingOccurrences(of: "${\(name)}", with: value)
            }
        }
        guard path.contains(where: { "*?[".contains($0) }) else { return [path] }
        let folder = (path as NSString).deletingLastPathComponent
        if !folder.contains(where: { "*?[".contains($0) }), !scan.folders.contains(folder) { scan.folders.append(folder) }

        var result = glob_t()
        defer { globfree(&result) }
        guard glob(path, 0, nil, &result) == 0, let paths = result.gl_pathv else { return [] }
        return (0..<Int(result.gl_matchc)).compactMap { paths[$0].map { String(cString: $0) } }
    }

    /// Splits a line the way ssh does: an optional "=" after the keyword, quotes,
    /// backslash escapes, and "#" starting a comment.
    static func tokenise(_ line: Substring) -> (keyword: String, arguments: [String])? {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !text.hasPrefix("#") else { return nil }
        let end = text.firstIndex { $0 == " " || $0 == "\t" || $0 == "=" } ?? text.endIndex
        let keyword = text[..<end].lowercased()
        var rest = Array(text[end...].trimmingCharacters(in: .whitespaces))
        if rest.first == "=" { rest.removeFirst() }

        var arguments: [String] = [], current = "", inToken = false
        var quote: Character?, i = 0
        while i < rest.count {
            let c = rest[i]
            if c == "\\", i + 1 < rest.count, "\"'\\".contains(rest[i + 1]) || (quote == nil && rest[i + 1] == " ") {
                current.append(rest[i + 1]); inToken = true; i += 1
            } else if let open = quote {
                if c == open { quote = nil } else { current.append(c) }
            } else if c == "\"" || c == "'" {
                quote = c; inToken = true
            } else if c == " " || c == "\t" {
                if inToken { arguments.append(current); current = ""; inToken = false }
            } else if c == "#", !inToken {
                break
            } else {
                current.append(c); inToken = true
            }
            i += 1
        }
        if inToken { arguments.append(current) }
        return (keyword, arguments)
    }
}
