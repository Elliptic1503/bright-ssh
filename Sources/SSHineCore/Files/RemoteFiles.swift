import Foundation

/// A file or folder on a server, as a list shows it.
public struct RemoteItem: Hashable, Identifiable, Sendable {
    public let name: RemoteName
    public let path: RemotePath
    /// For a link, those of the link itself.
    public let attributes: SFTPAttributes
    /// For a link that leads somewhere, those of what it leads to.
    public let destination: SFTPAttributes?
    /// Names if the server gave them, otherwise numbers.
    public let owner: String

    public var id: RemotePath { path }
    public var isLink: Bool { attributes.kind == .link }
    /// Seen through a link.
    public var real: SFTPAttributes { destination ?? attributes }
    public var isFolder: Bool { real.kind == .folder }
}

/// What a problem was about, for a list of everything that didn't work.
public struct FileIssue: Error, Hashable, Sendable, LocalizedError {
    public let name: String
    public let reason: String
    public init(name: String, reason: String) { self.name = name; self.reason = reason }
    public var errorDescription: String? { "“\(name)”: \(reason)" }

    init(_ name: String, _ error: any Error) {
        self.init(name: name, reason: (error as? FileIssue)?.reason ?? error.localizedDescription)
    }
}

extension SFTPSession {
    // MARK: Single requests

    func attributes(_ kind: SFTPKind, _ build: (SFTPPacket) -> SFTPPacket) async throws -> SFTPAttributes {
        switch try await send(kind, build) {
        case .attributes(let attributes): return attributes
        case .status(let status) where status.code != SFTPStatus.ok: throw status
        default: throw SFTPError.malformed
        }
    }

    func handle(_ kind: SFTPKind, _ build: (SFTPPacket) -> SFTPPacket) async throws -> Data {
        switch try await send(kind, build) {
        case .handle(let handle): return handle
        case .status(let status) where status.code != SFTPStatus.ok: throw status
        default: throw SFTPError.malformed
        }
    }

    /// Of the thing itself, even if it's a link.
    public func look(at path: RemotePath) async throws -> SFTPAttributes { try await attributes(.lstat) { $0.adding(path) } }
    /// Of what a link leads to.
    public func follow(_ path: RemotePath) async throws -> SFTPAttributes { try await attributes(.stat) { $0.adding(path) } }

    /// Nil if there's nothing with that name. Any other problem is an error.
    func ifExists(_ path: RemotePath) async throws -> SFTPAttributes? {
        do { return try await look(at: path) } catch let status as SFTPStatus where status.code == SFTPStatus.noSuchFile { return nil }
    }

    /// Without links and dots.
    public func resolve(_ path: RemotePath) async throws -> RemotePath { try await realPath(path.bytes) }
    /// Where the login ends up, normally the home folder.
    public func home() async throws -> RemotePath { try await realPath([UInt8(ascii: ".")]) }

    private func realPath(_ bytes: [UInt8]) async throws -> RemotePath {
        switch try await send(.realpath, { $0.adding(bytes) }) {
        case .names(let entries):
            guard entries.count == 1, entries[0].name.first == UInt8(ascii: "/"), !entries[0].name.contains(0) else { throw SFTPError.malformed }
            return RemotePath(bytes: entries[0].name)
        case .status(let status) where status.code != SFTPStatus.ok: throw status
        default: throw SFTPError.malformed
        }
    }

    // MARK: Lists

    /// What's in a folder, in no particular order.
    public func list(_ folder: RemotePath, followsLinks: Bool = true) async throws -> [RemoteItem] {
        let handle = try await handle(.opendir) { $0.adding(folder) }
        defer { release(handle) }
        var items: [RemoteItem] = []
        reading: while true {
            switch try await send(.readdir, { $0.adding(handle) }) {
            case .names(let entries):
                // Names that couldn't be a file here, such as "a/b", are left out along with "." and "..".
                items += entries.compactMap { entry in
                    RemoteName(bytes: entry.name).map {
                        RemoteItem(name: $0, path: folder.appending($0), attributes: entry.attributes, destination: nil, owner: Self.owner(entry))
                    }
                }
            case .status(let status):
                guard status.code == SFTPStatus.endOfFile else { throw status }
                break reading
            default: throw SFTPError.malformed
            }
        }
        guard followsLinks else { return items }
        return await mapConcurrently(items, limit: 16) { item in
            guard item.isLink, let destination = try? await self.follow(item.path) else { return item }
            return RemoteItem(name: item.name, path: item.path, attributes: item.attributes, destination: destination, owner: item.owner)
        }
    }

