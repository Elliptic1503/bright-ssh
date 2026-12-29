import Foundation

/// The messages of SFTP version 3, which is what OpenSSH speaks. draft-ietf-secsh-filexfer-02 describes them.
enum SFTPKind: UInt8 {
    case initialise = 1, version, open, close, read, write, lstat, fstat, setstat, fsetstat, opendir, readdir, remove, mkdir, rmdir,
         realpath, stat, rename
    case status = 101, handle, data, names, attributes
    case extended = 200, extendedReply
}

/// The server's answer to a request that didn't work.
public struct SFTPStatus: Error, Hashable, Sendable, LocalizedError {
    public let code: UInt32
    let message: String

    static let ok: UInt32 = 0, endOfFile: UInt32 = 1, noSuchFile: UInt32 = 2, permissionDenied: UInt32 = 3, failure: UInt32 = 4, unsupported: UInt32 = 8

    public var errorDescription: String? {
        switch code {
        case Self.noSuchFile: "It isn't there any more."
        case Self.permissionDenied: "You don't have permission for that on the server."
        case Self.unsupported: "The server doesn't support that."
        // OpenSSH calls nearly everything else "Failure".
        default: message.isEmpty || message == "Failure" ? "The server refused, without saying why." : "The server said: \(message)"
        }
    }
}

public enum SFTPError: Error, Hashable, Sendable, LocalizedError {
    /// The server broke the rules of the protocol.
    case malformed
    /// Something other than SFTP came back, usually text from a login script.
    case notSFTP
    case unavailable
    case ended(LoginProblem)

    public var errorDescription: String? {
        switch self {
        case .malformed: "The server sent something that doesn't follow the SFTP rules, so the connection was closed."
        case .notSFTP: "The server sent text where SFTP was expected. A login script there, such as .bashrc, probably prints something."
        case .unavailable: "The server doesn't offer SFTP. It may be turned off in its sshd settings."
        case .ended(let problem): problem.explanation
        }
    }
}

public struct SFTPAttributes: Hashable, Sendable {
    public var size: UInt64?
    public var user: UInt32?
    public var group: UInt32?
    /// Includes the bits that say what kind of file it is.
    public var mode: UInt32?
    public var modified: UInt32?

    public init(size: UInt64? = nil, user: UInt32? = nil, group: UInt32? = nil, mode: UInt32? = nil, modified: UInt32? = nil) {
        self.size = size; self.user = user; self.group = group; self.mode = mode; self.modified = modified
    }

    public enum Kind: Hashable, Sendable { case file, folder, link, other }

    public var kind: Kind {
        switch (mode ?? 0) & 0o170000 {
        case 0o100000: .file
        case 0o040000: .folder
        case 0o120000: .link
        // Some servers leave the kind out. Reading a file is the harmless guess, and a folder will refuse it.
        case 0: .file
        default: .other
        }
    }

    public var permissions: UInt32? { mode.map { $0 & 0o7777 } }

    /// As "ls -l" shows them, such as "drwxr-xr-x".
    public var permissionText: String {
        guard let mode else { return "" }
        let kind: Character = switch mode & 0o170000 {
        case 0o040000: "d"
        case 0o120000: "l"
        case 0o060000: "b"
        case 0o020000: "c"
        case 0o010000: "p"
        case 0o140000: "s"
        default: "-"
        }
        var text = [kind] + (0..<9).map { mode & (0o400 >> UInt32($0)) != 0 ? Array("rwxrwxrwx")[$0] : "-" }
        for (bit, place, letter) in [(UInt32(0o4000), 3, "s"), (0o2000, 6, "s"), (0o1000, 9, "t")] where mode & bit != 0 {
            text[place] = Character(text[place] == "x" ? letter : letter.uppercased())
        }
        return String(text)
    }

    public var date: Date? { modified.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
}

/// Builds one message.
struct SFTPPacket {
    /// The length and the request number are filled in when it's sent.
    private(set) var bytes: Data

    init(_ kind: SFTPKind) {
        bytes = Data(count: 4)
        bytes.append(kind.rawValue)
        bytes.append(Data(count: 4))
    }

    static let start: Data = {
        var data = Data([0, 0, 0, 5, SFTPKind.initialise.rawValue])
        data.append(contentsOf: [0, 0, 0, 3])
        return data
    }()

