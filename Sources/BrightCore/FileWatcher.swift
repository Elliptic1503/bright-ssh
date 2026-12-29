import CoreServices
import Foundation

/// Reports changes to particular files, including ones that are replaced or don't exist yet.
/// It watches the folders, because an atomic save swaps the file itself.
public final class FileWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let files: Set<String>
    private let folders: Set<String>
    private let onChange: @Sendable () -> Void

    public init?(files: [String], folders: [String], onChange: @escaping @Sendable () -> Void) {
        func real(_ path: String) -> String {
            // The file may not exist yet, so resolve its folder.
            let url = URL(fileURLWithPath: path)
            let parent = url.deletingLastPathComponent().path
            return (realpath(parent, nil).map { pointer in defer { free(pointer) }; return String(cString: pointer) } ?? parent)
                + "/" + url.lastPathComponent
        }
        func target(_ path: String) -> String? {
            realpath(path, nil).map { pointer in defer { free(pointer) }; return String(cString: pointer) }
        }
        // Watch both a symlink and the file it points to.
        self.files = Set(files.map(real) + files.compactMap(target))
        self.folders = Set(folders.compactMap(target))
        self.onChange = onChange
        let watched = Set(self.files.map { ($0 as NSString).deletingLastPathComponent }).union(self.folders)
            .filter { FileManager.default.fileExists(atPath: $0) }
        guard !watched.isEmpty else { return nil }

        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info, let paths = unsafeBitCast(paths, to: NSArray.self) as? [String] else { return }
            Unmanaged<FileWatcher>.fromOpaque(info).takeUnretainedValue().handle(paths.prefix(count))
        }
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, Array(watched) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
        ) else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "file-watcher"))
        FSEventStreamStart(stream)
    }

    private func handle(_ paths: some Sequence<String>) {
        let relevant = paths.contains { path in
            files.contains(path) || folders.contains((path as NSString).deletingLastPathComponent)
        }
        if relevant { onChange() }
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
