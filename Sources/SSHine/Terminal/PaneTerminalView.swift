import AppKit
import SSHineCore
import SwiftTerm

/// The terminal itself. Everything printed in it comes from a server, so the parts of a terminal that
/// reach into this Mac are switched off here or have to be allowed first.
final class PaneTerminalView: LocalProcessTerminalView {
    /// True once someone has pressed a key here. SwiftTerm sends typing straight to the process, past
    /// `send(source:data:)`, so the deck watches key presses instead.
    var hasInput = false
    /// Where the current ssh's output starts. Rows before it belong to an earlier attempt.
    private var firstRow = 0
    private lazy var guardian = PaneDelegate(view: self)

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 640, height: 400), font: Self.font(size: 13), options: TerminalOptions(
            termName: "xterm-256color", cursorStyle: .steadyBlock, scrollback: 10_000,
            kittyGraphics: KittyGraphicsConfiguration(localMediaPolicy: []), kittyClipboardPolicy: [],
            enableRectangularAreaChecksum: false))
        // SwiftTerm's own handler would give the clipboard to any server that asks for it.
        terminalDelegate = guardian
        optionAsMetaKey = false
        optionAsMetaKeyForFunctionalKeys = true
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError("Not used") }

    static func font(size: Double) -> NSFont { .monospacedSystemFont(ofSize: size, weight: .regular) }

    var onClipboardWrite: ((String) -> Void)? {
        get { guardian.onClipboardWrite }
        set { guardian.onClipboardWrite = newValue }
    }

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

    /// What the current ssh printed last, for working out why it stopped. Wrapped lines are joined again.
    var lastLines: [String] {
        guard let snapshot = terminalContentSnapshot(region: .history(maximumScrollbackRows: 100)) else { return [] }
        return snapshot.rows.filter { $0.absoluteRow >= firstRow }.reduce(into: []) { lines, row in
            let text = row.cells.map { $0.text.isEmpty || $0.text == "\0" ? " " : $0.text }.joined()
            if row.isWrapped, !lines.isEmpty { lines[lines.count - 1] += text } else { lines.append(text) }
        }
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

/// Passes the terminal's events on, except the ones a server could abuse.
private final class PaneDelegate: TerminalViewDelegate {
    private unowned let view: LocalProcessTerminalView
    var onClipboardWrite: ((String) -> Void)?

    init(view: LocalProcessTerminalView) { self.view = view }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) { view.sizeChanged(source: source, newCols: newCols, newRows: newRows) }
    func setTerminalTitle(source: TerminalView, title: String) { view.setTerminalTitle(source: source, title: title) }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func send(source: TerminalView, data: ArraySlice<UInt8>) { view.send(source: source, data: data) }
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    // SwiftTerm checks the link first, and asks before opening anything but a web page.
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) { view.requestOpenLink(source: source, request: request) }
    func bell(source: TerminalView, style: BellStyle) { view.bell(source: source, style: style) }

    /// A server never gets to see what's on the clipboard.
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8), !text.isEmpty else { return }
        onClipboardWrite?(text)
    }
}
