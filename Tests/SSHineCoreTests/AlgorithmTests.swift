import Foundation
import Testing
@testable import SSHineCore

@Suite struct AlgorithmTests {
    @Test func readsTheKeyExchange() {
        func read(_ text: String) -> KeyExchange? { KeyExchange(connectionInfo: text) }
        let info = "Connection information for mac pid 1\n  versions OpenSSH_10.6p1 -> OpenSSH_9.6\n  kexalgorithm curve25519-sha256\n  hostkeyalgorithm ssh-ed25519\n"
        #expect(read(info)?.name == "curve25519-sha256" && read(info)?.isPostQuantum == false)
        #expect(read(info.replacingOccurrences(of: "\n", with: "\r\n"))?.name == "curve25519-sha256", "as it is without a terminal")
        #expect(read("Connection information for mac pid 1\n") == nil && read("  kexalgorithm \n") == nil && read("  kexalgorithm a b\n") == nil)
        // The server picks its own version text, and may try to look better than it is.
        for end in ["\r", "\u{2028}", "\u{b}", "\r  "] {
            #expect(read(info.replacingOccurrences(of: "OpenSSH_9.6", with: "x\(end)  kexalgorithm mlkem768x25519-sha256"))?.isPostQuantum == false)
        }
    }

    @Test(arguments: [
        ("mlkem768x25519-sha256", true), ("sntrup761x25519-sha512@openssh.com", true), ("mlkem1024nistp384-sha384", true),
        ("curve25519-sha256@libssh.org", false), ("ecdh-sha2-nistp384", false), ("diffie-hellman-group14-sha256", false), ("something-new", nil),
    ] as [(String, Bool?)]) func tellsPostQuantumApart(name: String, expected: Bool?) {
        #expect(KeyExchange(connectionInfo: "  kexalgorithm \(name)\n")?.isPostQuantum == expected)
    }

    @Test func choosesTheBestKeyBothSidesKnow() {
        func type(_ accepted: Set<String>?, mac: Bool = true) -> KeyType { KeyChoice(accepted: accepted, macMakesPostQuantum: mac).type }
        let all: Set = ["ssh-ed25519", "ecdsa-sha2-nistp384", "rsa-sha2-512", "ssh-mldsa44-ed25519"]
        #expect(type(all) == .postQuantum && type(all, mac: false) == .p384)
        #expect(type(all.subtracting(["ssh-mldsa44-ed25519"])) == .p384)
        #expect(type(["ssh-ed25519", "rsa-sha2-512"]) == .ed25519, "some servers are set up to refuse ECDSA")
        #expect(type(["rsa-sha2-256", "rsa-sha2-512"]) == .p384, "OpenSSH 7.4 takes more than it says")
        #expect(type([]) == .p384 && type(nil) == .p384)
        // The name from before the final version, which isn't compatible.
        #expect(type(["ssh-ed25519", "ecdsa-sha2-nistp384", "ssh-mldsa44-ed25519@openssh.com"]) == .p384)
        #expect(KeyChoice(accepted: nil, macMakesPostQuantum: true).serverTakesPostQuantum == nil)
        #expect(KeyChoice(accepted: [], macMakesPostQuantum: true).serverTakesPostQuantum == false)
    }

    @Test func aJumpHostDoesntSpeakForTheServer() {
        let jump = "debug1: Remote protocol version 2.0, remote software version OpenSSH_10.7\ndebug1: kex_ext_info_client_parse: server-sig-algs=<ssh-ed25519,ssh-mldsa44-ed25519>\n"
        let old = "debug1: Remote protocol version 2.0, remote software version OpenSSH_6.6\n"
        #expect(KeyChoice.accepted(log: jump) == ["ssh-ed25519", "ssh-mldsa44-ed25519"])
        #expect(KeyChoice.accepted(log: jump + old) == [])
        // Older versions of ssh name another function.
        #expect(KeyChoice.accepted(log: jump + old + "debug1: kex_input_ext_info: server-sig-algs=<ssh-rsa>\n") == ["ssh-rsa"])
        #expect(KeyChoice.accepted(log: "") == [])
    }

    @Test func saysWhatIsMissing() throws {
        let line = "Unable to negotiate with 192.0.2.1 port 22: no matching key exchange method found. Their offer: diffie-hellman-group14-sha1"
        let text = try #require(NothingInCommon.explanation(in: [line]))
        #expect(text == "The server and this Mac's ssh have no key exchange method in common. The ssh on the server is probably too old and needs an update.")
        #expect(NothingInCommon.explanation(in: [line, "Connection closed by UNKNOWN port 65535"])?.hasPrefix("The jump host and ") == true)
        #expect(NothingInCommon.explanation(in: [line.replacingOccurrences(of: "192.0.2.1", with: "UNKNOWN"), "Connection closed by UNKNOWN port 65535"])?.hasPrefix("The server and ") == true)
        #expect(NothingInCommon.explanation(in: ["Connection closed by 192.0.2.1 port 22", "x " + line]) == nil)
        // Both ways of logging in say the same.
        #expect(LoginProblem(errors: line + "\n") == .failed(text) && !LoginProblem(errors: line).needsUser)
        #expect(PaneEnding(status: 255, loggedIn: false, lines: [line, ""], user: "alice", host: "web") == .failed(text))
        let hostKey = "Unable to negotiate with 192.0.2.1 port 22: no matching host key type found. Their offer: ssh-rsa"
        #expect(NothingInCommon.explanation(in: [hostKey])?.contains("no host key type in common") == true)
    }
}
