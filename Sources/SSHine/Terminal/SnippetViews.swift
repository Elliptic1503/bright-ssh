import SSHineCore
import SwiftUI

/// Saved commands, to put into this terminal or all of them.
struct SnippetsPanel: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @State private var chosen: Snippet.ID?
    @FocusState private var isSearching: Bool

    var body: some View {
        let snippets = model.state.snippets.filter { $0.matches(search: search) }
        let current = snippets.first { $0.id == chosen } ?? snippets.first
        VStack(spacing: 0) {
            if model.state.snippets.isEmpty {
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text("No snippets yet").font(.headline)
                    Text("Save commands you use often, and run them in one terminal or in several.").foregroundStyle(.quiet)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(Space.l)
            } else {
                TextField("Search", text: $search, prompt: Text("Search snippets")).accessibilityLabel("Search snippets").textFieldStyle(.roundedBorder).focused($isSearching)
                    .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                        guard let index = snippets.firstIndex(where: { $0.id == current?.id }) else { return .ignored }
                        chosen = snippets[min(max(index + (press.key == .upArrow ? -1 : 1), 0), snippets.count - 1)].id
                        return .handled
                    }
                    .onKeyPress(.return, phases: .down) { press in
                        guard let current else { return .ignored }
                        use(current, thenReturn: press.modifiers.contains(.option))
                        return .handled
                    }
                    .padding(Space.s)
                ScrollViewReader { scroller in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(snippets) { SnippetRow(snippet: $0, isChosen: $0.id == current?.id, use: use) }
                            if snippets.isEmpty { Text("Nothing matches “\(search)”.").foregroundStyle(.quiet).padding(Space.l) }
                        }
                        .padding(.horizontal, Space.xs)
                    }
                    .frame(maxHeight: 330).fixedSize(horizontal: false, vertical: true)
                    .onChange(of: current?.id) { if let id = current?.id { scroller.scrollTo(id) } }
                }
            }
            Divider().padding(.top, Space.xs)
            HStack {
                if let hint { Text(hint).font(.callout).foregroundStyle(.quiet) }
                Spacer()
                Button("New Snippet…") { close(); model.snippetRequest = .init() }
            }
            .padding(Space.s)
        }
        .frame(width: 480)
        .onAppear { isSearching = true }
    }

    private var hint: String? {
        guard !model.state.snippets.isEmpty else { return nil }
        guard model.deck.pane?.isConnected == true else { return "Log in to a terminal to use them." }
        guard model.deck.broadcast.isOn else { return "↩ inserts   ⌥↩ runs" }
        let targets = model.deck.snippetTargets
        return targets.count > 1 ? "↩ inserts and ⌥↩ runs in \(reach(of: targets))" : "↩ inserts and ⌥↩ runs in this terminal only"
    }

    private func use(_ snippet: Snippet, thenReturn: Bool) {
        guard model.deck.pane?.isConnected == true else { return }
        close()
        model.deck.use(snippet, thenReturn: thenReturn)
    }

    private func close() { model.showsSnippets = false }
}

private struct SnippetRow: View {
    @Environment(AppModel.self) private var model
    let snippet: Snippet, isChosen: Bool
    let use: (Snippet, Bool) -> Void

    var body: some View {
        let targets = model.deck.snippetTargets, isReady = !targets.isEmpty
        let place = targets.count > 1 ? reach(of: targets) : "this terminal"
        HStack(spacing: Space.s) {
            VStack(alignment: .leading, spacing: 2) {
                Text(snippet.name).fontWeight(.medium).lineLimit(1)
                Text(snippet.command).font(.callout.monospaced()).foregroundStyle(.quiet).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(snippet.command)
            Button("Insert") { use(snippet, false) }.disabled(!isReady).help("Put it in \(place) without running it")
            Button("Run") { use(snippet, true) }.disabled(!isReady).help("Run it in \(place)")
            Menu("More", systemImage: "ellipsis.circle") {
                SnippetBroadcastItems(snippet: snippet)
                Divider()
                Button("Edit…") { model.showsSnippets = false; model.snippetRequest = .init(snippet: snippet) }
                Button("Move Up") { model.moveSnippet(snippet.id, by: -1) }.disabled(model.state.snippets.first?.id == snippet.id)
                Button("Move Down") { model.moveSnippet(snippet.id, by: 1) }.disabled(model.state.snippets.last?.id == snippet.id)
            }
            .labelStyle(.iconOnly).menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize()
        }
        .controlSize(.small)
        .padding(Space.s)
        .background(.quaternary.opacity(isChosen ? 1 : 0), in: .rect(cornerRadius: Radius.small))
        .accessibilityElement(children: .contain).accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

/// The menu items that send a snippet to every terminal. Both ask first.
struct SnippetBroadcastItems: View {
    @Environment(AppModel.self) private var model
    let snippet: Snippet

    var body: some View {
        let count = model.deck.receivers.count
        Group {
            Button("Run in All Terminals (\(count))…") { model.showsSnippets = false; model.deck.useEverywhere(snippet, thenReturn: true) }
            Button("Insert in All Terminals (\(count))…") { model.showsSnippets = false; model.deck.useEverywhere(snippet, thenReturn: false) }
        }
        .disabled(count == 0)
    }
}

struct SnippetSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let snippet: Snippet?
    @State private var name: String
    @State private var command: String
    @State private var problem: String?
    @State private var asksToDelete = false

    init(snippet: Snippet?) {
        self.snippet = snippet
        _name = State(initialValue: snippet?.name ?? "")
        _command = State(initialValue: snippet?.command ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text(snippet == nil ? "New Snippet" : "Edit Snippet").font(.headline).accessibilityAddTraits(.isHeader)
            TextField("Name", text: $name, prompt: Text("Name, such as Disk space")).accessibilityLabel("Name").textFieldStyle(.roundedBorder)
            TextEditor(text: $command).font(.body.monospaced()).scrollContentBackground(.hidden)
                .autocorrectionDisabled()
                .padding(Space.gap).frame(height: 120).background(.background, in: .rect(cornerRadius: Radius.small))
                .overlay { RoundedRectangle(cornerRadius: Radius.small).strokeBorder(.separator) }
                .accessibilityLabel("Command")
            Text("Snippets are saved as plain text, so don't put passwords in them.").font(.callout).foregroundStyle(.quiet)
            if command.trimmingCharacters(in: .newlines).contains(where: \.isNewline) {
                Text("Some simple shells, such as dash, run each line as soon as it's inserted.").font(.callout).foregroundStyle(.quiet)
            }
            if let problem { SheetProblem(problem) }
            HStack {
                if snippet != nil { Button("Delete…", role: .destructive) { asksToDelete = true } }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Snippet", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .padding(Space.l)
        .frame(width: 460)
        .confirmationDialog("Delete “\(snippet?.name ?? "")”?", isPresented: $asksToDelete) {
            Button("Delete Snippet", role: .destructive) { if let snippet { model.deleteSnippet(snippet.id) }; dismiss() }
        }
    }

    private func save() {
        do {
            model.save(try snippet.map { try Snippet(id: $0.id, name: name, command: command) } ?? Snippet(name: name, command: command))
            dismiss()
        } catch { problem = error.localizedDescription }
    }
}
