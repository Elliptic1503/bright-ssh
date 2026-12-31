import Foundation
import Testing
@testable import SSHineCore

/// A folder that a real sftp-server on this Mac works in. No ssh and no network.
private final class Box {
    let folder: String
    var remote: String { folder + "/remote" }
    var local: String { folder + "/local" }

    init() throws {
        folder = try SafeFile.real(NSTemporaryDirectory()) + "/sshine-files-" + UUID().uuidString.prefix(8)
        for name in ["remote", "local"] { try FileManager.default.createDirectory(atPath: folder + "/" + name, withIntermediateDirectories: true) }
    }
    deinit { try? FileManager.default.removeItem(atPath: folder) }

    /// `denying` hides things that older or other servers don't have.
    func session(denying: String = "", readOnly: Bool = false, limit: Int? = nil) async throws -> SFTPSession {
        var arguments = denying.isEmpty ? [] : ["-P", denying]
        if readOnly { arguments.append("-R") }
        // A limit on file sizes fails in the same way as a full disk.
        let limits = limit.map { "trap '' XFSZ; ulimit -f \($0); " } ?? ""
        let session = try SFTPSession("/bin/sh", ["-c", limits + "exec /usr/libexec/sftp-server \"$@\"", "sh"] + arguments, environment: nil)
        try await session.start()
        return session
    }

    @discardableResult func write(_ path: String, _ data: Data, mode: Int = 0o644) throws -> String {
        let path = folder + "/" + path
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
        return path
    }
    @discardableResult func write(_ path: String, _ text: String, mode: Int = 0o644) throws -> String { try write(path, Data(text.utf8), mode: mode) }
    func read(_ path: String) -> Data? { FileManager.default.contents(atPath: folder + "/" + path) }
    func text(_ path: String) -> String? { read(path).map { String(decoding: $0, as: UTF8.self) } }
    func mode(_ path: String) -> Int? { (try? FileManager.default.attributesOfItem(atPath: folder + "/" + path)[.posixPermissions]) as? Int }
    func link(_ path: String, to target: String) throws { try FileManager.default.createSymbolicLink(atPath: folder + "/" + path, withDestinationPath: target) }
    /// Everything below a folder, so that nothing left behind goes unnoticed.
    func names(_ path: String) -> [String] { (FileManager.default.enumerator(atPath: folder + "/" + path)?.allObjects as? [String] ?? []).sorted() }
    func waitForNames(_ path: String, _ names: [String]) async -> Bool {
        for _ in 0..<100 { if self.names(path) == names { return true }; try? await Task.sleep(for: .milliseconds(20)) }
        return false
    }
}

private func random(_ count: Int) -> Data {
    var data = Data(count: count)
    data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
    return data
}

private extension SFTPSession {
    func upload(_ locals: [String], to folder: String, _ conflicts: ConflictChoice = .skip, _ progress: TransferProgress = .init()) async throws -> [FileIssue] {
        try await run(planUpload(locals, to: RemotePath(folder)!), conflicts: conflicts, progress: progress)
    }
    func download(_ names: [String], from folder: String, to local: String, _ conflicts: ConflictChoice = .skip, _ progress: TransferProgress = .init()) async throws -> [FileIssue] {
        let items = try await list(RemotePath(folder)!).filter { names.contains($0.name.text) }
        return try await run(planDownload(items, to: local), conflicts: conflicts, progress: progress)
    }
    func item(_ path: String) async throws -> RemoteItem {
        let path = RemotePath(path)!
        return try #require(try await list(path.parent!).first { $0.path == path })
    }
}

/// Without the last two, the server is like one that isn't OpenSSH.
private let servers = ["", "posix-rename,fsync"]

@Suite struct FileTests {
    private let box: Box
    init() throws { box = try Box() }

