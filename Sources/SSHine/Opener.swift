import AppKit
import SSHineCore
import SwiftUI

/// The way in, in the toolbar. The field itself opens below, with room for what it finds.
struct OpenerButton: View {
    /// A narrow window has no room for the long version. The toolbar would hide its last buttons instead.
    let isShort: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.s) {
                Image(systemName: "magnifyingglass")
                // Not with a Spacer: the toolbar silently leaves out a button that has one.
                Text(isShort ? "Open" : "Open a server, user@host or snippet").lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                Text("⌘O")
            }
            .foregroundStyle(.quiet)
            .frame(width: isShort ? 150 : 300)
        }
        .help("Open a server, connect to a new one or run a snippet (⌘O)")
        .accessibilityLabel("Open a server, user@host or snippet")
    }
}

/// Finds servers, connects to new ones and runs snippets, all from the keyboard.
struct Opener: View {
    @Environment(AppModel.self) private var model
    @State private var text = ""
    /// The chosen row, and what was typed when it was chosen. More typing starts at the top again.
    @State private var choice = (text: "", index: 0)

    var body: some View {
        let found = suggestions(for: text), index = index(for: text)
        ZStack(alignment: .top) {
            Color.clear.contentShape(.rect).onTapGesture { close() }.accessibilityHidden(true)
            VStack(spacing: 0) {
                HStack(spacing: Space.s) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.quiet).accessibilityHidden(true)
                    OpenerField(text: $text, prompt: "Server, user@host:port or snippet") { move($0, $1) } submit: { act($0, withOption: $1) } cancel: { close() }
                }
                .font(.title2).padding(.horizontal, Space.m).frame(height: 46)
                Divider()
                VStack(spacing: 0) {
                    ForEach(Array(found.enumerated()), id: \.element.id) { row, suggestion in
                        OpenerRow(suggestion: suggestion, isSelected: row == index)
                            .contentShape(.rect)
                            .onTapGesture { choice = (text, row); act(text, withOption: NSEvent.modifierFlags.contains(.option)) }
                    }
                    if found.isEmpty {
                        Text(text.isEmpty ? "Type an address, such as alice@server.example.org." : "Nothing is called that, and it isn't an address that ssh understands.")
                            .foregroundStyle(.quiet).padding(Space.m)
                    }
                }
                .padding(Space.gap)
            }
            .frame(width: 560)
            .glassEffect(.regular.tint(.panel), in: .rect(cornerRadius: Radius.large))
            .padding(.top, Space.s)
            .accessibilityElement(children: .contain).accessibilityAddTraits(.isModal)
        }
        .onChange(of: text) { announce(text) }
    }

    private func index(for text: String) -> Int { choice.text == text ? choice.index : 0 }

    private func suggestions(for text: String) -> [Suggestion] {
        // Without a terminal there's nowhere to run a snippet.
        Suggestion.all(for: text, servers: model.visibleServers, snippets: model.deck.snippetTargets.isEmpty ? [] : model.state.snippets,
                       recent: model.state.recent.map(\.server), pinned: model.state.pinned)
    }

    private func move(_ offset: Int, _ typed: String) {
        choice = (typed, min(max(0, suggestions(for: typed).count - 1), max(0, index(for: typed) + offset)))
        announce(typed)
    }

    /// Goes by what's in the field right now. The list on screen can be a moment behind someone who types fast,
    /// and Return mustn't open the server that was on top before.
    private func act(_ typed: String, withOption: Bool) {
        let found = suggestions(for: typed), index = index(for: typed)
        guard found.indices.contains(index) else { return }
        model.hideOpener()
        switch found[index] {
        case .server(let id):
            guard let server = model.server(id) else { return }
            if withOption { model.connect(to: server, inSplit: true) } else { model.open(server) }
        case .connect(let target): model.connect(toTyped: target, inSplit: withOption)
        case .snippet(let id):
            if let snippet = model.state.snippets.first(where: { $0.id == id }) { model.deck.use(snippet, thenReturn: !withOption) }
        }
    }

    private func close() {
        model.hideOpener()
        if model.deck.tab != nil { model.deck.focusTerminal() } else { model.focusPage() }
    }

    /// The keyboard stays in the field, so VoiceOver has to be told which row is chosen.
    private func announce(_ typed: String) {
        let found = suggestions(for: typed), index = index(for: typed)
        guard found.indices.contains(index), NSWorkspace.shared.isVoiceOverEnabled else { return }
        AccessibilityNotification.Announcement(OpenerRow.title(found[index], model)).post()
    }
}

