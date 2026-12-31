import AppKit
import SSHineCore
import SwiftTerm

/// What a terminal is for. It's told about everything that happens there.
protocol TerminalOwner: AnyObject {
    func didEnd(status: Int32?)
    func didFail(_ error: LocalProcessError)
    func didType(_ bytes: [UInt8])
    /// True if it has taken care of the paste.
    func broadcastPaste(_ text: String) -> Bool
    func didSetTitle(_ title: String)
    func serverCopied(_ text: String)
}

/// The terminal itself. Everything printed in it comes from a server, so the parts of a terminal that
/// reach into this Mac are switched off here or have to be allowed first.
final class PaneTerminalView: TerminalView {
    weak var pane: (any TerminalOwner)?
    /// True once someone has typed something here.
    private(set) var hasInput = false
    /// Used on the thread that reads the output, too.
    nonisolated let ssh = PaneProcess()
    /// Set while a key from another terminal is passed on, so that it doesn't go round in circles.
    private var isReceiving = false
    /// Set while an input method, dictation or the emoji picker puts in text.
    private var isInserting = false
    /// Where the current ssh's output starts. Rows before it belong to an earlier attempt.
    private var firstRow = 0
    private lazy var guardian = PaneDelegate(view: self)

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 640, height: 400), font: Self.font(size: 13), options: TerminalOptions(
            termName: "xterm-256color", cursorStyle: .steadyBlock, scrollback: 10_000,
            kittyGraphics: KittyGraphicsConfiguration(localMediaPolicy: []), kittyClipboardPolicy: [],
            enableRectangularAreaChecksum: false))
        terminalDelegate = guardian
        optionAsMetaKey = false
        optionAsMetaKeyForFunctionalKeys = true
        applyTheme()
        ssh.attach(to: feedSender) { [weak self] in self?.pane?.didEnd(status: $0) } onFailure: { [weak self] in self?.pane?.didFail($0) }
    }

    required init?(coder: NSCoder) { fatalError("Not used") }

    static func font(size: Double) -> NSFont { .monospacedSystemFont(ofSize: size, weight: .regular) }

    /// A path printed by a server isn't a file on this Mac.
    override func resolveLocalLink(_ link: String, shellDirectory: URL?) -> TerminalLocalLinkResolution { .blocked }

    /// Gets a used terminal ready for another ssh, keeping what's on screen.
    func prepareForReconnect() {
        hasInput = false
        // Leave a full-screen program's screen, but only if there is one: this also moves the cursor back
        // to where the program started, or to the top if none did.
        if terminalContentSnapshot(region: .viewport)?.bufferKind == .alt { feed(text: "\u{1b}[?1049l") }
        // Stop mouse reports and bracketed paste, then reset attributes.
        feed(text: "\u{1b}[?1000l\u{1b}[?1002l\u{1b}[?1003l\u{1b}[?1006l\u{1b}[?2004l\u{1b}[!p\r\n")
        firstRow = terminalContentSnapshot(region: .history(maximumScrollbackRows: 0))?.cursorRow ?? 0
    }

    /// Like Command-K in Terminal: only the line with the cursor stays, and it moves to the top. The server isn't told.
    func clearScreen() {
        // A full-screen program draws its own screen, and wouldn't know that anything is gone.
        guard let screen = terminalContentSnapshot(region: .viewport), screen.bufferKind == .normal else { return }
        let row = screen.cursorRow - screen.liveTopRow
        feed(text: (row > 0 ? "\u{1b}[\(row)S\u{1b}[\(row)A" : "") + "\u{1b}[3J")
        firstRow = 0
    }

    /// What the current ssh printed last, for working out why it stopped. Wrapped lines are joined again.
    var lastLines: [String] {
        guard let snapshot = terminalContentSnapshot(region: .history(maximumScrollbackRows: 100)) else { return [] }
        return snapshot.rows.filter { $0.absoluteRow >= firstRow }.reduce(into: []) { lines, row in
            let text = row.cells.map { $0.text.isEmpty || $0.text == "\0" ? " " : $0.text }.joined()
            if row.isWrapped, !lines.isEmpty { lines[lines.count - 1] += text } else { lines.append(text) }
        }
    }

    // MARK: Input

    /// Replies to the server's questions, mouse reports and pastes. They're only for this terminal.
    nonisolated override func send(source: Terminal, data: ArraySlice<UInt8>) { ssh.send(data) }

    nonisolated override func terminalControlBytesForPaste(source: Terminal) -> Set<UInt8> {
        ssh.specialBytes ?? super.terminalControlBytesForPaste(source: source)
    }

    /// Everything typed ends up here, one key at a time, once dead keys and input methods are done with it.
    /// So do the arrow keys that SwiftTerm makes out of scrolling in a full-screen program.
    fileprivate func deliver(_ bytes: ArraySlice<UInt8>) {
        ssh.send(bytes)
        guard !isReceiving, isTyping else { return }
        hasInput = true
        pane?.didType(Array(bytes))
    }

    private var isTyping: Bool {
        if isInserting { return true }
        guard window?.firstResponder === self, let event = NSApp.currentEvent else { return false }
        return [.keyDown, .keyUp, .flagsChanged].contains(event.type)
    }

    var modes: KeyModes {
        let modes = keyboardModes
        return KeyModes(applicationCursor: modes.applicationCursor, applicationKeypad: modes.applicationKeypad,
                        backspaceIsControlH: modes.backarrowKeyMode, kittyFlags: modes.kittyFlags.rawValue)
    }

    /// Takes a key that was typed in another terminal.
    func receive(_ bytes: [UInt8], from modes: KeyModes) {
        guard let bytes = modes.translate(bytes, to: self.modes) else { return }
        pass(bytes)
    }

    /// Takes text the way this terminal's program wants a paste, and presses Return after it if asked to.
    func receive(text: String, thenReturn: Bool = false) {
        hasInput = true
        pasteText(text)
        if thenReturn { pass([0x0D]) }
    }

    private func pass(_ bytes: [UInt8]) {
        hasInput = true
        isReceiving = true
        defer { isReceiving = false }
        send(data: bytes[...])
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        // Dictation can put in several lines at once. That's as good as a paste.
        if let text = string as? String, text.count > 1, Broadcast.needsConfirmation(toPaste: text), pane?.broadcastPaste(text) == true {
            return unmarkText()
        }
        isInserting = true
        defer { isInserting = false }
        super.insertText(string, replacementRange: replacementRange)
    }

    override func paste(_ sender: Any) {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        hasInput = true
        if pane?.broadcastPaste(text) != true { super.paste(sender) }
    }

    /// Nil if the program in the terminal wants the click for itself. Shift gets the menu all the same.
    override func menu(for event: NSEvent) -> NSMenu? {
        let isWanted = terminalContentSnapshot(region: .viewport)?.inputState.mouseMode != .off
        guard let pane = pane as? TerminalPane, !isWanted || event.modifierFlags.contains(.shift) else { return nil }
        window?.makeFirstResponder(self)
        return pane.menu
    }

    // MARK: Size

    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window != nil { syncSize() } }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); if window != nil { syncSize() } }

    /// Tells ssh, and through it the server, how big the terminal is.
    func syncSize() {
        let grid = terminalDimensions, area = getOptimalFrameSize(), scale = window?.backingScaleFactor ?? 2
        ssh.resize(winsize(ws_row: UInt16(clamping: grid.rows), ws_col: UInt16(clamping: grid.cols),
                           ws_xpixel: UInt16(clamping: Int(area.width * scale)), ws_ypixel: UInt16(clamping: Int(area.height * scale))))
    }

    // MARK: Looks

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    private func applyTheme() {
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let theme = isDark ? TerminalTheme.dark : .light
        installColors(theme.ansi.map { Color(red8: UInt16($0 >> 16 & 0xFF), green8: UInt16($0 >> 8 & 0xFF), blue8: UInt16($0 & 0xFF)) })
        nativeForegroundColor = theme.foreground
        nativeBackgroundColor = theme.background
        caretColor = .controlAccentColor
        selectedTextBackgroundColor = .controlAccentColor.withAlphaComponent(0.35)
    }
}

