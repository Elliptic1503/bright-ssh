import Foundation
import Testing
@testable import BrightCore

@Suite struct InputTests {
    @Test(arguments: [
        ("web", "web", nil, nil),
        ("alice@web.example.org", "web.example.org", "alice", nil),
        ("alice@web.example.org:2222", "web.example.org", "alice", 2222),
        ("  web:22 ", "web", nil, 22),
        ("[2001:db8::5]:2200", "2001:db8::5", nil, 2200),
        ("2001:db8::5", "2001:db8::5", nil, nil),
        ("alice@corp@web", "web", "alice@corp", nil),
        ("ssh://alice@web.example.org:2222/", "web.example.org", "alice", 2222),
        ("ssh alice@web", "web", "alice", nil),
    ] as [(String, String, String?, Int?)])
    func quickConnect(text: String, host: String, user: String?, port: Int?) throws {
        let target = try SSHTarget(quickConnect: text)
        #expect(target.host == host)
        #expect(target.user == user)
        #expect(target.port == port)
    }

    @Test(arguments: [
        "", "@web", "-oProxyCommand=evil", "alice@-oProxyCommand=evil", "-l@web", "web;id", "web$(id)", "web`id`",
        "web\nProxyCommand evil", "web:0", "web:65536", "web:abc", "web:", "web -p 22", "[web", "[web]22", "a|b", "web\u{202E}gro",
    ])
    func rejectsUnsafeInput(text: String) {
        #expect(throws: InputError.self) { try SSHTarget(quickConnect: text) }
    }

    @Test func argumentsCannotBecomeOptions() throws {
        let target = try SSHTarget(host: "web", user: "alice", port: 2222)
        #expect(target.arguments == ["-p", "2222", "-l", "alice", "--", "web"])
    }

    @Test func savedTargetsAreCheckedWhenLoaded() {
        let json = Data(#"{"host":"-oProxyCommand=evil"}"#.utf8)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(SSHTarget.self, from: json) }
    }
}
