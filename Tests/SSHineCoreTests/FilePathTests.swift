import Testing
@testable import SSHineCore

@Suite struct FilePathTests {
    @Test func paths() throws {
        let path = try #require(RemotePath("/srv//www/site/"))
        #expect(path.display == "/srv/www/site" && path.name?.text == "site")
        #expect(path.trail.map(\.display) == ["/", "/srv", "/srv/www", "/srv/www/site"])
        #expect(RemotePath.root.parent == nil && RemotePath.root.name == nil && RemotePath.root.display == "/")
        #expect(RemotePath.root.appending(RemoteName("etc")!).text == "/etc")
        #expect(RemotePath("relative") == nil && RemotePath("/nul\0") == nil)
    }

    @Test func permissions() {
        let modes: [UInt32] = [0o100644, 0o040755, 0o120777, 0o104755, 0o102644, 0o041777, 0o010600]
        #expect(modes.map { SFTPAttributes(mode: $0).permissionText }
            == ["-rw-r--r--", "drwxr-xr-x", "lrwxrwxrwx", "-rwsr-xr-x", "-rw-r-Sr--", "drwxrwxrwt", "prw-------"])
        #expect(SFTPAttributes(mode: 0o104755).permissions == 0o4755 && SFTPAttributes().permissionText == "")
    }

    @Test func names() {
        for bad in ["", ".", "..", "a/b", "/", "nul\0"] { #expect(RemoteName(bad) == nil, "\(bad)") }
        #expect(RemoteName("...")?.text == "...")
        #expect(RemoteName("e\u{301}")?.bytes == [0xC3, 0xA9], "accents go out in one piece")
        #expect(["a.txt", "a", ".env", "a.tar.gz", "a."].map { RemoteName($0)!.numbered(2).text } == ["a 2.txt", "a 2", ".env 2", "a.tar 2.gz", "a 2."])
        #expect(RemoteName(bytes: Array(repeating: 0xFF, count: 200))!.localName.utf8.count <= 255)
    }
}