struct TerminalTheme {
    let foreground: NSColor, background: NSColor, ansi: [Int]

    static let dark = TerminalTheme(foreground: hex(0xDFE3EA), background: hex(0x15171C), ansi: [
        0x2B2F38, 0xF2777A, 0x8FCB87, 0xEBC477, 0x78AEF5, 0xC69AEB, 0x6CCBD3, 0xC9CED8,
        0x68707F, 0xFF9396, 0xAEE3A6, 0xFFDC97, 0x9BC6FF, 0xDDB6FF, 0x8FE4EB, 0xFFFFFF,
    ])
    static let light = TerminalTheme(foreground: hex(0x24272E), background: hex(0xFCFCFB), ansi: [
        0x24272E, 0xC4302B, 0x2E7D32, 0x946200, 0x1F62C9, 0x8A3FB5, 0x0B7A84, 0x8A909B,
        0x5C6370, 0xDB4B45, 0x3E9443, 0xAD7600, 0x3A7BE0, 0xA25ACB, 0x1793A0, 0xB9BEC7,
    ])

    private static func hex(_ value: Int) -> NSColor {
        NSColor(srgbRed: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255, blue: Double(value & 0xFF) / 255, alpha: 1)
    }
}

/// Answers the terminal's questions, and refuses what a server could abuse.
private final class PaneDelegate: TerminalViewDelegate {
    private unowned let view: PaneTerminalView

    init(view: PaneTerminalView) { self.view = view }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) { view.syncSize() }
    func setTerminalTitle(source: TerminalView, title: String) { view.pane?.didSetTitle(title) }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func send(source: TerminalView, data: ArraySlice<UInt8>) { view.deliver(data) }
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    // Links are left to SwiftTerm, which checks them first and asks before opening anything but a web page.

    /// A server never gets to see what's on the clipboard.
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8), !text.isEmpty else { return }
        view.pane?.serverCopied(text)
    }
}
