import SSHineCore
import SwiftUI

/// A server's files. Finder is the other side: drag things there and back.
struct FileBrowserView: View {
    @Environment(AppModel.self) private var model
    @Bindable var browser: FileBrowser

    var body: some View {
        VStack(spacing: 0) {
            switch browser.phase {
            case .ready:
                FileBar(browser: browser)
                Divider()
                if let problem = browser.problem { problemBar(problem) }
                FileTable(browser: browser).overlay { if browser.items.isEmpty { empty } }
            case .connecting:
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Logging in to \(browser.name)…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .stopped(let problem):
                LoginProblemPage(title: "Can't Show the Files", problem: problem, server: model.server(browser.serverID)) { browser.connect(askingAgain: true) }
            case .failed(let reason):
                ContentUnavailableView {
                    Label("Not Connected", systemImage: "bolt.horizontal.circle")
                } description: { Text(reason) } actions: { Button("Connect Again") { browser.connect(askingAgain: true) } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if !browser.transfers.isEmpty { TransferList(browser: browser) }
        }
        .sheet(item: $browser.sheet) { sheet in
            switch sheet {
            case .newFolder: NameSheet(title: "New Folder", prompt: "Name", button: "Create") { browser.makeFolder(named: $0) }
            case .goToFolder: NameSheet(title: "Go to Folder", prompt: "/etc or ~/sites", button: "Go") { browser.open(typed: $0) }
            case .permissions(let items): PermissionsSheet(browser: browser, items: items)
            }
        }
        .sheet(item: Binding(get: { browser.questions.first }, set: { if $0 == nil, let question = browser.questions.first { browser.answer(question, nil) } })) {
            ConflictSheet(browser: browser, question: $0)
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { browser.deleting != nil }, set: { if !$0 { browser.deleting = nil } }), presenting: browser.deleting) { items in
            Button("Delete", role: .destructive) { browser.delete(items) }
        } message: { items in
            Text("\(items.contains { $0.attributes.kind == .folder } ? "Everything inside goes too. " : "")Servers don't have a Trash, so this can't be undone.")
        }
    }

    private var deleteTitle: String {
        guard let items = browser.deleting, let first = items.first else { return "" }
        return "Delete \(items.count == 1 ? "“\(first.name.text)”" : "\(items.count) items") from \(browser.name)?"
    }

    private var empty: some View {
        ContentUnavailableView {
            Label(browser.hiddenCount > 0 ? "Only Hidden Files" : "Empty Folder", systemImage: "folder")
        } description: { Text("Drag files here from Finder to copy them to \(browser.name).") }
            .allowsHitTesting(false)
    }

    private func problemBar(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Label(text, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).textSelection(.enabled)
            Spacer()
            Button("Dismiss", systemImage: "xmark") { browser.problem = nil }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).padding(.vertical, 8).background(.orange.opacity(0.14))
    }
}

/// Where we are, and what can be done here.
private struct FileBar: View {
    let browser: FileBrowser