    /// The protocol only has numbers. OpenSSH also sends a line like "ls -l" prints, meant for people, with the names in it.
    private static func owner(_ entry: SFTPReply.Entry) -> String {
        let parts = entry.long.split(separator: " ", maxSplits: 4)
        if parts.count == 5, parts[0].count >= 10, Int(parts[1]) != nil || parts[1] == "?" {
            return InputCheck.printable("\(parts[2]):\(parts[3])", limit: 80)
        }
        guard let user = entry.attributes.user, let group = entry.attributes.group else { return "" }
        return "\(user):\(group)"
    }

    /// Closes a file without waiting, for when the outcome doesn't matter. It also happens after a cancellation.
    func release(_ handle: Data) { Task.detached { [weak self] in try? await self?.perform(.close) { $0.adding(handle) } } }

    // MARK: Changes

    public func makeFolder(_ path: RemotePath, mode: UInt32? = nil) async throws {
        do { try await perform(.mkdir) { $0.adding(path).adding(SFTPAttributes(mode: mode)) } } catch {
            throw try await explained(error, blocking: path)
        }
    }

    /// Never replaces anything.
    public func rename(_ path: RemotePath, to newPath: RemotePath) async throws {
        // On a disk that ignores case, a name may only be "taken" by the file itself. The server sorts that out.
        do { try await perform(.rename) { $0.adding(path).adding(newPath) } } catch {
            throw try await explained(error, blocking: newPath)
        }
    }

    /// OpenSSH only says "Failure" when a name is taken.
    private func explained(_ error: any Error, blocking path: RemotePath) async throws -> any Error {
        guard let status = error as? SFTPStatus, status.code != SFTPStatus.permissionDenied, status.code != SFTPStatus.noSuchFile,
              try await ifExists(path) != nil else { return error }
        return FileExists(name: path.name?.text ?? "/")
    }

    public func setPermissions(_ permissions: UInt32, of path: RemotePath) async throws {
        try await perform(.setstat) { $0.adding(path).adding(SFTPAttributes(mode: permissions & 0o7777)) }
    }

    /// Deletes a file, or a folder with everything in it. Links are deleted, not followed.
    /// Goes on after a problem, and returns what couldn't be deleted.
    public func delete(_ item: RemoteItem, deleted: @escaping @Sendable () -> Void = {}) async throws -> [FileIssue] {
        do {
            if item.attributes.kind == .folder {
                let children = try await list(item.path, followsLinks: false)
                let files = children.filter { $0.attributes.kind != .folder }, folders = children.filter { $0.attributes.kind == .folder }
                var issues = try await mapConcurrently(files, limit: 16) { file in
                    await Result { try await self.delete(file, deleted: deleted) }
                }.flatMap { try $0.get() }
                for folder in folders { issues += try await delete(folder, deleted: deleted) }
                // It isn't empty, and the reason is already known.
                if !issues.isEmpty { return issues }
                try await perform(.rmdir) { $0.adding(item.path) }
            } else {
                try await perform(.remove) { $0.adding(item.path) }
            }
            deleted()
            return []
        } catch let status as SFTPStatus { return [FileIssue(item.path.display, status)] }
    }
}

extension Result where Failure == any Error, Success: Sendable {
    init(_ work: @Sendable () async throws -> Success) async {
        do { self = .success(try await work()) } catch { self = .failure(error) }
    }
}

struct FileExists: Error, LocalizedError {
    let name: String
    var errorDescription: String? { "There's already something called “\(name)” there." }
}
