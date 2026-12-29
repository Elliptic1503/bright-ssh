import Foundation

/// How far a transfer is. Safe to read from anywhere while it runs.
public final class TransferProgress: Sendable {
    public struct Numbers: Hashable, Sendable {
        public var bytes: UInt64, totalBytes: UInt64
        public var files: Int, totalFiles: Int
        public init(bytes: UInt64 = 0, totalBytes: UInt64 = 0, files: Int = 0, totalFiles: Int = 0) {
            self.bytes = bytes; self.totalBytes = totalBytes; self.files = files; self.totalFiles = totalFiles
        }
    }

    private let state = Locked(Numbers())
    public init() {}
    public var numbers: Numbers { state.value }
    /// For work that only counts files.
    public func addFile() { update { $0.files += 1 } }
    func update(_ change: (inout Numbers) -> Void) { state.update(change) }
}

/// What to do with files whose names are taken at the other end.
public enum ConflictChoice: Sendable { case replace, keepBoth, skip }

/// Everything one upload or download will do, worked out before anything is changed.
public struct TransferPlan: Sendable {
    public enum Direction: Sendable { case upload, download }

    struct File: Sendable {
        let local: String, remote: RemotePath
        let size: UInt64
        /// The name is taken at the other end.
        let isTaken: Bool
    }

    struct Folder: Sendable { let local: String, remote: RemotePath, mode: UInt32 }

    public let direction: Direction
    /// Only those that aren't there yet, from the top down.
    var folders: [Folder] = []
    var files: [File] = []
    /// What can't be copied, and why.
    public internal(set) var issues: [FileIssue] = []

    public var taken: [String] { files.filter(\.isTaken).map { direction == .upload ? $0.remote.display : $0.local } }
    public var isEmpty: Bool { files.isEmpty && folders.isEmpty }

    static let linkedFolder = "It's a link to a folder, and those aren't followed."
    static let special = "It isn't a normal file."
    static let brokenLink = "It's a link that leads nowhere."
    static let folderInTheWay = "There's a folder with that name already."
    static let fileInTheWay = "There's something else with that name already."
}

extension SFTPSession {
    // MARK: Planning

    /// Folders that exist at the other end are added to. Links to files count as files.
    public func planUpload(_ locals: [String], to folder: RemotePath) async throws -> TransferPlan {
        var plan = TransferPlan(direction: .upload)
        try await planUpload(locals, to: folder, exists: true, isTop: true, &plan)
        return plan
    }