    var body: some View {
        HStack(spacing: 8) {
            Group {
                Button("Back", systemImage: "chevron.left") { browser.goBack() }.disabled(browser.back.isEmpty).help("Back")
                Button("Forward", systemImage: "chevron.right") { browser.goForward() }.disabled(browser.forward.isEmpty).help("Forward")
            }
            trail
            Group {
                Button("Go to Folder", systemImage: "arrow.right.to.line") { browser.sheet = .goToFolder }.help("Go to Folder (⇧⌘G)")
                Button("Reload", systemImage: "arrow.clockwise") { browser.reload() }.help("Read this folder again")
                Button("Hidden Files", systemImage: browser.showsHidden ? "eye" : "eye.slash") { browser.toggleHidden() }
                    .help(browser.showsHidden ? "Hide hidden files (⇧⌘.)" : "Show hidden files (⇧⌘.)")
                Divider().frame(height: 16)
                Button("New Folder", systemImage: "folder.badge.plus") { browser.sheet = .newFolder }.help("New folder")
                Button("Upload", systemImage: "square.and.arrow.up") { browser.chooseUpload() }.help("Copy files to this folder")
                Button("Download", systemImage: "square.and.arrow.down") { browser.downloadSelection() }
                    .disabled(browser.selection.isEmpty).help("Copy the selected files to this Mac")
            }
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(.bar)
    }

    private var trail: some View {
        ScrollViewReader { scroller in
            ScrollView(.horizontal) {
                HStack(spacing: 2) {
                    ForEach(browser.folder?.trail ?? [], id: \.self) { path in
                        if path.parent?.parent != nil || path.parent != nil { Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary) }
                        Button(path.name?.text ?? browser.name) { browser.open(path) }
                            .buttonStyle(.plain).padding(.horizontal, 4).padding(.vertical, 3).contentShape(.rect)
                            .fontWeight(path == browser.folder ? .semibold : .regular)
                            .foregroundStyle(path == browser.folder ? .primary : .secondary)
                            .help(path.display)
                            .id(path)
                    }
                }
            }
            .scrollIndicators(.never)
            .onChange(of: browser.folder, initial: true) { if let folder = browser.folder { scroller.scrollTo(folder, anchor: .trailing) } }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: Transfers

private struct TransferList: View {
    let browser: FileBrowser

    var body: some View {
        Divider()
        ScrollView {
            VStack(spacing: 0) {
                ForEach(browser.transfers) { transfer in
                    TransferRow(transfer: transfer) { browser.dismiss(transfer) }
                    if transfer.id != browser.transfers.last?.id { Divider() }
                }
            }
        }
        .frame(height: min(CGFloat(browser.transfers.count) * 45, 180))
        .background(.bar)
    }
}

private struct TransferRow: View {
    let transfer: Transfer
    let dismiss: () -> Void
    @State private var showsIssues = false

    var body: some View {
        HStack(spacing: 10) {
            symbol.frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(title).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(detail).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
                if transfer.isRunning, let fraction { Bar(fraction: fraction) }
            }
            if case .finished(let issues) = transfer.phase, !issues.isEmpty {
                Button("Show") { showsIssues = true }.controlSize(.small).popover(isPresented: $showsIssues) { IssueList(issues: issues) }
            }
            Button(transfer.isRunning ? "Cancel" : "Dismiss", systemImage: "xmark.circle.fill") { transfer.isRunning ? transfer.cancel() : dismiss() }
                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).help(transfer.isRunning ? "Cancel" : "Dismiss")
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var symbol: some View {
        switch transfer.phase {
        case .preparing, .running:
            Image(systemName: transfer.kind == .upload ? "arrow.up.circle" : transfer.kind == .download ? "arrow.down.circle" : "trash").foregroundStyle(.tint)
        case .finished([]): Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, .green)
        case .finished, .failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.white, .orange)
        case .cancelled: Image(systemName: "stop.circle").foregroundStyle(.secondary)
        }
    }

    private var title: String {
        switch (transfer.kind, transfer.phase) {
        case (.upload, .finished): "Uploaded \(transfer.name)"
        case (.download, .finished): "Downloaded \(transfer.name)"
        case (.delete, .finished): "Deleted \(transfer.name)"
        case (_, .failed(let reason)): reason
        case (_, .cancelled): "Cancelled \(transfer.name)"
        case (.upload, _): "Uploading \(transfer.name)"
        case (.download, _): "Downloading \(transfer.name)"
        case (.delete, _): "Deleting \(transfer.name)"
        }
    }

    private var detail: String {
        let numbers = transfer.numbers
        switch transfer.phase {
        case .preparing: return "Looking…"
        case .running:
            let files = numbers.totalFiles > 1 ? "\(numbers.files) of \(numbers.totalFiles) files, " : ""
            if transfer.kind == .delete { return "\(numbers.files) deleted" }
            return "\(files)\(size(numbers.bytes)) of \(size(numbers.totalBytes)), \(size(UInt64(max(0, transfer.speed))))/s"
        case .finished(let issues):
            let done = transfer.kind == .delete ? "\(numbers.files) deleted" : "\(numbers.files) file\(numbers.files == 1 ? "" : "s"), \(size(numbers.bytes))"
            return issues.isEmpty ? done : "\(done), \(issues.count) problem\(issues.count == 1 ? "" : "s")"
        case .failed, .cancelled: return ""
        }
    }

    private var fraction: Double? {
        guard transfer.kind != .delete else { return nil }
        let numbers = transfer.numbers
        return numbers.totalBytes == 0 ? 0 : min(1, Double(numbers.bytes) / Double(numbers.totalBytes))
    }

    private func size(_ bytes: UInt64) -> String { Int64(clamping: bytes).formatted(.byteCount(style: .file)) }
}

/// Only drawn when the number changes. The system's own bar keeps the window busy all the time.
private struct Bar: View {
    let fraction: Double

    var body: some View {
        Capsule().fill(.quaternary)
            .overlay(alignment: .leading) { GeometryReader { Capsule().fill(.tint).frame(width: max(4, $0.size.width * fraction)) } }
            .frame(height: 4)
            .accessibilityElement().accessibilityLabel("Progress").accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
    }
}

private struct IssueList: View {
    let issues: [FileIssue]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(issue.name).fontWeight(.medium).lineLimit(2).truncationMode(.middle)
                        Text(issue.reason).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .textSelection(.enabled).padding()
        }
        .frame(width: 420, height: min(CGFloat(issues.count) * 56 + 30, 320))
    }
}

// MARK: Sheets

private struct NameSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String, prompt: String, button: String
    let done: (String) -> Void
    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title3.bold())
            TextField(prompt, text: $text, prompt: Text(prompt)).autocorrectionDisabled().focused($isFocused).onSubmit(finish)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(button, action: finish).keyboardShortcut(.defaultAction).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { isFocused = true }
    }

    private func finish() {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        dismiss()
        done(text)
    }
}

