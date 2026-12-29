import Foundation
import Testing
@testable import BrightCore

/// Made-up key data. Only the fingerprint tests need a real key.
func fakeKey(_ name: String) -> String { Data("key-\(name)".utf8).base64EncodedString() }

@Suite struct KnownHostsTests {
    @Test func parsesEveryKindOfLine() {
        let text = """
        # a comment

        web.example.org,192.0.2.10 ssh-ed25519 \(fakeKey("web")) alice's web box
        [git.example.org]:2222 ssh-rsa \(fakeKey("git"))
        @cert-authority *.corp.example ssh-ed25519 \(fakeKey("ca"))
        @revoked old.example.org ssh-rsa \(fakeKey("old"))
        @future thing.example.org ssh-rsa \(fakeKey("x"))
        |1|c2FsdA==|aGFzaA== ssh-ed25519 \(fakeKey("hashed"))
        broken line
        """
        let entries = KnownHostsParser.parse(text, file: "known_hosts")
        #expect(entries.map(\.line) == [3, 4, 5, 6, 8])
        #expect(entries[0].concreteNames.map(\.text) == ["web.example.org", "192.0.2.10"])
        #expect(entries[0].comment == "alice's web box")
        #expect(entries[1].concreteNames == [HostToken(host: "git.example.org", port: 2222)])
        #expect(entries[2].marker == .certAuthority && entries[2].concreteNames.isEmpty)
        #expect(entries[3].marker == .revoked)
        #expect(entries[4].isHashed && entries[4].concreteNames.isEmpty)
    }

    @Test func handlesWindowsLineEndingsAndTabs() {
        let entries = KnownHostsParser.parse("a\tssh-rsa\tAAAA\r\nb ssh-rsa BBBB\r\n", file: "f")
        #expect(entries.map(\.key) == ["AAAA", "BBBB"])
        #expect(entries.map(\.line) == [1, 2])
    }

    @Test func ignoresNamesThatLookLikeOptions() {
        let entries = KnownHostsParser.parse("-oProxyCommand=evil,good ssh-rsa AAAA", file: "f")
        #expect(entries[0].concreteNames.map(\.text) == ["good"])
    }

    @Test func fingerprintMatchesSSHKeygen() {
        // A throwaway key; the expected value came from "ssh-keygen -lf".
        let key = Fixture.publicKey
        #expect(HostKeyFingerprint.sha256(base64Key: key) == Fixture.fingerprint)
        #expect(HostKeyFingerprint.sha256(base64Key: "not base64!") == nil)
    }

    @Test(arguments: [
        ("*.example.org", "web.example.org", true), ("*.example.org", "example.org", false),
        ("192.0.2.?", "192.0.2.5", true), ("192.0.2.?", "192.0.2.55", false),
        ("*", "anything", true), ("WEB", "web", true), ("w*b*", "wxxbyy", true), ("", "", true), ("a", "", false),
    ])
    func wildcards(pattern: String, name: String, expected: Bool) {
        #expect(HostPattern.matches(pattern, name) == expected)
    }

    @Test func negationWins() {
        #expect(HostPattern.list(["*.example.org", "!db.example.org"], matches: "web.example.org"))
        #expect(!HostPattern.list(["*.example.org", "!db.example.org"], matches: "db.example.org"))
        #expect(!HostPattern.list(["!db.example.org"], matches: "web.example.org"))
    }
}

@Suite struct ClusterTests {
    private func clusters(_ text: String) -> [[String]] {
        KnownHostCluster.make(from: KnownHostsParser.parse(text, file: "f")).map { $0.names.map(\.text).sorted() }
    }

    @Test func severalKeyTypesMakeOneServer() {
        #expect(clusters("""
        web ssh-ed25519 \(fakeKey("a"))
        web ssh-rsa \(fakeKey("b"))
        web ecdsa-sha2-nistp256 \(fakeKey("c"))
        """) == [["web"]])
    }

    @Test func namesOnOneLineJoinEarlierServers() {
        #expect(clusters("""
        web ssh-ed25519 \(fakeKey("a"))
        192.0.2.1 ssh-rsa \(fakeKey("b"))
        web,192.0.2.1 ecdsa-sha2-nistp256 \(fakeKey("c"))
        """) == [["192.0.2.1", "web"]])
    }

    @Test func portsAreDifferentServers() {
        #expect(clusters("""
        web ssh-ed25519 \(fakeKey("a"))
        [web]:2222 ssh-ed25519 \(fakeKey("b"))
        """) == [["web"], ["[web]:2222"]])
    }

    @Test func addressWithTheSameKeyJoinsItsHostname() {
        #expect(clusters("""
        web ssh-ed25519 \(fakeKey("a"))
        192.0.2.1 ssh-ed25519 \(fakeKey("a"))
        """) == [["192.0.2.1", "web"]])
    }

    @Test func clonedMachinesStaySeparate() {
        #expect(clusters("""
        web1 ssh-ed25519 \(fakeKey("a"))
        web2 ssh-ed25519 \(fakeKey("a"))
        192.0.2.1 ssh-ed25519 \(fakeKey("a"))
        """).count == 3)
    }

    @Test func wildcardsAndRevokedLinesAreNotServers() {
        #expect(clusters("""
        *.example.org ssh-ed25519 \(fakeKey("a"))
        @revoked bad.example.org ssh-ed25519 \(fakeKey("b"))
        @cert-authority *.corp ssh-ed25519 \(fakeKey("c"))
        """).isEmpty)
    }
}
