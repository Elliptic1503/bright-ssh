import Foundation

/// Decides which terminals get what's typed while broadcast is on.
public struct Broadcast: Equatable, Sendable {
    /// What has to be known about an open terminal.
    public struct Pane: Equatable, Sendable {
        public let id: UUID, isLoggedIn: Bool
        public init(id: UUID, isLoggedIn: Bool) { self.id = id; self.isLoggedIn = isLoggedIn }
    }

    public enum Role: Equatable, Sendable { case receiving, leftOut, notLoggedIn }

    public private(set) var isOn = false
    private var leftOut: Set<UUID> = []

    public init() {}

    /// Who's ticked before anyone has chosen: the terminals on screen if there are several, because their
    /// answers can be seen, and otherwise all of them.
    public static func proposal(onScreen: [Pane], all: [Pane]) -> Set<UUID> {
        let near = onScreen.filter(\.isLoggedIn)
        return Set((near.count > 1 ? near : all.filter(\.isLoggedIn)).map(\.id))
    }

    /// Only what someone has seen on the list of targets receives.
    public mutating func turnOn(leavingOut panes: Set<UUID> = []) {
        isOn = true
        leftOut = panes
    }

    public mutating func turnOff() {
        isOn = false
        leftOut = []
    }

    public mutating func setLeftOut(_ isLeftOut: Bool, _ pane: UUID) {
        if isLeftOut { leftOut.insert(pane) } else { leftOut.remove(pane) }
    }

    /// Before the login, a terminal may be asking for a password or about a host key.
    public func role(of pane: Pane) -> Role {
        !pane.isLoggedIn ? .notLoggedIn : leftOut.contains(pane.id) ? .leftOut : .receiving
    }

    public func receivers(among panes: [Pane]) -> [UUID] { panes.filter { role(of: $0) == .receiving }.map(\.id) }

    /// The other terminals that get what's typed in this one. A terminal that doesn't receive doesn't send
    /// either, so a password typed at its login goes nowhere else.
    public func mirrors(of source: UUID, among panes: [Pane]) -> [UUID] {
        guard isOn else { return [] }
        let receivers = receivers(among: panes)
        return receivers.contains(source) ? receivers.filter { $0 != source } : []
    }

    /// Everyone who gets a paste or a snippet that's put into this terminal: the same ones that get what's typed there.
    public func recipients(of source: UUID, among panes: [Pane]) -> [UUID] {
        mirrors(of: source, among: panes).isEmpty ? [source] : receivers(among: panes)
    }

    /// Who gets something that was agreed to a moment ago: nobody who wasn't on the list that was shown,
    /// and nobody who has dropped out since.
    public func confirmed(_ listed: [UUID], among panes: [Pane]) -> [UUID] {
        let receivers = Set(receivers(among: panes))
        return listed.filter(receivers.contains)
    }

    /// Every line break can run a command, so even one at the end counts.
    public static func needsConfirmation(toPaste text: String) -> Bool { text.contains(where: \.isNewline) }
}

/// How a terminal wants its keys, which the program running in it decides.
public struct KeyModes: Equatable, Sendable {
    public var applicationCursor: Bool, applicationKeypad: Bool, backspaceIsControlH: Bool
    /// The flags of the kitty keyboard protocol. Zero is an ordinary terminal.
    public var kittyFlags: Int

    public init(applicationCursor: Bool = false, applicationKeypad: Bool = false, backspaceIsControlH: Bool = false, kittyFlags: Int = 0) {
        self.applicationCursor = applicationCursor; self.applicationKeypad = applicationKeypad
        self.backspaceIsControlH = backspaceIsControlH; self.kittyFlags = kittyFlags
    }

    private static let escape: UInt8 = 0x1B
    private var backspace: UInt8 { backspaceIsControlH ? 0x08 : 0x7F }

    /// Turns the bytes of one key, as typed in a terminal with these modes, into what another terminal would
    /// have sent for it. Without this, Control-C typed in fish would reach bash as "[99;5u". Nil if that's nothing.
    public func translate(_ bytes: [UInt8], to other: KeyModes) -> [UInt8]? {
        if self == other { return bytes }
        let result = convert(bytes, to: other)
        // At an ordinary prompt, Page Up and Page Down scroll the terminal instead of being sent.
        let scrolls = !other.applicationCursor && other.kittyFlags == 0
        return scrolls && (result == Self.pageUp || result == Self.pageDown) ? nil : result
    }

    private static let pageUp = [escape] + Array("[5~".utf8), pageDown = [escape] + Array("[6~".utf8)

    private func convert(_ bytes: [UInt8], to other: KeyModes) -> [UInt8]? {
        // Backspace, also with Option.
        if bytes.last == backspace, bytes.count == 1 || (bytes.count == 2 && bytes[0] == Self.escape) { return bytes.dropLast() + [other.backspace] }
        guard bytes.count > 2, bytes[0] == Self.escape else { return bytes }
        let final = bytes[bytes.count - 1]
        switch bytes[1] {
        case UInt8(ascii: "O") where bytes.count == 3:
            if Self.cursorKeys.contains(final) { return other.cursorKey(final) }
            if !other.applicationKeypad, let key = Self.keypad.first(where: { $0.final == final }) { return Array(key.text.utf8) }
            return bytes
        case UInt8(ascii: "["):
            let fields = String(decoding: bytes[2..<(bytes.count - 1)], as: UTF8.self)
            if fields.isEmpty {
                if Self.cursorKeys.contains(final) { return other.cursorKey(final) }
                // F1, F2 and F4 in the kitty protocol.
                return kittyFlags != 0 && other.kittyFlags == 0 && "PQS".utf8.contains(final) ? [Self.escape, UInt8(ascii: "O"), final] : bytes
            }
            // Outside the kitty protocol, everything else looks the same in every mode.
            guard kittyFlags != 0, let key = KittyKey(fields: fields, final: final) else { return bytes }
            // Such a terminal understands the other forms as well, but may not expect to hear of keys going up.
            if other.kittyFlags != 0 { return key.isRelease && other.kittyFlags & 2 == 0 ? nil : bytes }
            return key.isRelease ? nil : other.legacy(key)
        default: return bytes
        }
    }

