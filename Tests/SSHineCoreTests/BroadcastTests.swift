import Foundation
import Testing
@testable import SSHineCore

@Suite struct BroadcastTargetTests {
    private let a = UUID(), b = UUID(), c = UUID(), d = UUID()

    /// Two terminals that are logged in, one at its password prompt, and one more that's logged in.
    private var panes: [Broadcast.Pane] {
        [.init(id: a, isLoggedIn: true), .init(id: b, isLoggedIn: true), .init(id: c, isLoggedIn: false), .init(id: d, isLoggedIn: true)]
    }

    private func broadcast(leavingOut left: UUID...) -> Broadcast {
        var broadcast = Broadcast()
        broadcast.turnOn()
        for pane in left { broadcast.setLeftOut(true, pane) }
        return broadcast
    }

    @Test func typingStaysPutUntilItsTurnedOn() {
        #expect(Broadcast().mirrors(of: a, among: panes) == [])
        #expect(broadcast().mirrors(of: a, among: panes) == [b, d], "every other terminal, but not the one typed in, which has it already")
    }

    @Test func skipsTerminalsThatArentLoggedIn() {
        #expect(broadcast().role(of: panes[2]) == .notLoggedIn)
        #expect(!broadcast().receivers(among: panes).contains(c))
        #expect(broadcast().mirrors(of: b, among: panes) == [a, d])
    }

    @Test func aPasswordTypedAtALoginGoesNowhereElse() {
        #expect(broadcast().mirrors(of: c, among: panes) == [])
    }

    @Test func pastesAndSnippetsGoWhereTypingGoes() {
        #expect(Broadcast().recipients(of: a, among: panes) == [a], "broadcast is off")
        #expect(broadcast().recipients(of: b, among: panes) == [a, b, d], "every terminal that receives, and each of them once")
        #expect(broadcast().recipients(of: c, among: panes) == [c], "it isn't logged in")
        #expect(broadcast(leavingOut: b).recipients(of: b, among: panes) == [b], "it's left out")
        #expect(broadcast(leavingOut: b).recipients(of: a, among: panes) == [a, d])
        #expect(broadcast(leavingOut: b, d).recipients(of: a, among: panes) == [a], "nobody else receives")
    }

    @Test func leavesOutTerminalsBothWays() {
        let broadcast = broadcast(leavingOut: b)
        #expect(broadcast.role(of: panes[1]) == .leftOut)
        #expect(broadcast.mirrors(of: a, among: panes) == [d])
        #expect(broadcast.mirrors(of: b, among: panes) == [], "typing in a terminal that's left out stays there")
        #expect(broadcast.mirrors(of: UUID(), among: panes) == [], "a closed terminal")
    }

    @Test func aTerminalJoinsOnceItHasLoggedIn() {
        var now = panes
        now[2] = .init(id: c, isLoggedIn: true)
        #expect(broadcast().mirrors(of: a, among: now) == [b, c, d])
    }

    @Test func startsAfreshEachTime() {
        var broadcast = broadcast(leavingOut: a, b)
        broadcast.setLeftOut(false, a)
        #expect(broadcast.receivers(among: panes) == [a, d])
        broadcast.turnOff()
        #expect(broadcast.mirrors(of: a, among: panes) == [])
        broadcast.turnOn()
        #expect(broadcast.receivers(among: panes) == [a, b, d])
    }

    @Test func ticksWhatsOnScreenFirst() {
        #expect(Broadcast.proposal(onScreen: [panes[0], panes[1], panes[2]], all: panes) == [a, b], "a split with several, minus the one at its login")
        #expect(Broadcast.proposal(onScreen: [panes[0]], all: panes) == [a, b, d], "one alone can't be a broadcast")
        #expect(Broadcast.proposal(onScreen: [panes[2]], all: [panes[2]]) == [])
    }

    /// Between showing the list and agreeing to it, one terminal logs in and another drops out.
    @Test func sendsOnlyToTheListThatWasAgreed() {
        let listed = broadcast().receivers(among: panes)
        #expect(listed == [a, b, d])
        let now: [Broadcast.Pane] = [.init(id: a, isLoggedIn: true), .init(id: b, isLoggedIn: false), .init(id: c, isLoggedIn: true), .init(id: d, isLoggedIn: true)]
        #expect(broadcast().confirmed(listed, among: now) == [a, d])
        #expect(broadcast(leavingOut: d).confirmed(listed, among: now) == [a])
    }

    @Test(arguments: [("uptime", false), ("", false), ("echo a; echo b", false), ("uptime\n", true), ("a\nb", true), ("a\r\nb", true), ("a\rb", true), ("a\u{2028}b", true)])
    func asksBeforePastingLineBreaks(text: String, asks: Bool) { #expect(Broadcast.needsConfirmation(toPaste: text) == asks) }
}

@Suite struct KeyModesTests {
    private let plain = KeyModes(), vim = KeyModes(applicationCursor: true), fish = KeyModes(kittyFlags: 1), everything = KeyModes(kittyFlags: 31)

