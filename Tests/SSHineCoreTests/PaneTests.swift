import CoreGraphics
import Foundation
import Testing
@testable import SSHineCore

@Suite struct PasswordPromptTests {
    private func matches(_ prompt: String) -> Bool { PasswordPrompt.matches(prompt, user: "alice", host: "web.example.org") }

    @Test(arguments: ["alice@web.example.org's password: ", "(alice@web.example.org) Password: ", "(alice@web.example.org) password:"])
    func accepts(prompt: String) { #expect(matches(prompt)) }

    @Test(arguments: [
        "", "Password: ", "bob@web.example.org's password: ", "alice@jump.example.org's password: ", "alice@web.example.org's password:",
        " alice@web.example.org's password: ", "alice@web.example.org's password: \n", "malice@web.example.org's password: ",
        "(alice@web.example.org) Verification code: ", "(alice@web.example.org) Password: \nalice@web.example.org's password: ",
        "(alice@jump.example.org) Password: ", "(alice@web.example.org) alice@web.example.org's password: ",
        "(alice@web.example.org) New password: ", "Enter alice@web.example.org's new password: ", "Enter alice@web.example.org's old password: ",
        "The authenticity of host 'web.example.org' can't be established.\nAre you sure you want to continue connecting (yes/no/[fingerprint])? ",
        "Enter passphrase for key '/Users/alice/.ssh/id_ed25519': ", "ALICE@web.example.org's password: ",
    ])
    func refuses(prompt: String) { #expect(!matches(prompt)) }

    @Test func passwordsMustFitOnOneLine() {
        for bad in ["", "a\nb", "a\0b", String(repeating: "x", count: 1024)] {
            #expect(throws: PasswordError.self) { try PasswordStore.check(bad) }
        }
        #expect(throws: Never.self) { try PasswordStore.check("correct horse ✓ battery") }
    }
}

@Suite struct LoginShellParsingTests {
    @Test func ignoresWhatStartupFilesPrint() {
        let output = "Welcome!\nPATH=/evil\nM\nPATH=/opt/bin:/usr/bin\0SSH_AUTH_SOCK=/tmp/a=b.sock\0SECRET=x\0LANG=\0MULTI=a\nb\0M\nbye"
        #expect(LoginShell.parse(output, marker: "M") == ["PATH": "/opt/bin:/usr/bin", "SSH_AUTH_SOCK": "/tmp/a=b.sock"])
        #expect(LoginShell.parse("no markers", marker: "M") == [:])
    }
}

@Suite struct PaneEndingTests {
    private func ending(_ status: Int32?, loggedIn: Bool = false, _ lines: String...) -> PaneEnding {
        PaneEnding(status: status, loggedIn: loggedIn, lines: lines, user: "alice", host: "web.example.org")
    }

    @Test func tellsReasonsApart() {
        #expect(ending(255, "alice@web.example.org: Permission denied (publickey,password).") == .loginRefused(user: "alice"))
        #expect(ending(255, "bob@jump.example.org: Permission denied (publickey).", "Connection closed by UNKNOWN port 65535")
            == .failed("Connection closed by UNKNOWN port 65535"), "a jump host's refusal isn't about this username")
        #expect(ending(255, "Received disconnect from 192.0.2.1 port 22:2: Too many authentication failures") == .tooManyKeys)
        #expect(ending(255, "@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @", "Host key verification failed.") == .hostKeyChanged)
        #expect(ending(255, "Host key verification failed.") == .hostKeyNotAccepted)
        #expect(ending(255, "ssh: connect to host web.example.org port 22: Connection refused", "")
            == .failed("ssh: connect to host web.example.org port 22: Connection refused"))
        #expect(ending(255, loggedIn: true, "client_loop: send disconnect: Broken pipe") == .disconnected("client_loop: send disconnect: Broken pipe"))
        #expect(ending(130, loggedIn: true, "logout") == .finished)
        #expect(ending(nil, loggedIn: true) == .disconnected(nil))
        #expect(ending(0, loggedIn: true, "Connection to 192.0.2.7 closed by remote host.") == .finished, "someone may have printed that themselves")
        #expect(ending(255, loggedIn: true, "alice@web:~$ Connection to 192.0.2.7 closed by remote host.", "Connection to 192.0.2.7 closed.") == .disconnected("The server closed it."))
        #expect(ending(255, loggedIn: true, "Connection to 192.0.2.7 closed.") == .disconnected(nil), "it says no more than that it's over")
    }
}

@Suite struct PaneTreeTests {
    private let a = UUID(), b = UUID(), c = UUID(), d = UUID()
    /// a on the left; b above c on the right, with d beside c.
    private let tree: PaneTree

    init() {
        tree = PaneTree.pane(a).splitting(a, .sideBySide, adding: b).splitting(b, .stacked, adding: c).splitting(c, .sideBySide, adding: d)
    }

    @Test func splitsNestAndCollapse() {
        #expect(tree.panes == [a, b, c, d])
        #expect(tree.removing(b)?.panes == [a, c, d])
        #expect(tree.removing(c)?.removing(d)?.removing(b) == .pane(a))
        #expect(PaneTree.pane(a).removing(a) == nil)
        #expect(tree.splitting(UUID(), .stacked, adding: UUID()) == tree)
    }

    @Test func layoutFillsTheAreaWithoutOverlap() {
        let area = CGRect(x: 0, y: 0, width: 801, height: 601)
        let (panes, dividers) = tree.layout(in: area, spacing: 1)
        #expect(panes.count == 4 && dividers.count == 3)
        #expect(panes[a] == CGRect(x: 0, y: 0, width: 400, height: 601))
        #expect(panes[b] == CGRect(x: 401, y: 0, width: 400, height: 300))
        let covered = (Array(panes.values) + dividers.map(\.frame)).reduce(0) { $0 + $1.width * $1.height }
        #expect(covered == area.width * area.height)
        // Far too small must not produce negative or infinite sizes.
        for frame in tree.layout(in: .zero, spacing: 1).panes.values { #expect(frame.width >= 0 && frame.height >= 0) }
    }

    @Test func resizingStaysWithinLimits() throws {
        let split = try #require(tree.layout(in: CGRect(x: 0, y: 0, width: 100, height: 100), spacing: 0).dividers.first)
        let wide = tree.setting(fraction: 0.99, of: split.id).layout(in: CGRect(x: 0, y: 0, width: 1000, height: 100), spacing: 0)
        #expect(wide.panes[a]?.width == 900)
    }

    @Test func findsNeighbours() {
        #expect(tree.neighbour(of: a, .right) == b || tree.neighbour(of: a, .right) == c)
        #expect(tree.neighbour(of: b, .down) == c || tree.neighbour(of: b, .down) == d)
        #expect(tree.neighbour(of: d, .left) == c && tree.neighbour(of: c, .up) == b && tree.neighbour(of: b, .left) == a)
        #expect(tree.neighbour(of: a, .left) == nil && tree.neighbour(of: b, .up) == nil)
    }

    @Test func survivesSaving() throws {
        #expect(try JSONDecoder().decode(PaneTree.self, from: JSONEncoder().encode(tree)) == tree)
    }
}
