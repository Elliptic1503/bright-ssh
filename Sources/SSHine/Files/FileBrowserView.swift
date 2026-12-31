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
            case .connecting: WaitingForFiles(name: browser.name)
            case .stopped(let problem):
                LoginProblemPage(title: "\(browser.name)'s files need a login", problem: problem, server: model.server(browser.serverID)) { browser.connect(askingAgain: true) }
            case .failed(let reason):
                StatePage(mark: .concern(.offline), title: "Not connected to \(browser.name)'s files", text: reason) {
                    Button("Connect Again") { browser.connect(askingAgain: true) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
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
            Text(browser.hiddenCount > 0 ? "Only hidden files here" : "This folder is empty").font(.title3.weight(.semibold))
        } description: { Text("Drag files here from Finder to copy them to \(browser.name).").foregroundStyle(.quiet) }
            .allowsHitTesting(false)
    }

    private func problemBar(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            SheetProblem(text)
            Button("Dismiss", systemImage: "xmark") { browser.problem = nil }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.quiet)
        }
        .padding(.horizontal, Space.m).padding(.vertical, Space.s)
        .overlay(alignment: .bottom) { Divider() }
    }
}

/// Until the login is through. Quick ones don't need it, so it waits a moment.
private struct WaitingForFiles: View {
    let name: String
    @State private var isShown = false

    var body: some View {
        StatePage(title: "Logging in to \(name)…") {}
            .opacity(isShown ? 1 : 0)
            .task {
                try? await Task.sleep(for: .milliseconds(500))
                isShown = true
            }
    }
}

/// Where we are, and what can be done here.
private struct FileBar: View {
    let browser: FileBrowser

