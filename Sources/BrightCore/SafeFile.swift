import Darwin
import Foundation

public enum FileChangeError: Error, Equatable, LocalizedError {
    case changedMeanwhile(String)
    case notYours(String)
    case hardLinked(String)
    case brokenLink(String)
    case failed(String, String)

    public var errorDescription: String? {
        switch self {
        case .changedMeanwhile(let path): "\(path) changed while you were looking at it, so nothing was written. Please try again."
        case .notYours(let path): "\(path) is managed by something else: you can't write to it. Nothing was changed."
        case .hardLinked(let path): "\(path) is hard-linked to another file, and replacing it would separate the two. Nothing was changed."
        case .brokenLink(let path): "\(path) is a link to a file that doesn't exist. Nothing was changed."
        case .failed(let what, let reason): "Couldn't \(what): \(reason)."
        }
    }
}

/// Replaces files whole or not at all, keeping permissions, access lists, extended attributes and symlinks.
enum SafeFile {
    private static func fail(_ what: String) -> FileChangeError { .failed(what, String(cString: strerror(errno))) }

    /// The file behind any symlinks, so the link itself is never replaced.
    static func real(_ path: String) throws -> String {
        if let pointer = realpath(path, nil) {
            defer { free(pointer) }
            return String(cString: pointer)
        }
        var info = stat()
        if lstat(path, &info) == 0 { throw FileChangeError.brokenLink(path) }
        let url = URL(fileURLWithPath: path)
        guard let parent = realpath(url.deletingLastPathComponent().path, nil) else { return path }
        defer { free(parent) }
        return String(cString: parent) + "/" + url.lastPathComponent
    }

    /// Nil if there's no such file. Any other problem is an error, never mistaken for an empty file.
    static func read(_ path: String) throws -> Data? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw fail("read \(path)")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        return try handle.readToEnd() ?? Data()
    }

    static func checkReplaceable(_ path: String) throws {
        var info = stat()
        guard stat(path, &info) == 0 else {
            guard errno == ENOENT else { throw fail("read \(path)") }
            return
        }
        guard info.st_uid == getuid(), access(path, W_OK) == 0,
              access((path as NSString).deletingLastPathComponent, W_OK) == 0 else { throw FileChangeError.notYours(path) }
        guard info.st_nlink == 1 else { throw FileChangeError.hardLinked(path) }
    }

    /// `expected` is what the file held when the change was worked out.
    static func replace(_ path: String, with data: Data, expecting expected: Data?) throws {
        let path = try real(path)
        try checkReplaceable(path)
        let folder = (path as NSString).deletingLastPathComponent
        var template = Array("\(folder)/.brightssh-XXXXXX".utf8CString)
        // mkstemp makes the file with mode 0600.
        let descriptor = mkstemp(&template)
        guard descriptor >= 0 else { throw fail("write to \(folder)") }
        let temporary = String(decoding: template.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self)
        var finished = false
        defer {
            close(descriptor)
            if !finished { unlink(temporary) }
        }
        try write(data, to: descriptor, path: path)

        var info = stat()
        if stat(path, &info) == 0 {
            guard copyfile(path, temporary, nil, copyfile_flags_t(COPYFILE_ACL | COPYFILE_XATTR)) == 0,
                  fchmod(descriptor, info.st_mode & 0o7777) == 0 else { throw fail("keep the permissions of \(path)") }
        }
        guard fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 else { throw fail("write \(path)") }
        // The last moment to notice that someone else has just saved the file.
        guard try read(path) == expected else { throw FileChangeError.changedMeanwhile(path) }
        guard rename(temporary, path) == 0 else { throw fail("replace \(path)") }
        finished = true
    }

    /// Fails if the file already exists.
    static func create(_ path: String, with data: Data, likePermissionsOf original: String) throws {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw fail("create \(path)") }
        defer { close(descriptor) }
        var info = stat()
        if stat(original, &info) == 0 { fchmod(descriptor, info.st_mode & 0o777) }
        do { try write(data, to: descriptor, path: path) } catch { unlink(path); throw error }
        fsync(descriptor)
    }

    private static func write(_ data: Data, to descriptor: Int32, path: String) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw fail("write \(path)") }
                offset += count
            }
        }
    }
}