    private func translate(_ keys: String, _ from: KeyModes, _ to: KeyModes) -> String? {
        from.translate(Array(keys.utf8), to: to).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func sameModesNeedNoTranslation() {
        for modes in [plain, vim, fish, everything] {
            for keys in ["a", "\r", "\u{1b}[A", "\u{1b}OA", "\u{1b}[99;5u", "\u{1b}[97;1:3u", "\u{7f}"] { #expect(translate(keys, modes, modes) == keys) }
        }
    }

    @Test func textIsNeverTouched() {
        for text in ["a", "é", "ls -la", "[A", "日本語", "👋", "\r", "\t", "\u{3}", "\u{1b}", "\u{1b}b", "\u{1b}f"] {
            for (from, to) in [(plain, vim), (vim, plain), (fish, plain), (plain, fish)] { #expect(translate(text, from, to) == text) }
        }
    }

    @Test func cursorKeysFollowTheReceivingProgram() {
        for key in ["A", "B", "C", "D", "H", "F"] {
            #expect(translate("\u{1b}[\(key)", plain, vim) == "\u{1b}O\(key)")
            #expect(translate("\u{1b}O\(key)", vim, plain) == "\u{1b}[\(key)")
            #expect(translate("\u{1b}[\(key)", fish, vim) == "\u{1b}O\(key)")
            #expect(translate("\u{1b}O\(key)", vim, fish) == "\u{1b}[\(key)")
        }
        // With a modifier, or for other keys, both use the same form.
        for key in ["\u{1b}[1;5C", "\u{1b}[3~", "\u{1b}[5;2~", "\u{1b}OP", "\u{1b}[Z", "\u{1b}[15~"] {
            #expect(translate(key, plain, vim) == key && translate(key, vim, plain) == key)
        }
    }

    /// Without the translation, Control-C in fish would type "[99;5u" in bash.
    @Test func kittyKeysReachOrdinaryTerminals() {
        let keys = [
            ("[99;5u", "\u{3}"), ("[100;5u", "\u{4}"), ("[32;5u", "\0"), ("[91;5u", "\u{1b}"), ("[99;6u", "\u{3}"), ("[99;69u", "\u{3}"),
            ("[27u", "\u{1b}"), ("[13;2u", "\r"), ("[9;2u", "\u{1b}[Z"), ("[127;5u", "\u{8}"), ("[127;3u", "\u{1b}\u{7f}"), ("[13u", "\r"),
            ("[98;3u", "\u{1b}b"), ("[98:66;4u", "\u{1b}B"), ("[98;7u", "\u{1b}\u{2}"),
            ("[1;5C", "\u{1b}[1;5C"), ("[1;2:2A", "\u{1b}[1;2A"), ("[1;1:2A", "\u{1b}[A"), ("[3;5~", "\u{1b}[3;5~"), ("[3;1:2~", "\u{1b}[3~"),
            ("[P", "\u{1b}OP"), ("[S", "\u{1b}OS"), ("[Z", "\u{1b}[Z"), ("[1;1:1P", "\u{1b}OP"), ("[13~", "\u{1b}OR"), ("[13;2~", "\u{1b}[1;2R"), ("[15~", "\u{1b}[15~"),
            ("[57404u", "5"), ("[57414u", "\r"), ("[57419u", "\u{1b}[A"), ("[57426u", "\u{1b}[3~"), ("[8;5u", "\u{7f}"),
            ("[1;3D", "\u{1b}b"), ("[1;3C", "\u{1b}f"), ("[1;3A", "\u{1b}[A"), ("[1;4D", "\u{1b}[1;4D"), ("[57413;1u", "+"),
            ("[97;;97u", "a"), ("[97:65;2;65u", "A"), ("[97;2u", "A"), ("[97;65u", "a"), ("[0;;26085:26412u", "日本"), ("[225;1u", "á"),
        ]
        for (kitty, ordinary) in keys { #expect(translate("\u{1b}" + kitty, everything, plain) == ordinary, "ESC \(kitty)") }
        #expect(translate("\u{1b}[1;1:2A", everything, vim) == "\u{1b}OA")
        #expect(translate("\u{1b}[57404u", everything, KeyModes(applicationKeypad: true)) == "\u{1b}Ou")
    }

    @Test func dropsWhatOrdinaryTerminalsCantSay() {
        // Keys going up, modifiers by themselves, and Command.
        for keys in ["[99;5:3u", "[1;1:3A", "[3;1:3~", "[57442;5u", "[57358u", "[99;9u", "[57428u"] {
            #expect(translate("\u{1b}" + keys, everything, plain) == nil, "ESC \(keys)")
        }
        #expect(translate("\u{1b}[99;5:3u", everything, fish) == nil)
        #expect(translate("\u{1b}[99;5u", everything, fish) == "\u{1b}[99;5u")
    }

    /// Bash would type a "~" for a Page Up it doesn't know. By itself, the terminal would have scrolled.
    @Test func pageKeysScrollAtAPrompt() {
        for key in ["\u{1b}[5~", "\u{1b}[6~"] {
            #expect(translate(key, vim, plain) == nil && translate(key, fish, plain) == nil && translate(key, plain, vim) == key && translate(key, vim, fish) == key)
        }
        #expect(translate("\u{1b}[57421u", everything, plain) == nil && translate("\u{1b}[57421u", everything, vim) == "\u{1b}[5~")
    }

    @Test func keypadAndBackspaceFollowToo() {
        let keypad = KeyModes(applicationKeypad: true), old = KeyModes(backspaceIsControlH: true)
        #expect(translate("\u{1b}Ou", keypad, plain) == "5" && translate("\u{1b}OM", keypad, plain) == "\r" && translate("\u{1b}On", keypad, plain) == ".")
        #expect(translate("\u{7f}", plain, old) == "\u{8}" && translate("\u{8}", old, plain) == "\u{7f}")
        #expect(translate("\u{1b}[127;3u", fish, old) == "\u{1b}\u{8}" && translate("\u{1b}\u{7f}", plain, old) == "\u{1b}\u{8}")
    }

    @Test func survivesNonsense() {
        for keys in ["\u{1b}[", "\u{1b}[u", "\u{1b}[;u", "\u{1b}[999999999999999999999;5u", "\u{1b}[97;0u", "\u{1b}[55296u", "\u{1b}[1;2;3;4u", "\u{1b}[::::u", "\u{1b}[-5;5u", "\u{1b}O"] {
            _ = translate(keys, everything, plain)
        }
    }
}