    var body: some View {
        HStack(spacing: Space.s) {
            Group {
                Button("Back", systemImage: "chevron.left") { browser.goBack() }.disabled(browser.back.isEmpty).help("Back (⌘[)")
                Button("Forward", systemImage: "chevron.right") { browser.goForward() }.disabled(browser.forward.isEmpty).help("Forward (⌘])")
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            trail
            Group {
                Button("Upload…") { browser.chooseUpload() }.help("Copy files from this Mac to this folder (⇧⌘U)")
                Button("Download…") { browser.downloadSelection() }.disabled(browser.selection.isEmpty).help("Copy the selected files to this Mac (⇧⌘L)")
            }
            .controlSize(.small)
            Menu("More", systemImage: "ellipsis.circle") {
                Button("New Folder…") { browser.sheet = .newFolder }
                Button("Go to Folder…") { browser.sheet = .goToFolder }
                Button("Reload") { browser.reload() }
                Divider()
                Button(browser.showsHidden ? "Hide Hidden Files" : "Show Hidden Files") { browser.toggleHidden() }
            }
            .labelStyle(.iconOnly).menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize().help("More for this folder")
        }
        .padding(.horizontal, Space.m)
        .frame(height: Height.bar)
    }

    private var trail: some View {
        ScrollViewReader { scroller in
            ScrollView(.horizontal) {
                HStack(spacing: 2) {
                    ForEach(browser.folder?.trail ?? [], id: \.self) { path in
                        if path.parent != nil { Image(systemName: "chevron.compact.right").foregroundStyle(.quiet).accessibilityHidden(true) }
                        Button(path.name?.text ?? browser.name) { browser.open(path) }
                            .buttonStyle(.plain).padding(.horizontal, Space.xs).padding(.vertical, 3).contentShape(.rect)
                            .fontWeight(path == browser.folder ? .semibold : .regular)
                            .foregroundStyle(path == browser.folder ? Color.primary : .quietText)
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
    }
}

private struct TransferRow: View {
    let transfer: Transfer
    let dismiss: () -> Void
    @State private var showsIssues = false

    var body: some View {
        HStack(spacing: Space.s) {
            symbol.frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(title).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(detail).font(.callout.monospacedDigit()).foregroundStyle(.quiet).lineLimit(1)
                }
                if transfer.isRunning, let fraction { Bar(fraction: fraction) }
            }
            if case .finished(let issues) = transfer.phase, !issues.isEmpty {
                Button("Show") { showsIssues = true }.controlSize(.small).popover(isPresented: $showsIssues) { IssueList(issues: issues) }
            }
            Button(transfer.isRunning ? "Cancel" : "Dismiss", systemImage: "xmark") { transfer.isRunning ? transfer.cancel() : dismiss() }
                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.quiet).help(transfer.isRunning ? "Cancel" : "Dismiss")
        }
        .padding(.horizontal, Space.m)
        .frame(height: 44)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var symbol: some View {
        switch transfer.phase {
        case .preparing, .running:
            Image(systemName: transfer.kind == .upload ? "arrow.up.circle" : transfer.kind == .download ? "arrow.down.circle" : "trash").foregroundStyle(.tint)
        case .finished([]): Image(systemName: "checkmark.circle").foregroundStyle(.quiet)
        case .finished, .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.warning)
        case .cancelled: Image(systemName: "stop.circle").foregroundStyle(.quiet)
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
            LazyVStack(alignment: .leading, spacing: Space.s) {
                ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(issue.name).fontWeight(.medium).lineLimit(2).truncationMode(.middle)
                        Text(issue.reason).font(.callout).foregroundStyle(.quiet).fixedSize(horizontal: false, vertical: true)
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
        VStack(alignment: .leading, spacing: Space.m) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            TextField(prompt, text: $text, prompt: Text(prompt)).accessibilityLabel(prompt).autocorrectionDisabled().focused($isFocused).onSubmit(finish)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(button, action: finish).keyboardShortcut(.defaultAction).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(Space.l)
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
        VStack(alignment: .leading, spacing: Space.m) {
            Text(taken.count == 1 ? "There's already a file with this name" : "\(taken.count) of these files are already there").font(.headline).accessibilityAddTraits(.isHeader)
            Text("Replacing \(taken.count == 1 ? "it" : "them") \(isUpload ? "on \(browser.name)" : "on this Mac") can't be undone.").foregroundStyle(.quiet)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Space.xs) {
                    ForEach(taken, id: \.self) { Text($0).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).help($0) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(Space.s)
            }
            .frame(height: min(CGFloat(taken.count) * 21 + 16, 180))
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: Radius.medium))
            HStack {
                Button("Cancel", role: .cancel) { browser.answer(question, nil) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Skip") { browser.answer(question, .skip) }.help("Copy only what isn't there yet")
                Button("Replace", role: .destructive) { browser.answer(question, .replace) }
                Button("Keep Both") { browser.answer(question, .keepBoth) }.keyboardShortcut(.defaultAction).help("Give the new ones a number")
            }
        }
        .padding(Space.l)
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
        VStack(alignment: .leading, spacing: Space.m) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Permissions").font(.headline).accessibilityAddTraits(.isHeader)
                Text(items.count == 1 ? items[0].path.display : "\(items.count) items. All of them get the same permissions.").foregroundStyle(.quiet).lineLimit(2).truncationMode(.middle)
            }
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
                GridRow {
                    Text("")
                    Text("Read"); Text("Write"); Text(items.allSatisfy(\.isFolder) ? "Open" : "Run")
                }
                .foregroundStyle(.quiet)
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
                TextField("Octal", text: $octal).accessibilityLabel("Permissions as a number").labelsHidden().font(.body.monospaced()).frame(width: 70).autocorrectionDisabled()
                Text(value.map { String(SFTPAttributes(mode: $0).permissionText.dropFirst()) } ?? "Use three or four digits from 0 to 7.")
                    .font(value == nil ? .callout : .callout.monospaced()).foregroundStyle(.quiet)
            }
            if items.contains(where: \.isLink) { Text("For a link, this changes the file it leads to.").font(.callout).foregroundStyle(.quiet) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Change Permissions") { if let value { dismiss(); browser.setPermissions(value, of: items) } }.keyboardShortcut(.defaultAction).disabled(value == nil)
            }
        }
        .padding(Space.l)
        .frame(width: 400)
        .onAppear { octal = Self.text(items.first?.real.permissions ?? 0o644) }
    }

    private static func text(_ value: UInt32) -> String { let text = String(value, radix: 8); return String(repeating: "0", count: max(0, 3 - text.count)) + text }

    private func binding(_ bit: UInt32) -> Binding<Bool> {
        Binding { (value ?? 0) & bit != 0 } set: { octal = Self.text($0 ? (value ?? 0) | bit : (value ?? 0) & ~bit) }
    }
}

/// Everything the browser can do. The items are always there, so that their shortcuts are never missed.