    private func planUpload(_ locals: [String], to folder: RemotePath, exists: Bool, isTop: Bool, _ plan: inout TransferPlan) async throws {
        let present = exists ? Dictionary(try await list(folder).map { ($0.name, $0) }) { $1 } : [:]
        var claimed: Set<RemoteName> = []
        for local in locals.sorted() {
            try Task.checkCancellation()
            var info = stat(), link = stat()
            guard let name = RemoteName((local as NSString).lastPathComponent), lstat(local, &link) == 0, stat(local, &info) == 0 else {
                plan.issues.append(FileIssue(name: local, reason: TransferPlan.brokenLink))
                continue
            }
            // Two names that only differ in how their accents are stored would end up as one.
            guard claimed.insert(name).inserted else { plan.issues.append(FileIssue(name: local, reason: TransferPlan.fileInTheWay)); continue }
            let there = present[name], remote = folder.appending(name)
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                if let there, there.real.kind != .file || (there.isLink && there.destination == nil) {
                    plan.issues.append(FileIssue(name: local, reason: there.isFolder ? TransferPlan.folderInTheWay : TransferPlan.fileInTheWay))
                } else {
                    plan.files.append(.init(local: local, remote: remote, size: UInt64(info.st_size), isTaken: there != nil))
                }
            // Following these could go round in circles.
            case S_IFDIR where !isTop && link.st_mode & S_IFMT == S_IFLNK: plan.issues.append(FileIssue(name: local, reason: TransferPlan.linkedFolder))
            case S_IFDIR:
                if let there, !there.isFolder { plan.issues.append(FileIssue(name: local, reason: TransferPlan.fileInTheWay)); continue }
                if there == nil { plan.folders.append(.init(local: local, remote: remote, mode: UInt32(info.st_mode & 0o777) | 0o700)) }
                do {
                    let children = try FileManager.default.contentsOfDirectory(atPath: local).filter { $0 != ".DS_Store" }
                    try await planUpload(children.map { local + "/" + $0 }, to: remote, exists: there != nil, isTop: false, &plan)
                } catch let error as CocoaError { plan.issues.append(FileIssue(local, error)) }
            default: plan.issues.append(FileIssue(name: local, reason: TransferPlan.special))
            }
        }
    }

    public func planDownload(_ items: [RemoteItem], to folder: String) async throws -> TransferPlan {
        var plan = TransferPlan(direction: .download)
        for item in items { try await planDownload(item, to: folder + "/" + item.name.localName, isTop: true, &plan) }
        return plan
    }

    /// For Finder, which chooses the name itself.
    public func planDownload(_ item: RemoteItem, as local: String) async throws -> TransferPlan {
        var plan = TransferPlan(direction: .download)
        try await planDownload(item, to: local, isTop: true, &plan)
        return plan
    }

    private func planDownload(_ item: RemoteItem, to local: String, isTop: Bool, _ plan: inout TransferPlan) async throws {
        try Task.checkCancellation()
        var info = stat()
        let isThere = lstat(local, &info) == 0, isFolderThere = isThere && stat(local, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
        func refuse(_ reason: String) { plan.issues.append(FileIssue(name: item.path.display, reason: reason)) }
        if item.isLink, item.destination == nil { return refuse(TransferPlan.brokenLink) }
        switch item.real.kind {
        case .file:
            if isThere, isFolderThere || info.st_mode & S_IFMT != S_IFREG { return refuse(isFolderThere ? TransferPlan.folderInTheWay : TransferPlan.fileInTheWay) }
            plan.files.append(.init(local: local, remote: item.path, size: item.real.size ?? 0, isTaken: isThere))
        case .folder:
            if item.isLink, !isTop { return refuse(TransferPlan.linkedFolder) }
            if isThere, !isFolderThere { return refuse(TransferPlan.fileInTheWay) }
            if !isThere { plan.folders.append(.init(local: local, remote: item.path, mode: 0o777)) }
            do {
                for child in try await list(item.path).sorted(by: { $0.name.text < $1.name.text }) {
                    try await planDownload(child, to: local + "/" + child.name.localName, isTop: false, &plan)
                }
            } catch let status as SFTPStatus { refuse(status.localizedDescription) }
        case .link, .other: refuse(TransferPlan.special)
        }
    }

    // MARK: Copying

    /// Copies everything in the plan and returns what didn't work. Throws only if nothing more can be done:
    /// when it's cancelled, or when the connection has gone.
    public func run(_ plan: TransferPlan, conflicts: ConflictChoice, progress: TransferProgress) async throws -> [FileIssue] {
        let files = plan.files.filter { !$0.isTaken || conflicts != .skip }
        progress.update { $0.totalFiles = files.count; $0.totalBytes = files.reduce(0) { $0 &+ $1.size } }
        var issues = plan.issues
        for folder in plan.folders {
            try Task.checkCancellation()
            do {
                switch plan.direction {
                case .upload: try await makeFolder(folder.remote, mode: folder.mode)
                case .download:
                    if mkdir(folder.local, mode_t(folder.mode)) != 0, errno != EEXIST { throw FileIssue(name: folder.local, reason: Self.reason()) }
                }
            } catch where !isOver(error) { issues.append(FileIssue(plan.direction == .upload ? folder.remote.display : folder.local, error)) }
        }
        let results = await mapConcurrently(files, limit: 4) { file in
            await Result { () async throws -> FileIssue? in
                do {
                    switch plan.direction {
                    case .upload: try await self.upload(file, conflicts, progress)
                    case .download: try await self.download(file, conflicts, progress)
                    }
                    progress.update { $0.files += 1 }
                    return nil
                } catch where !self.isOver(error) { return FileIssue(plan.direction == .upload ? file.local : file.remote.display, error) }
            }
        }
        return issues + (try results.compactMap { try $0.get() })
    }

    /// True if there's no point in going on with the next file.
    private func isOver(_ error: any Error) -> Bool { error is CancellationError || error is SFTPError || end != nil }

    static func reason() -> String { String(cString: strerror(errno)) + "." }

    static let block = 32768

    /// Runs `work` for every block of a file, many at a time. Without a size it's one after the other, until `work` returns false.
    private func eachBlock(of size: UInt64?, _ work: @escaping @Sendable (UInt64) async throws -> Bool) async throws {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            var offset: UInt64 = 0, running = 0, isDone = false
            while true {
                while !isDone, size.map({ offset < $0 && running < 64 }) ?? (running == 0) {
                    let start = offset
                    group.addTask { [limiter] in
                        await limiter.enter()
                        let result = await Result { try await work(start) }
                        await limiter.leave()
                        return try result.get()
                    }
                    offset += UInt64(Self.block)
                    running += 1
                }
                guard running > 0, let goesOn = try await group.next() else { return }
                running -= 1
                if !goesOn { isDone = true }
            }
        }
    }

    // MARK: Uploading

    /// The new file is written next to where it belongs and moved there once it's complete, so whatever happens
    /// on the way, the old one stays as it was.
    private func upload(_ file: TransferPlan.File, _ conflicts: ConflictChoice, _ progress: TransferProgress) async throws {
        let descriptor = open(file.local, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        var before = stat()
        guard descriptor >= 0, fstat(descriptor, &before) == 0 else { throw FileIssue(name: file.local, reason: Self.reason()) }
        let source = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard before.st_mode & S_IFMT == S_IFREG else { throw FileIssue(name: file.local, reason: TransferPlan.special) }

        let replaces = file.isTaken && conflicts == .replace
        // Behind a link, it's the real file that gets replaced.
        let target = replaces ? try await resolve(file.remote) : file.remote
        let old = replaces ? try await look(at: target) : nil
        guard let folder = target.parent, let name = target.name, old.map({ $0.kind == .file }) ?? true else {
            throw FileIssue(name: file.remote.display, reason: TransferPlan.fileInTheWay)
        }
        let part = folder.appending(Self.partName()), mode = UInt32(before.st_mode & 0o777)
        // Nobody else gets to read a private file while it's on its way.
        let handle = try await handle(.open) { $0.adding(part).adding(UInt32(0x2A)).adding(SFTPAttributes(mode: old == nil ? mode : 0o600)) }
        var isOpen = true
        do {
            let size = UInt64(before.st_size)
            try await eachBlock(of: size) { offset in
                let data = try Self.read(source.fileDescriptor, at: offset, count: Int(min(UInt64(Self.block), size - offset)), name: file.local)
                try await self.perform(.write) { $0.adding(handle).adding(offset).adding(data) }
                progress.update { $0.bytes += UInt64(data.count) }
                return true
            }
            var after = stat()
            guard fstat(source.fileDescriptor, &after) == 0, after.st_size == before.st_size,
                  after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec, after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec else {
                throw FileIssue(name: file.local, reason: "It changed while it was being copied.")
            }
            let new = try await attributes(.fstat) { $0.adding(handle) }
            guard new.size == nil || new.size == size else { throw FileIssue(name: file.local, reason: "It didn't arrive in one piece.") }
            if let old {
                if let user = old.user, let group = old.group, user != new.user || group != new.group {
                    do { try await perform(.fsetstat) { $0.adding(handle).adding(SFTPAttributes(user: user, group: group)) } } catch let status as SFTPStatus {
                        throw FileIssue(name: file.remote.display, reason: "It belongs to someone else, and replacing it would change that. (\(status.localizedDescription))")
                    }
                }
                // After the owner, because changing that clears some of these.
                if let permissions = old.permissions { try await perform(.fsetstat) { $0.adding(handle).adding(SFTPAttributes(mode: permissions)) } }
            }
            // Not every server allows this, and it isn't worth failing for.
            let modified = UInt32(clamping: before.st_mtimespec.tv_sec)
            do { try await perform(.fsetstat) { $0.adding(handle).adding(SFTPAttributes(modified: modified)) } } catch is SFTPStatus {}
            // Otherwise a power cut could leave an empty file with the old one's name.
            if replaces, supports("fsync@openssh.com") {
                try await perform(.extended) { $0.adding("fsync@openssh.com".utf8).adding(handle) }
            }
            isOpen = false
            // Some disks only report now that they were full.
            try await perform(.close) { $0.adding(handle) }
            if replaces { try await replace(target, with: part) } else { try await place(part, in: folder, as: name, numbering: file.isTaken) }
        } catch {
            // Also after a cancellation, and without holding up anyone.
            Task.detached { [isOpen] in
                if isOpen { try? await self.perform(.close) { $0.adding(handle) } }
                try? await self.perform(.remove) { $0.adding(part) }
            }
            if end != nil { throw FileIssue(name: file.local, reason: "The connection was lost. An unfinished copy called \(part.display) may be left on the server.") }
            throw error
        }
    }

    private static func partName() -> RemoteName {
        RemoteName(".sshine-\(UUID().uuidString.lowercased().prefix(13)).part")!
    }

    /// Moves a finished file to its name, or to the next free number.
    private func place(_ part: RemotePath, in folder: RemotePath, as name: RemoteName, numbering: Bool) async throws {
        for number in 1...1000 {
            let path = folder.appending(number == 1 ? name : name.numbered(number))
            // Some servers would replace what's there, so look first.
            if try await ifExists(path) == nil {
                do { return try await rename(part, to: path) } catch let error as FileExists { if !numbering { throw error } }
            } else if !numbering { throw FileExists(name: name.text) }
        }
        throw FileExists(name: name.text)
    }

    /// Puts a finished file in the place of another, in a single step if the server can.
    private func replace(_ path: RemotePath, with part: RemotePath) async throws {
        if supports("posix-rename@openssh.com") {
            return try await perform(.extended) { $0.adding("posix-rename@openssh.com".utf8).adding(part).adding(path) }
        }
        // Without that, the old file steps aside first, and comes back if the new one can't take its place.
        guard let folder = path.parent else { throw SFTPError.malformed }
        let aside = folder.appending(Self.partName())
        try await rename(path, to: aside)
        do { try await rename(part, to: path) } catch {
            // Not cancelled along with everything else, because this puts back someone's file.
            let isBack = await Task.detached { await Result { try await self.rename(aside, to: path) } }.value
            if case .failure = isBack { throw FileIssue(name: path.display, reason: "It couldn't be replaced. The old file is now called \(aside.display).") }
            throw error
        }
        Task.detached { try? await self.perform(.remove) { $0.adding(aside) } }
    }

    private static func read(_ descriptor: Int32, at offset: UInt64, count: Int, name: String) throws -> Data {
        var data = Data(count: count), done = 0
        while done < count {
            let got = data.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress! + done, count - done, off_t(offset) + off_t(done)) }
            if got < 0, errno == EINTR { continue }
            guard got >= 0 else { throw FileIssue(name: name, reason: reason()) }
            guard got > 0 else { throw FileIssue(name: name, reason: "It changed while it was being copied.") }
            done += got
        }
        return data
    }

    // MARK: Downloading

    private func download(_ file: TransferPlan.File, _ conflicts: ConflictChoice, _ progress: TransferProgress) async throws {
        let replaces = file.isTaken && conflicts == .replace
        let target = replaces ? try SafeFile.real(file.local) : file.local
        if replaces { try SafeFile.checkReplaceable(target) }
        let handle = try await handle(.open) { $0.adding(file.remote).adding(UInt32(1)).adding(SFTPAttributes()) }
        defer { release(handle) }
        let info = try await attributes(.fstat) { $0.adding(handle) }
        guard info.kind == .file else { throw FileIssue(name: file.remote.display, reason: TransferPlan.special) }

        let folder = (target as NSString).deletingLastPathComponent, part = folder + "/" + Self.partName().text
        let descriptor = open(part, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw FileIssue(name: folder, reason: Self.reason()) }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var isInPlace = false
        defer { if !isInPlace { unlink(part) } }

        // A file that's being added to, such as a log, is copied as long as it was at the start. Files in /proc say
        // they're empty, so those are read until the server says there's no more.
        let size = info.size.flatMap { $0 > 0 ? $0 : nil }
        try await eachBlock(of: size) { offset in
            let count = size.map { Int(min(UInt64(Self.block), $0 - offset)) } ?? Self.block
            var done = 0
            while done < count {
                let position = offset + UInt64(done), missing = count - done
                let reply = try await self.send(.read) { $0.adding(handle).adding(position).adding(UInt32(missing)) }
                if case .status(let status) = reply {
                    guard status.code == SFTPStatus.endOfFile else { throw status }
                    if size != nil { throw FileIssue(name: file.remote.display, reason: "It changed while it was being copied.") }
                    return false
                }
                guard case .data(let data) = reply, !data.isEmpty, data.count <= missing else { throw SFTPError.malformed }
                try Self.write(data, to: output.fileDescriptor, at: position, name: target)
                progress.update { $0.bytes += UInt64(data.count) }
                done += data.count
            }
            return true
        }

        // Like a file made here, but as runnable as it was there.
        fchmod(output.fileDescriptor, mode_t(info.permissions ?? 0o644) & 0o777 & ~Self.umask | 0o600)
        if let modified = info.modified {
            let time = timeval(tv_sec: Int(modified), tv_usec: 0)
            futimes(output.fileDescriptor, [time, time])
        }
        if replaces {
            guard fsync(output.fileDescriptor) == 0, Darwin.rename(part, target) == 0 else { throw FileIssue(name: target, reason: Self.reason()) }
        } else {
            let name = RemoteName((target as NSString).lastPathComponent)
            var number = 1
            while renamex_np(part, number == 1 ? target : folder + "/" + (name?.numbered(number).localName ?? "\(number)"), UInt32(RENAME_EXCL)) != 0 {
                // Taken after all, perhaps because the server has two names that are the same on this Mac.
                guard errno == EEXIST, number < 1000 else { throw FileIssue(name: target, reason: Self.reason()) }
                number += 1
            }
        }
        isInPlace = true
    }

    private static let umask: mode_t = {
        // The only way to read it is to change it.
        let mask = Darwin.umask(0o077)
        _ = Darwin.umask(mask)
        return mask
    }()

    private static func write(_ data: Data, to descriptor: Int32, at offset: UInt64, name: String) throws {
        try data.withUnsafeBytes { buffer in
            var done = 0
            while done < buffer.count {
                let count = pwrite(descriptor, buffer.baseAddress! + done, buffer.count - done, off_t(offset) + off_t(done))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw FileIssue(name: name, reason: reason()) }
                done += count
            }
        }
    }
}