    @Test(arguments: [0, 1, 32767, 32768, 32769, 5_000_001]) func copiesEveryByteBothWays(size: Int) async throws {
        let data = random(size), session = try await box.session(), progress = TransferProgress()
        let path = try box.write("local/a file", data, mode: 0o750)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: path)
        #expect(try await session.upload([path], to: box.remote, .skip, progress) == [])
        #expect(box.read("remote/a file") == data && box.mode("remote/a file") == 0o750)
        #expect(progress.numbers == .init(bytes: UInt64(size), totalBytes: UInt64(size), files: 1, totalFiles: 1))
        try FileManager.default.createDirectory(atPath: box.local + "/back", withIntermediateDirectories: true)
        #expect(try await session.download(["a file"], from: box.remote, to: box.local + "/back") == [])
        #expect(box.read("local/back/a file") == data && box.mode("local/back/a file") == 0o750)
        let date = try FileManager.default.attributesOfItem(atPath: box.local + "/back/a file")[.modificationDate] as? Date
        #expect(date == Date(timeIntervalSince1970: 1_600_000_000))
        #expect(box.names("remote") == ["a file"] && box.names("local/back") == ["a file"], "nothing is left behind")
    }

    @Test(arguments: servers) func replacingKeepsWhatBelongsToTheOldFile(denying: String) async throws {
        let session = try await box.session(denying: denying)
        try box.write("remote/real.conf", "old", mode: 0o640)
        try box.link("remote/site.conf", to: "real.conf")
        let path = try box.write("local/site.conf", "new", mode: 0o644)
        let plan = try await session.planUpload([path], to: RemotePath(box.remote)!)
        #expect(plan.taken == [box.remote + "/site.conf"])
        #expect(try await session.run(plan, conflicts: .replace, progress: .init()) == [])
        #expect(box.text("remote/real.conf") == "new" && box.mode("remote/real.conf") == 0o640)
        #expect(await box.waitForNames("remote", ["real.conf", "site.conf"]))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: box.remote + "/site.conf") == "real.conf", "the link is still a link")

        try box.write("remote/real.conf", "newer")
        #expect(try await session.download(["site.conf"], from: box.remote, to: box.local, .replace) == [])
        #expect(box.text("local/site.conf") == "newer" && box.names("local") == ["site.conf"])
    }

    @Test(arguments: servers) func skipsOrNumbersWhatIsTaken(denying: String) async throws {
        let session = try await box.session(denying: denying)
        for name in ["a.txt", "a 2.txt", ".env"] { try box.write("remote/" + name, "old") }
        let paths = [try box.write("local/a.txt", "new"), try box.write("local/.env", "new"), try box.write("local/b", "new")]
        #expect(try await session.upload(paths, to: box.remote, .skip) == [])
        #expect(box.text("remote/a.txt") == "old" && box.text("remote/b") == "new")
        #expect(try await session.upload(paths, to: box.remote, .keepBoth) == [])
        #expect(box.names("remote") == [".env", ".env 2", "a 2.txt", "a 3.txt", "a.txt", "b", "b 2"])
        #expect(box.text("remote/a.txt") == "old" && box.text("remote/a 2.txt") == "old" && box.text("remote/a 3.txt") == "new")
        #expect(try await session.download(["a.txt"], from: box.remote, to: box.local, .keepBoth) == [])
        #expect(box.text("local/a.txt") == "new" && box.text("local/a 2.txt") == "old")
    }

    /// The question was answered for what was there then, not for what has turned up since.
    @Test(arguments: servers) func neverReplacesWhatNobodyWasAskedAbout(denying: String) async throws {
        let session = try await box.session(denying: denying)
        let up = try await session.planUpload([try box.write("local/up", "new")], to: RemotePath(box.remote)!)
        try box.write("remote/up", "someone else's")
        let issues = try await session.run(up, conflicts: .replace, progress: .init())
        #expect(issues.count == 1 && issues[0].reason.contains("already"), "\(issues)")
        #expect(box.text("remote/up") == "someone else's")

        try box.write("remote/down", "new")
        let down = try await session.planDownload([session.item(box.remote + "/down")], to: box.local)
        try box.write("local/down", "mine")
        #expect(try await session.run(down, conflicts: .replace, progress: .init()) == [])
        #expect(box.text("local/down") == "mine" && box.text("local/down 2") == "new")
        #expect(await box.waitForNames("remote", ["down", "up"]))
    }

    /// Two names on the server can be one name on this Mac.
    @Test func namesThatCollideHereBothSurvive() async throws {
        let session = try await box.session()
        try box.write("remote/1", "one"); try box.write("remote/2", "two")
        var plan = TransferPlan(direction: .download)
        for name in ["1", "2"] { plan.files.append(.init(local: box.local + "/same", remote: RemotePath(box.remote + "/" + name)!, size: 3, isTaken: false)) }
        #expect(try await session.run(plan, conflicts: .replace, progress: .init()) == [])
        #expect(Set(["same", "same 2"].map { box.text("local/" + $0) }) == ["one", "two"])
    }

    @Test func copiesFoldersButStaysInside() async throws {
        let session = try await box.session()
        try box.write("local/site/index.html", "<p>"); try box.write("local/site/css/deep/a.css", "a"); try box.write("local/site/.DS_Store", "x")
        try FileManager.default.createDirectory(atPath: box.local + "/site/empty", withIntermediateDirectories: true)
        try box.link("local/site/linked file", to: "index.html"); try box.link("local/site/loop", to: "."); try box.link("local/site/nowhere", to: "missing")
        #expect(mkfifo(box.local + "/site/pipe", 0o600) == 0)
        let copied = ["css", "css/deep", "css/deep/a.css", "empty", "index.html", "linked file"]
        let issues = try await session.upload([box.local + "/site"], to: box.remote)
        #expect(Set(issues.map { ($0.name as NSString).lastPathComponent }) == ["loop", "nowhere", "pipe"])
        #expect(box.names("remote/site") == copied && box.text("remote/site/linked file") == "<p>")

        // Again, onto what's there: only what has the same name is in question.
        try box.write("local/site/new", "n"); try box.write("remote/site/theirs", "t")
        let plan = try await session.planUpload([box.local + "/site"], to: RemotePath(box.remote)!)
        #expect(plan.taken.map { ($0 as NSString).lastPathComponent }.sorted() == ["a.css", "index.html", "linked file"])
        _ = try await session.run(plan, conflicts: .skip, progress: .init())
        #expect(box.names("remote/site") == (copied + ["new", "theirs"]).sorted())

        try box.link("remote/site/loop", to: "."); try box.link("remote/site/nowhere", to: "missing")
        let down = try await session.download(["site"], from: box.remote, to: box.folder)
        #expect(Set(down.map { ($0.name as NSString).lastPathComponent }) == ["loop", "nowhere"])
        #expect(box.names("site") == (copied + ["new", "theirs"]).sorted())
    }

    @Test func aFileNeverReplacesAFolder() async throws {
        let session = try await box.session()
        try box.write("remote/thing/inside", "keep"); try box.write("remote/other", "keep")
        let paths = [try box.write("local/thing", "file")]
        try box.write("local/x/other/inside", "folder")
        for choice in [ConflictChoice.replace, .keepBoth, .skip] {
            #expect(try await session.upload(paths + [box.local + "/x/other"], to: box.remote, choice).count == 2)
        }
        #expect(box.names("remote") == ["other", "thing", "thing/inside"] && box.text("remote/other") == "keep")
    }

    /// Whatever goes wrong on the way, the good file stays and no pieces are left.
    @Test(arguments: servers) func aFullDiskLeavesTheOldFileAlone(denying: String) async throws {
        let session = try await box.session(denying: denying, limit: 100)
        try box.write("remote/data", "good")
        let path = try box.write("local/data", random(1_000_000))
        let issues = try await session.upload([path], to: box.remote, .replace)
        #expect(issues.count == 1, "\(issues)")
        #expect(box.text("remote/data") == "good")
        #expect(await box.waitForNames("remote", ["data"]))
    }

    @Test(arguments: [TransferPlan.Direction.upload, .download]) func cancellingLeavesTheOldFileAlone(direction: TransferPlan.Direction) async throws {
        let session = try await box.session(), progress = TransferProgress(), folder = box.folder
        try box.write(direction == .upload ? "local/data" : "remote/data", random(75_000_000))
        try box.write(direction == .upload ? "remote/data" : "local/data", "good")
        let work = Task { [box = folder] in
            direction == .upload ? try await session.upload([box + "/local/data"], to: box + "/remote", .replace, progress)
                : try await session.download(["data"], from: box + "/remote", to: box + "/local", .replace, progress)
        }
        while progress.numbers.bytes == 0 { try await Task.sleep(for: .milliseconds(1)) }
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(progress.numbers.bytes < progress.numbers.totalBytes)
        #expect(box.text(direction == .upload ? "remote/data" : "local/data") == "good")
        #expect(await box.waitForNames("remote", ["data"])); #expect(await box.waitForNames("local", ["data"]))
        // The connection is still good for the next thing.
        #expect(try await session.list(RemotePath(box.remote)!).map(\.name.text) == ["data"])
    }

    @Test(arguments: [TransferPlan.Direction.upload, .download]) func losingTheConnectionLeavesTheOldFileAlone(direction: TransferPlan.Direction) async throws {
        let session = try await box.session(), progress = TransferProgress(), folder = box.folder
        try box.write(direction == .upload ? "local/data" : "remote/data", random(75_000_000))
        try box.write(direction == .upload ? "remote/data" : "local/data", "good")
        let work = Task { [box = folder] in
            direction == .upload ? try await session.upload([box + "/local/data"], to: box + "/remote", .replace, progress)
                : try await session.download(["data"], from: box + "/remote", to: box + "/local", .replace, progress)
        }
        while progress.numbers.bytes == 0 { try await Task.sleep(for: .milliseconds(1)) }
        session.stop()
        do { _ = try await work.value; Issue.record("it can't have worked") } catch {
            // Nobody can tidy up there now, so the least is to say so.
            if direction == .upload { #expect("\(error)".contains(".sshine-"), "\(error)") }
        }
        #expect(box.text(direction == .upload ? "remote/data" : "local/data") == "good")
        #expect(box.names("local") == ["data"])
        await #expect(throws: SFTPError.ended(.lost)) { try await session.list(RemotePath(folder)!) }
    }

    @Test func managesFiles() async throws {
        let session = try await box.session(), remote = RemotePath(box.remote)!
        func path(_ name: String) -> RemotePath { remote.appending(RemoteName(name)!) }
        try await session.makeFolder(path("new"))
        await #expect(throws: FileExists.self) { try await session.makeFolder(path("new")) }
        try box.write("remote/a", "a"); try box.write("remote/b", "b")
        await #expect(throws: FileExists.self) { try await session.rename(path("a"), to: path("b")) }
        await #expect(throws: FileExists.self) { try await session.rename(path("a"), to: path("new")) }
        try await session.rename(path("a"), to: path("c"))
        #expect(box.names("remote") == ["b", "c", "new"] && box.text("remote/b") == "b")
        try await session.setPermissions(0o600, of: path("b"))
        #expect(box.mode("remote/b") == 0o600)
        let item = try await session.item(box.remote + "/b")
        #expect(item.attributes.permissions == 0o600 && item.attributes.size == 1 && item.owner.hasPrefix(NSUserName() + ":"))
        #expect(try await session.resolve(RemotePath(box.remote + "/new/../b")!) == path("b"))
        await #expect(throws: SFTPStatus.self) { try await session.list(path("missing")) }
    }

    @Test func deletingAFolderDoesNotFollowLinks() async throws {
        let session = try await box.session(), count = Locked(0)
        try box.write("local/precious", "keep"); try box.write("remote/site/a/b/c", "x"); try box.write("remote/site/.hidden", "x")
        try box.link("remote/site/a/out", to: box.local); try box.link("remote/way out", to: box.local)
        #expect(try await session.delete(session.item(box.remote + "/site")) { count.update { $0 += 1 } } == [])
        #expect(try await session.delete(session.item(box.remote + "/way out")) == [])
        #expect(count.value == 6 && box.names("remote").isEmpty && box.text("local/precious") == "keep")

        try box.write("remote/site/locked/x", "x"); try box.write("remote/site/free", "x")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: box.remote + "/site/locked")
        let issues = try await session.delete(session.item(box.remote + "/site"))
        #expect(issues.map(\.name) == [box.remote + "/site/locked/x"] && box.names("remote") == ["site", "site/locked", "site/locked/x"])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: box.remote + "/site/locked")
    }

    @Test func aReadOnlyServerSaysNo() async throws {
        let session = try await box.session(readOnly: true)
        let issues = try await session.upload([try box.write("local/a", "a")], to: box.remote)
        #expect(issues.count == 1 && issues[0].reason.contains("permission"), "\(issues)")
        #expect(box.names("remote").isEmpty)
    }
}

