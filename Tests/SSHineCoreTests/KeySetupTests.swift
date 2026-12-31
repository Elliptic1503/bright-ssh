import Foundation
import Testing
@testable import SSHineCore

@Suite struct KeySetupTests {
    private let folder: TemporaryFolder
    private let setup: KeySetup
    init() throws { folder = try TemporaryFolder(); setup = KeySetup(paths: .override(folder.path)) }

    private func addKey(_ name: String) throws {
        try folder.write(name, "private")
        try folder.write(name + ".pub", "ssh-ed25519 \(Fixture.publicKey) somebody\n")
    }

    @Test func listsWholePairsOnly() throws {
        try addKey("id_ed25519"); try addKey("work"); try addKey("$(reboot)"); try addKey("-oops")
        try folder.write("half.pub", "ssh-ed25519 \(Fixture.publicKey)\n")
        try folder.write("junk", "x"); try folder.write("junk.pub", "not a key\n")
        try folder.write("id_ed25519-cert.pub", "ssh-ed25519-cert-v01@openssh.com AAAA\n")
        #expect(setup.keys.map(\.name) == ["id_ed25519", "work"])
        #expect(setup.keys[0].fingerprint == Fixture.fingerprint && setup.keys[0].type == "Ed25519")
    }

    @Test func aNewKeyNeverTakesAUsedName() throws {
        func name(_ server: String, _ type: KeyType = .ed25519) -> String { setup.suggestedName(for: server, type: type) }
        #expect(name("lighthouse") == "id_ed25519" && name("lighthouse", .postQuantum) == "id_mldsa44_ed25519" && name("lighthouse", .p384) == "id_ecdsa")
        try folder.write("id_ed25519", "private")
        #expect(name("Lighthouse.example.org") == "id_ed25519_lighthouse_example_org")
        try folder.write("id_ed25519_nas.pub", "only the public half is there")
        #expect(name("nas") == "id_ed25519_nas_2")
        try FileManager.default.createSymbolicLink(atPath: folder.path + "/dangling", withDestinationPath: "nowhere")
        for name in ["id_ed25519", "id_ed25519_nas", "dangling", "config", "Known_Hosts", "sshine.conf", "", "a b", "../x", "-f", ".x", "x.pub", "$(id)", "a\nb", "ключ"] {
            #expect(throws: (any Error).self, "\(name)") { try setup.creation(named: name, type: .p384, asksForPassphrase: false) }
        }
    }

    @Test func commandsHoldNoSecretsAndNoShell() throws {
        try addKey("work")
        let key = try #require(setup.key(named: "work")), target = try SSHTarget(host: "nas.example.org", user: "alice", port: 2222)
        let make = try setup.creation(named: "new", type: .p384, asksForPassphrase: true)
        #expect(make.arguments == ["-t", "ecdsa", "-b", "384", "-C", "new", "-f", "new"] && make.folder == folder.path)

        let copy = try setup.installation(of: key, on: target, over: nil, path: "/opt/tools")
        #expect(copy.arguments.prefix(3) == ["-f", "-i", "work.pub"] && copy.arguments.suffix(3) == ["-p", "2222", "alice@nas.example.org"])
        #expect(copy.arguments.contains(folder.path + "/config") || copy.arguments.contains("/dev/null"), "never the real config")
        #expect(copy.environment == ["PATH": "/usr/bin:/bin:/opt/tools", "HOME": folder.path + "/sshine-home"])
        #expect(try setup.installation(of: key, on: target, over: "/tmp/s", path: nil).arguments.contains("ControlPath=/tmp/s"))
        let odd = KeyFile(path: folder.path + "/$(id)", algorithm: "", fingerprint: "")
        #expect(throws: (any Error).self) { try setup.installation(of: odd, on: target, over: nil, path: nil) }
        #expect(KeySetup(paths: .standard).proof(of: key, on: target, log: "/tmp/l", keepsPassphrase: false).arguments.suffix(7)
            == ["-p", "2222", "-l", "alice", "--", "nas.example.org", "exit"])
    }

    @Test func onlyThisKeyCounts() {
        let key = KeyFile(path: "/k", algorithm: "ssh-ed25519", fingerprint: Fixture.fingerprint)
        let mine = "debug1: Server accepts key: /k ED25519 \(Fixture.fingerprint) explicit\n", other = "debug1: Server accepts key: /o ED25519 SHA256:other explicit\n"
        let done = "Authenticated to nas.example.org ([192.0.2.1]:22) using \"publickey\".\n"
        func proof(_ log: String, _ status: Int32 = 0) -> KeyProof { KeyProof(log: log, status: status, key: key) }
        #expect(proof(mine + done) == .works && proof(mine + done, 1) == .works, "what the login may do afterwards doesn't matter")
        #expect(proof(other + done) == .otherKey && proof(mine + other + done) == .otherKey)
        // The server can have its own text in the log, but not at the start of a line.
        #expect(proof("debug1: Remote: x Server accepts key: /k ED25519 \(Fixture.fingerprint)\n" + other + done) == .otherKey)
        #expect(proof("debug1: Remote: \(done)", 255) != .works)
        #expect(proof(mine + "Authenticated to nas.example.org ([192.0.2.1]:22) using \"password\".\n") != .works)
        #expect(proof("alice@nas.example.org: Permission denied (publickey).\n", 255) == .refused)
        #expect(proof("Host key verification failed.\n", 255) == .failed(.hostKeyUnknown))
    }
}