    func adding(_ value: UInt32) -> Self { adding(raw: value.bigEndian) }
    func adding(_ value: UInt64) -> Self { adding(raw: value.bigEndian) }

    private func adding(raw value: some FixedWidthInteger) -> Self {
        var copy = self
        withUnsafeBytes(of: value) { copy.bytes.append(contentsOf: $0) }
        return copy
    }

    func adding(_ string: some Collection<UInt8>) -> Self {
        var copy = adding(UInt32(string.count))
        copy.bytes.append(contentsOf: string)
        return copy
    }

    func adding(_ path: RemotePath) -> Self { adding(path.bytes) }

    func adding(_ attributes: SFTPAttributes) -> Self {
        var flags: UInt32 = 0
        if attributes.size != nil { flags |= 1 }
        if attributes.user != nil, attributes.group != nil { flags |= 2 }
        if attributes.mode != nil { flags |= 4 }
        if attributes.modified != nil { flags |= 8 }
        var copy = adding(flags)
        if let size = attributes.size { copy = copy.adding(size) }
        if let user = attributes.user, let group = attributes.group { copy = copy.adding(user).adding(group) }
        if let mode = attributes.mode { copy = copy.adding(mode) }
        // The time of the last access has to come along.
        if let modified = attributes.modified { copy = copy.adding(modified).adding(modified) }
        return copy
    }

    func finished(id: UInt32) -> Data {
        var data = bytes
        withUnsafeBytes(of: UInt32(data.count - 4).bigEndian) { data.replaceSubrange(0..<4, with: $0) }
        withUnsafeBytes(of: id.bigEndian) { data.replaceSubrange(5..<9, with: $0) }
        return data
    }
}

/// Reads one message. Everything in it comes from the server, so every length is checked.
struct SFTPReader {
    private var rest: Data

    init(_ data: Data) { rest = data }

    var isAtEnd: Bool { rest.isEmpty }

    private mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, count <= rest.count else { throw SFTPError.malformed }
        defer { rest = rest.dropFirst(count) }
        return rest.prefix(count)
    }

    mutating func byte() throws -> UInt8 { try take(1).first! }
    mutating func number() throws -> UInt32 { try take(4).reduce(0) { $0 << 8 | UInt32($1) } }
    mutating func bigNumber() throws -> UInt64 { try take(8).reduce(0) { $0 << 8 | UInt64($1) } }
    mutating func string() throws -> Data { try take(Int(number())) }

    mutating func attributes() throws -> SFTPAttributes {
        var attributes = SFTPAttributes()
        let flags = try number()
        if flags & 1 != 0 { attributes.size = try bigNumber() }
        if flags & 2 != 0 { attributes.user = try number(); attributes.group = try number() }
        if flags & 4 != 0 { attributes.mode = try number() }
        if flags & 8 != 0 { _ = try number(); attributes.modified = try number() }
        if flags & 0x8000_0000 != 0 {
            for _ in 0..<(try number()) { _ = try string(); _ = try string() }
        }
        return attributes
    }
}

enum SFTPReply: Sendable {
    struct Entry: Sendable { let name: [UInt8], long: String, attributes: SFTPAttributes }

    case status(SFTPStatus), handle(Data), data(Data), names([Entry]), attributes(SFTPAttributes), extended

    /// `message` starts after the request number.
    init(_ kind: SFTPKind, _ reader: inout SFTPReader) throws {
        switch kind {
        case .status:
            let code = try reader.number()
            // Old servers leave out the text.
            let message = reader.isAtEnd ? Data() : try reader.string()
            self = .status(SFTPStatus(code: code, message: InputCheck.printable(String(decoding: message, as: UTF8.self), limit: 300)))
        case .handle: self = .handle(Data(try reader.string()))
        case .data: self = .data(try reader.string())
        case .names:
            let count = try reader.number()
            var entries: [Entry] = []
            for _ in 0..<count {
                entries.append(Entry(name: Array(try reader.string()), long: String(decoding: try reader.string(), as: UTF8.self), attributes: try reader.attributes()))
            }
            self = .names(entries)
        case .attributes: self = .attributes(try reader.attributes())
        case .extendedReply: self = .extended
        default: throw SFTPError.malformed
        }
    }
}