/// A server that plays back answers, whatever it's asked.
private func fake(_ replies: [SFTPPacket?], version: Data? = nil) throws -> SFTPSession {
    var hello = SFTPPacket.start
    hello[4] = SFTPKind.version.rawValue
    let answers = [version ?? hello] + replies.enumerated().map { $1?.finished(id: UInt32($0 + 1)) ?? Data([0x7F, 0xFF, 0xFF, 0xFF, 1]) }
    let script = """
    while [ $# -gt 0 ] && n=$(dd bs=1 count=4 2>/dev/null | od -An -tu1 | awk 'NF { print $3 * 256 + $4 }') && [ -n "$n" ]; do
      dd bs=1 count="$n" of=/dev/null 2>/dev/null; printf %s "$1" | base64 -d; shift
    done
    cat > /dev/null
    """
    return try SFTPSession("/bin/sh", ["-c", script, "sh"] + answers.map { $0.base64EncodedString() }, environment: nil)
}

@Suite struct HostileServerTests {
    private func names(_ names: [[UInt8]]) -> SFTPPacket {
        names.reduce(SFTPPacket(.names).adding(UInt32(names.count))) { $0.adding($1).adding("".utf8).adding(SFTPAttributes(size: 1, mode: 0o100644)) }
    }
    private func status(_ code: UInt32) -> SFTPPacket { SFTPPacket(.status).adding(code).adding("".utf8).adding("".utf8) }
    private let handle = SFTPPacket(.handle).adding("h".utf8)