/// Asks before anything is replaced.
private struct ConflictSheet: View {
    let browser: FileBrowser
    let question: FileBrowser.Question

    var body: some View {
        let taken = question.plan.taken, isUpload = question.plan.direction == .upload
        VStack(alignment: .leading, spacing: 14) {
            Text(taken.count == 1 ? "A file with this name exists already" : "\(taken.count) files exist already").font(.title3.bold())
            Text("Replacing \(taken.count == 1 ? "it" : "them") \(isUpload ? "on \(browser.name)" : "on this Mac") can't be undone.").foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(taken, id: \.self) { Text($0).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).help($0) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
            .frame(height: min(CGFloat(taken.count) * 21 + 16, 180))
            .background(.background.secondary, in: .rect(cornerRadius: 8))
            HStack {
                Button("Cancel", role: .cancel) { browser.answer(question, nil) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Skip") { browser.answer(question, .skip) }.help("Copy only what isn't there yet")
                Button("Replace", role: .destructive) { browser.answer(question, .replace) }
                Button("Keep Both") { browser.answer(question, .keepBoth) }.keyboardShortcut(.defaultAction).help("Give the new ones a number")
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

private struct PermissionsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let browser: FileBrowser
    let items: [RemoteItem]
    @State private var octal = ""

    private var value: UInt32? { octal.count >= 3 ? UInt32(octal, radix: 8).flatMap { $0 <= 0o7777 ? $0 : nil } : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Permissions").font(.title3.bold())
                Text(items.count == 1 ? items[0].path.display : "\(items.count) items. All of them get the same permissions.").foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
            }
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
                GridRow {
                    Text("")
                    Text("Read"); Text("Write"); Text(items.allSatisfy(\.isFolder) ? "Open" : "Run")
                }
                .foregroundStyle(.secondary)
                ForEach(Array(["Owner", "Group", "Everyone"].enumerated()), id: \.offset) { row, title in
                    GridRow {
                        Text(title)
                        ForEach([4, 2, 1], id: \.self) { bit in
                            Toggle("\(title): \(bit == 4 ? "read" : bit == 2 ? "write" : "run")", isOn: binding(UInt32(bit) << UInt32((2 - row) * 3))).labelsHidden()
                        }
                    }
                }
            }
            HStack {
                TextField("Octal", text: $octal).labelsHidden().font(.body.monospaced()).frame(width: 70).autocorrectionDisabled()
                Text(value.map { String(SFTPAttributes(mode: $0).permissionText.dropFirst()) } ?? "Use three or four digits from 0 to 7.")
                    .font(value == nil ? .callout : .callout.monospaced()).foregroundStyle(.secondary)
            }
            if items.contains(where: \.isLink) { Text("For a link, this changes the file it leads to.").font(.callout).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Change") { if let value { dismiss(); browser.setPermissions(value, of: items) } }.keyboardShortcut(.defaultAction).disabled(value == nil)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear { octal = Self.text(items.first?.real.permissions ?? 0o644) }
    }

    private static func text(_ value: UInt32) -> String { let text = String(value, radix: 8); return String(repeating: "0", count: max(0, 3 - text.count)) + text }

    private func binding(_ bit: UInt32) -> Binding<Bool> {
        Binding { (value ?? 0) & bit != 0 } set: { octal = Self.text($0 ? (value ?? 0) | bit : (value ?? 0) & ~bit) }
    }
}

/// Everything the browser can do. The items are always there, so that their shortcuts are never missed.
struct FileCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandMenu("Files") {
            let browser = model.deck.tab?.browser.flatMap { $0.isReady ? $0 : nil }, items = browser?.selectedItems ?? []
            Group {
                Button("New Folder…") { browser?.sheet = .newFolder }.keyboardShortcut("n", modifiers: [.command, .option])
                Button("Upload…") { browser?.chooseUpload() }.keyboardShortcut("u", modifiers: [.command, .shift])
                Button("Go to Folder…") { browser?.sheet = .goToFolder }.keyboardShortcut("g", modifiers: [.command, .shift])
                Button("Enclosing Folder") { browser?.goUp() }
                Button("Back") { browser?.goBack() }.keyboardShortcut("[").disabled(browser?.back.isEmpty != false)
                Button("Forward") { browser?.goForward() }.keyboardShortcut("]").disabled(browser?.forward.isEmpty != false)
                Button("Reload") { browser?.reload() }
                Button(model.state.showsHiddenFiles ? "Hide Hidden Files" : "Show Hidden Files") { browser?.toggleHidden() }.keyboardShortcut(".", modifiers: [.command, .shift])
            }
            .disabled(browser == nil)
            Divider()
            Group {
                Button("Download…") { browser?.downloadSelection() }.keyboardShortcut("l", modifiers: [.command, .shift])
                Button("Rename") { browser?.renaming = items.first?.path }.disabled(items.count != 1)
                Button("Permissions…") { browser?.sheet = .permissions(items) }
                Button("Delete…") { browser?.deleting = items }
            }
            .disabled(items.isEmpty)
        }
    }
}