    private static let cursorKeys = Array("ABCDHF".utf8)
    /// The numeric keypad: its kitty key code, how application mode ends its sequence, and what it types otherwise.
    private static let keypad: [(code: Int, final: UInt8, text: String)] = zip(
        Array(57399...57416), zip(Array("pqrstuvwxynojmkMXl".utf8), Array("0123456789./*-+\r=,").map(String.init))
    ).map { ($0, $1.0, $1.1) }
    /// The keypad with Num Lock off, as the ordinary keys it stands for.
    private static let keypadMoves: [Int: (number: Int, final: Character)] = [
        57417: (1, "D"), 57418: (1, "C"), 57419: (1, "A"), 57420: (1, "B"), 57421: (5, "~"), 57422: (6, "~"),
        57423: (1, "H"), 57424: (1, "F"), 57425: (2, "~"), 57426: (3, "~"),
    ]

    private func cursorKey(_ final: UInt8) -> [UInt8] {
        [Self.escape, UInt8(ascii: applicationCursor && kittyFlags == 0 ? "O" : "["), final]
    }

    /// One key in the kitty protocol: ESC [ code:shifted:base ; modifiers:event ; text, then u, ~ or a letter.
    private struct KittyKey {
        var code: Int, shifted: Int?, modifiers: Int, isRelease: Bool, text: String, final: Character

        init?(fields: String, final: UInt8) {
            guard "u~ABCDHFPQS".utf8.contains(final) else { return nil }
            let parts = fields.split(separator: ";", omittingEmptySubsequences: false).map { $0.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) } }
            guard let first = parts.first?.first, let code = first, parts.count <= 3 else { return nil }
            self.code = code
            self.final = Character(UnicodeScalar(final))
            shifted = parts[0].count > 1 ? parts[0][1] : nil
            let state = parts.count > 1 ? parts[1] : []
            // Caps Lock and Num Lock have done their work already.
            modifiers = max(0, (state.first.flatMap { $0 } ?? 1) - 1) & ~(64 | 128)
            isRelease = state.count > 1 && state[1] == 3
            text = String(String.UnicodeScalarView((parts.count > 2 ? parts[2] : []).compactMap { $0.flatMap(UnicodeScalar.init) }))
        }

        var shift: Bool { modifiers & 1 != 0 }
        var alt: Bool { modifiers & 2 != 0 }
        var control: Bool { modifiers & 4 != 0 }
    }

    /// The key as terminals have sent it since long before the kitty protocol.
    private func legacy(_ key: KittyKey) -> [UInt8]? {
        // Nothing older has a way to say Command, or that a modifier was pressed by itself.
        guard key.modifiers < 8 else { return nil }
        let prefix = key.alt ? [Self.escape] : []
        func sequence(_ number: Int, _ final: Character) -> [UInt8] {
            if key.modifiers == 0, let letter = final.asciiValue, letter != UInt8(ascii: "~") {
                return Self.cursorKeys.contains(letter) ? cursorKey(letter) : [Self.escape, UInt8(ascii: "O"), letter]
            }
            return [Self.escape] + Array("[\(number)\(key.modifiers == 0 ? "" : ";\(key.modifiers + 1)")\(final)".utf8)
        }
        // Option and an arrow moves by a word, in the way shells have always known.
        if key.modifiers == 2 {
            switch key.final {
            case "D": return [Self.escape, UInt8(ascii: "b")]
            case "C": return [Self.escape, UInt8(ascii: "f")]
            case "A", "B": return key.final.asciiValue.map(cursorKey)
            default: break
            }
        }
        guard key.final == "u" else { return key.code == 13 && key.final == "~" ? sequence(1, "R") : sequence(key.code, key.final) }
        switch key.code {
        case 27: return prefix + [Self.escape]
        case 13: return prefix + [0x0D]
        case 9: return prefix + (key.shift ? [Self.escape] + Array("[Z".utf8) : [0x09])
        case 127: return prefix + [key.control ? 0x08 : backspace]
        case 8: return prefix + [backspace]
        case 57358...57454:
            if let pad = Self.keypad.first(where: { $0.code == key.code }) {
                return applicationKeypad && key.modifiers == 0 ? [Self.escape, UInt8(ascii: "O"), pad.final] : prefix + Array(pad.text.utf8)
            }
            return Self.keypadMoves[key.code].map { sequence($0.number, $0.final) }
        default: break
        }
        if !key.control, !key.alt, !key.text.isEmpty { return Array(key.text.utf8) }
        guard key.code > 0, let scalar = UnicodeScalar(key.code) else { return nil }
        if key.control { return Self.controlByte(for: scalar).map { prefix + [$0] } }
        let typed = key.shift ? key.shifted.flatMap { UnicodeScalar($0) }.map { String($0) } ?? String(scalar).uppercased() : String(scalar)
        return prefix + Array(typed.utf8)
    }

    private static func controlByte(for scalar: UnicodeScalar) -> UInt8? {
        switch scalar {
        case "a"..."z", "A"..."Z", "[", "\\", "]", "^", "_": UInt8(scalar.value & 0x1F)
        case " ", "@", "2": 0
        case "3": 27
        case "4": 28
        case "5": 29
        case "6", "~": 30
        case "7", "/": 31
        case "8", "?": 127
        default: nil
        }
    }
}