    @Test func namesThatWouldEscapeAreDropped() async throws {
        let bad = ["..", ".", "", "../.ssh/config", "/etc/passwd", "a/b", "nul\0"].map { Array($0.utf8) }
        let session = try fake([handle, names(bad + [Array("fine".utf8), [0xFF, 0x41], Array("gpj.\u{202E}exe".utf8), Array("line\nbreak".utf8)]), status(1), status(0)])
        try await session.start()
        let items = try await session.list(.root)
        #expect(items.map(\.name.text) == ["fine", "\u{FFFD}A", "gpj.\u{FFFD}exe", "line\u{FFFD}break"])
        #expect(items[1].path.bytes == [0x2F, 0xFF, 0x41], "it can still be opened by its real name")
    }

    @Test func brokenAnswersEndTheSession() async throws {
        // The last one claims to have four billion names.
        for reply in [nil, SFTPPacket(.names).adding(UInt32.max), SFTPPacket(.handle).adding(UInt32.max), SFTPPacket(.write)] {
            let session = try fake([reply])
            try await session.start()
            await #expect(throws: SFTPError.malformed) { try await session.list(.root) }
            #expect(session.end != nil)
        }
        // This follows the rules, but it's no answer to the question.
        let odd = try fake([names([Array("a".utf8)])])
        try await odd.start()
        await #expect(throws: SFTPError.malformed) { try await odd.list(.root) }
    }