private struct OpenerRow: View {
    @Environment(AppModel.self) private var model
    let suggestion: Suggestion, isSelected: Bool

    var body: some View {
        HStack(spacing: Space.s) {
            symbol
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.s) { title; detail }
                title.truncationMode(.middle)
            }
            .lineLimit(1)
            Spacer(minLength: Space.s)
            if isSelected { Text(hint).fixedSize() }
        }
        .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .padding(.horizontal, Space.s).frame(height: 32)
        .background(isSelected ? AnyShapeStyle(Color(nsColor: .selectedContentBackgroundColor)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: Radius.medium + 4))
        .environment(\.backgroundProminence, isSelected ? .increased : .standard)
        .environment(\.colorScheme, isSelected ? .dark : scheme)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    @Environment(\.colorScheme) private var scheme

    private var title: some View { Text(Self.title(suggestion, model)).fontWeight(.medium) }

    @ViewBuilder private var symbol: some View {
        switch suggestion {
        case .server(let id): if let server = model.server(id) { MarkView(mark: model.mark(of: server)) }
        case .snippet: Image(systemName: "chevron.forward").frame(width: 17).accessibilityLabel("Snippet")
        case .connect: Image(systemName: "plus").frame(width: 17).accessibilityHidden(true)
        }
    }

    static func title(_ suggestion: Suggestion, _ model: AppModel) -> String {
        switch suggestion {
        case .server(let id): model.server(id)?.displayName ?? id
        case .snippet(let id): model.state.snippets.first { $0.id == id }?.name ?? ""
        case .connect(let target): "Connect to \((target.user.map { $0 + "@" } ?? "") + Endpoint(host: target.host, port: target.port ?? 22).description)"
        }
    }

    private var detail: some View { detailText.foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.quiet)) }

    @ViewBuilder private var detailText: some View {
        switch suggestion {
        case .server(let id):
            if let server = model.server(id), let resolved = server.resolved {
                Text([resolved.user, model.concerns(of: server).first?.kind.title.lowercased()].compactMap { $0 }.joined(separator: ", "))
            }
        case .snippet(let id): Text(model.state.snippets.first { $0.id == id }?.command.split(whereSeparator: \.isNewline).first.map(String.init) ?? "").monospaced()
        case .connect: EmptyView()
        }
    }

    private var hint: String {
        switch suggestion {
        case .server(let id):
            let isOpen = model.deck.panes.values.contains { $0.serverID == id && $0.target == model.server(id)?.target }
            return (isOpen ? "↩ go to it" : "↩ open") + (model.deck.pane == nil ? "" : "   ⌥↩ in a split")
        case .connect: return "↩ connect" + (model.deck.pane == nil ? "" : "   ⌥↩ in a split")
        case .snippet:
            let targets = model.deck.snippetTargets
            return "↩ run \(targets.count == 1 ? "on \(targets[0].name)" : "in \(reach(of: targets))")   ⌥↩ insert"
        }
    }
}

/// AppKit's field, because the arrow keys and Option-Return belong to the list below it.
private struct OpenerField: NSViewRepresentable {
    @Binding var text: String
    let prompt: String
    /// Both with what's in the field.
    let move: (Int, String) -> Void
    /// True if Option was held down.
    let submit: (String, Bool) -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = FocusingField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .preferredFont(forTextStyle: .title2)
        field.placeholderString = prompt
        field.cell?.isScrollable = true
        field.isAutomaticTextCompletionEnabled = false
        field.delegate = context.coordinator
        field.setAccessibilityLabel(prompt)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: OpenerField
        init(_ parent: OpenerField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) { if let field = notification.object as? NSTextField { parent.text = field.stringValue } }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            let text = textView.string
            switch selector {
            case #selector(NSResponder.moveUp), #selector(NSResponder.insertBacktab): parent.move(-1, text)
            case #selector(NSResponder.moveDown), #selector(NSResponder.insertTab): parent.move(1, text)
            case #selector(NSResponder.insertNewline): parent.submit(text, false)
            case #selector(NSResponder.insertNewlineIgnoringFieldEditor): parent.submit(text, true)
            case #selector(NSResponder.cancelOperation): parent.cancel()
            default: return false
            }
            return true
        }
    }

    private final class FocusingField: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(self)
            // SwiftUI may still be putting things in place, and take the keyboard away again.
            Task { [weak self] in
                if let self, currentEditor() == nil { window?.makeFirstResponder(self) }
                EarlyKeys.release()
            }
        }
    }
}
