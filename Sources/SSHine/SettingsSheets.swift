import SSHineCore
import SwiftUI

/// The one change to ~/.ssh/config that SSHine ever needs, to look at before it's made.
struct ConfigChangeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: ConfigRequest
    @State private var problem: String?
    @State private var isSaving = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Add a line to your ssh config?").font(.headline).accessibilityAddTraits(.isHeader)
                Text("SSHine keeps its settings in a file of its own. This one line makes ssh read it.").foregroundStyle(.quiet)
            }
            ConfigChangeView(change: request.change)
            if let problem { SheetProblem(problem) }
            HStack {
                if isSaving { Text("Checking with ssh…").foregroundStyle(.quiet) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Line and Save", action: save).keyboardShortcut(.defaultAction)
            }
            .disabled(isSaving)
        }
        .padding(Space.l)
        .frame(width: 520)
        .interactiveDismissDisabled(isSaving)
    }

    private func save() {
        isSaving = true
        problem = nil
        Task {
            defer { isSaving = false }
            do {
                try await model.saveSettings(request.settings, for: request.server, ownName: request.ownName, change: request.change)
                model.forgetDraft(of: request.server)
                dismiss()
            } catch { problem = error.localizedDescription }
        }
    }
}

/// What went wrong, in a sheet that stays open for another try.
struct SheetProblem: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.gap) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.warning).accessibilityHidden(true)
            Text(text).textSelection(.enabled)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(minWidth: 200, maxWidth: .infinity, alignment: .leading)
    }
}

/// Shows exactly what will change in ~/.ssh/config.
struct ConfigChangeView: View {
    let change: SharedConfig.Change

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            VStack(alignment: .leading, spacing: 0) {
                Text((change.file as NSString).abbreviatingWithTildeInPath).font(.callout).foregroundStyle(.quiet).padding(Space.s)
                Divider()
                VStack(alignment: .leading, spacing: 2) {
                    if let added = change.added { line("+", added, .good) }
                    // When the line moves to the top, the old one is somewhere further down.
                    if change.added == nil { removed }
                    ForEach(Array(change.context.enumerated()), id: \.offset) { line(" ", $1, nil) }
                    if !change.context.isEmpty { line(" ", "…", nil) }
                    if change.added != nil { removed }
                }
                .padding(.vertical, Space.s)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: Radius.medium))
            Text(note).foregroundStyle(.quiet).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var removed: some View { ForEach(change.removed, id: \.self) { line("−", $0, .alarm) } }

    private func line(_ mark: String, _ text: String, _ colour: Color?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Text(mark).foregroundStyle(colour ?? .quietText)
            Text(text.isEmpty ? " " : text).foregroundStyle(colour == nil ? Color.quietText : .primary).lineLimit(1).truncationMode(.middle)
        }
        .font(.callout.monospaced())
        .padding(.horizontal, Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((colour ?? .clear).opacity(0.14))
    }

    private var note: String {
        var parts = [change.removesFile ? "SSHine made this file and nothing else is in it, so it will be removed." : "Nothing else in the file changes."]
        if let backup = change.backup { parts.append("A copy is saved first as \((backup as NSString).lastPathComponent).") }
        if change.createsFile { parts.append("You don't have an ssh config yet, so the file is new.") }
        if change.kind != .undo { parts.append("ssh uses the first value it finds, so the line has to be at the top. You can undo this in Settings.") }
        return parts.joined(separator: " ")
    }
}

/// Saves a password for one exact username, address and port.
struct PasswordSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let account: PasswordAccount
    @State private var password = ""
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text("Password for \(account.description)").font(.headline)
            SecureField("Password", text: $password).accessibilityLabel("Password").onSubmit(save)
            Text("""
            It's kept in your Keychain. Your keys are still tried first. SSHine sends the password only when ssh asks for exactly this \
            login, and only once per connection, so a wrong one won't get you banned. Jump hosts never get it.
            """).foregroundStyle(.quiet).fixedSize(horizontal: false, vertical: true)
            if let problem { SheetProblem(problem) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Password", action: save).keyboardShortcut(.defaultAction).disabled(password.isEmpty)
            }
        }
        .padding(Space.l)
        .frame(width: 440)
    }

    private func save() {
        do { try model.savePassword(password, for: account); password = ""; dismiss() } catch { problem = error.localizedDescription }
    }
}

/// Connects once with another username, without changing any settings.
struct ConnectAsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let server: Server
    @State private var user = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text("Connect to \(server.displayName) as").font(.headline)
            TextField("Username", text: $user, prompt: Text(server.resolved?.user ?? "")).accessibilityLabel("Username").onSubmit(connect)
            Text("For this connection only. The username for every connection is in the inspector.").foregroundStyle(.quiet).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Connect", action: connect).keyboardShortcut(.defaultAction).disabled(user.isEmpty)
            }
        }
        .padding(Space.l)
        .frame(width: 380)
    }

    private func connect() {
        guard !user.isEmpty else { return }
        dismiss()
        model.connect(to: server, as: user.trimmingCharacters(in: .whitespaces))
    }
}
