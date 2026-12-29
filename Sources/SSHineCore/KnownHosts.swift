import CryptoKit
import Foundation

/// A name as known_hosts writes it: "host", or "[host]:port" when the port isn't 22.
public struct HostToken: Hashable, Sendable, Comparable {
    public let host: String
    public let port: Int

    public init(host: String, port: Int = 22) {
        self.host = host.lowercased()
        self.port = port
    }

    public init?(_ text: String) {
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            let host = String(text[text.index(after: text.startIndex)..<close])
            let tail = text[text.index(after: close)...]
            guard !host.isEmpty else { return nil }
            if tail.isEmpty {
                self.init(host: host)
            } else {
                guard tail.hasPrefix(":"), let port = try? InputCheck.port(String(tail.dropFirst())) else { return nil }
                self.init(host: host, port: port)
            }
        } else {
            guard !text.isEmpty else { return nil }
            self.init(host: text)
        }
    }

    public var text: String { port == 22 ? host : "[\(host)]:\(port)" }

    public var isIPAddress: Bool {
        var v4 = in_addr(), v6 = in6_addr()
        let bare = host.split(separator: "%").first.map(String.init) ?? host
        return inet_pton(AF_INET, bare, &v4) == 1 || inet_pton(AF_INET6, bare, &v6) == 1
    }

    public static func < (a: HostToken, b: HostToken) -> Bool { (a.host, a.port) < (b.host, b.port) }
}

public struct KnownHostEntry: Hashable, Sendable, Identifiable {
    public enum Marker: String, Sendable { case certAuthority = "@cert-authority", revoked = "@revoked" }

    public let file: String
    public let line: Int
    public let marker: Marker?
    /// The comma-separated patterns, or a single "|1|salt|hash" value.
    public let patterns: [String]
    public let keyType: String
    public let key: String
    public let comment: String

    public var id: String { "\(file):\(line)" }
    public var isHashed: Bool { patterns.first?.hasPrefix("|") ?? false }

    /// Names that identify one machine. Wildcards, negations and hashes don't.
    public var concreteNames: [HostToken] {
        guard !isHashed else { return [] }
        return patterns
            .filter { !$0.hasPrefix("!") && !$0.contains("*") && !$0.contains("?") }
            .compactMap(HostToken.init)
            .filter { (try? InputCheck.host($0.host)) != nil }
    }

    /// Applies the patterns the way ssh does: any matching negation rules the line out.
    public func matches(_ name: String) -> Bool {
        !isHashed && HostPattern.list(patterns, matches: name)
    }

    public var fingerprint: String? { HostKeyFingerprint.sha256(base64Key: key) }
}

public enum HostKeyFingerprint {
    /// The same text ssh prints, such as "SHA256:abc…".
    public static func sha256(base64Key: String) -> String? {
        guard let data = Data(base64Encoded: base64Key), !data.isEmpty else { return nil }
        let digest = Data(SHA256.hash(data: data)).base64EncodedString()
        return "SHA256:" + digest.replacingOccurrences(of: "=", with: "")
    }

    public static func displayName(forKeyType type: String) -> String {
        switch type {
        case "ssh-ed25519": "Ed25519"
        case "ssh-rsa": "RSA"
        case "ssh-dss": "DSA"
        case let type where type.hasPrefix("ecdsa-sha2-nistp"): "ECDSA P-\(type.dropFirst("ecdsa-sha2-nistp".count))"
        case let type where type.hasPrefix("sk-ssh-ed25519"): "Ed25519 (security key)"
        case let type where type.hasPrefix("sk-ecdsa"): "ECDSA (security key)"
        case let type where type.hasPrefix("ssh-mldsa"): "ML-DSA hybrid"
        default: type
        }
    }
}

public enum HostPattern {
    public static func list(_ patterns: [String], matches name: String) -> Bool {
        var matched = false
        for pattern in patterns {
            if pattern.hasPrefix("!") {
                if matches(String(pattern.dropFirst()), name) { return false }
            } else if matches(pattern, name) {
                matched = true
            }
        }
        return matched
    }

    /// "*" and "?" wildcards, ignoring case.
    public static func matches(_ pattern: String, _ name: String) -> Bool {
        let p = Array(pattern.lowercased()), n = Array(name.lowercased())
        var pi = 0, ni = 0, star = -1, mark = 0
        while ni < n.count {
            if pi < p.count, p[pi] == "*" {
                star = pi; mark = ni; pi += 1
            } else if pi < p.count, p[pi] == "?" || p[pi] == n[ni] {
                pi += 1; ni += 1
            } else if star >= 0 {
                pi = star + 1; mark += 1; ni = mark
            } else {
                return false
            }
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}

public enum KnownHostsParser {
    public static func parse(_ text: String, file: String) -> [KnownHostEntry] {
        var entries: [KnownHostEntry] = []
        for (index, rawLine) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            var fields = rawLine.split(whereSeparator: { $0 == " " || $0 == "\t" })[...]
            guard let first = fields.first, !first.hasPrefix("#") else { continue }
            var marker: KnownHostEntry.Marker?
            if first.hasPrefix("@") {
                // ssh ignores a line with a marker it doesn't know, so don't list it either.
                guard let known = KnownHostEntry.Marker(rawValue: String(first)) else { continue }
                marker = known
                fields = fields.dropFirst()
            }
            guard fields.count >= 3 else { continue }
            let f = Array(fields)
            entries.append(KnownHostEntry(
                file: file, line: index + 1, marker: marker,
                patterns: f[0].split(separator: ",").map(String.init),
                keyType: String(f[1]), key: String(f[2]),
                comment: f.dropFirst(3).joined(separator: " ")
            ))
        }
        return entries
    }
}
