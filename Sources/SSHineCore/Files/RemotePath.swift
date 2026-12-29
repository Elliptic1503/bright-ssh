import Foundation

/// One file name on a server. Servers may use any bytes, so the text is only for showing and for names typed here.
public struct RemoteName: Hashable, Sendable {
    let bytes: [UInt8]

    /// Nil for anything that isn't the name of one file. A server could otherwise send "../.ssh/config"
    /// and have a download land there.
    init?(bytes: [UInt8]) {
        guard !bytes.isEmpty, !bytes.contains(0), !bytes.contains(UInt8(ascii: "/")), bytes != [46], bytes != [46, 46] else { return nil }
        self.bytes = bytes
    }

    /// Servers want accents in one piece, and macOS often hands them over in two.
    public init?(_ text: String) { self.init(bytes: Array(text.precomposedStringWithCanonicalMapping.utf8)) }

    /// Nothing in it can disguise the name, such as characters that turn the reading direction around.
    public var text: String {
        String(String.UnicodeScalarView(String(decoding: bytes, as: UTF8.self).unicodeScalars.map {
            [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) ? "\u{FFFD}" : $0
        }))
    }

    /// The name for a file on this Mac. It can't contain bytes that aren't text, or be too long.
    var localName: String {
        var name = String(decoding: bytes, as: UTF8.self)
        while name.utf8.count > 255 { name.removeLast() }
        return name
    }

    public var isHidden: Bool { bytes.first == UInt8(ascii: ".") }

    /// "report 2.txt" for "report.txt", as Finder does it.
    func numbered(_ number: Int) -> RemoteName {
        let dot = bytes.lastIndex(of: UInt8(ascii: ".")).flatMap { $0 > 0 ? $0 : nil } ?? bytes.endIndex
        return RemoteName(bytes: bytes[..<dot] + Array(" \(number)".utf8) + bytes[dot...]) ?? self
    }
}

/// An absolute path on a server.
public struct RemotePath: Hashable, Sendable {
    let bytes: [UInt8]

    static let root = RemotePath(bytes: [UInt8(ascii: "/")])

    init(bytes: [UInt8]) { self.bytes = bytes }

    /// Nil if it isn't absolute.
    public init?(_ text: String) {
        guard text.hasPrefix("/"), !text.utf8.contains(0) else { return nil }
        bytes = Array(text.utf8)
    }

    public func appending(_ name: RemoteName) -> RemotePath {
        RemotePath(bytes: (bytes.last == UInt8(ascii: "/") ? bytes : bytes + [UInt8(ascii: "/")]) + name.bytes)
    }

    private var parts: [ArraySlice<UInt8>] { bytes.split(separator: UInt8(ascii: "/")) }

    /// Nil for the top folder.
    public var name: RemoteName? { parts.last.flatMap { RemoteName(bytes: Array($0)) } }

    public var parent: RemotePath? {
        guard !parts.isEmpty else { return nil }
        return RemotePath(bytes: [UInt8(ascii: "/")] + Array(parts.dropLast().joined(separator: [UInt8(ascii: "/")])))
    }

    /// Every folder from the top down to this one.
    public var trail: [RemotePath] { (parent?.trail ?? []) + [self] }

    public var text: String { String(decoding: bytes, as: UTF8.self) }
    /// Safe to show.
    public var display: String { parts.isEmpty ? "/" : parts.map { "/" + (RemoteName(bytes: Array($0))?.text ?? "?") }.joined() }
    /// False if the text doesn't lead back to the same path.
    public var isText: Bool { Array(text.utf8) == bytes }
}