    /// Stopping a program that hasn't been launched yet ends the whole app, so an early answer has to wait.
    @Test(.timeLimit(.minutes(1))) func anAnswerBeforeTheLaunchDoesntEndTheApp() async throws {
        let output = Pipe()
        try output.fileHandleForWriting.write(contentsOf: Data("Welcome to example.org!\n".utf8))
        let (end, ended) = AsyncStream<Void>.makeStream()
        // By itself, cat would wait for input for ever.
        let process = try PipedProcess("/bin/cat", [], environment: nil, output: output) { data in
            if data.isEmpty { ended.finish() }
            return false
        }
        for await _ in end {}
        withExtendedLifetime(process) {}
    }

    @Test func textInsteadOfSFTP() async throws {
        for text in ["Welcome to example.org!\n", "Hi\n\n\n\n\n"] {
            let session = try SFTPSession("/bin/sh", ["-c", "printf '%s' \"$1\"; cat", "sh", text], environment: nil)
            await #expect(throws: SFTPError.notSFTP) { try await session.start() }
        }
        let gone = try SFTPSession("/usr/bin/false", [], environment: nil)
        await #expect(throws: SFTPError.ended(.lost)) { try await gone.start() }
        let unavailable = try SFTPSession("/bin/sh", ["-c", "echo 'subsystem request failed on channel 0' >&2; exit 255"], environment: nil)
        await #expect(throws: SFTPError.unavailable) { try await unavailable.start() }
    }
}
