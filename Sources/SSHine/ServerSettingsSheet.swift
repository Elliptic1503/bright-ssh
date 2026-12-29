import AppKit
import SSHineCore
import SwiftUI

/// Edits what sshine.conf says about one server. Empty fields fall back to the rest of the ssh config.
struct ServerSettingsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let server: Server

    @State private var user = ""
    @State private var port = ""
    @State private var key = ""
    @State private var jump = ""
    @State private var onlyThisKey = false
    @State private var useKeychain: Bool?
    @State private var agent: Bool?
    @State private var compression: Bool?
    @State private var keepAlive: Int?
    @State private var ownName = ""
    @State private var inherited: ResolvedHost?
    @State private var problem: String?
    @State private var isSaving = false
    @State private var preview: Preview?

    private struct Preview { let settings: ServerSettings, change: SharedConfig.Change }

    private var needsOwnName: Bool { model.snapshot.needsOwnName(server) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(preview == nil ? "Settings for \(server.displayName)" : "Change to your ssh config").font(.title2.bold())
                Text(preview == nil ? "Terminal and every other app that uses ssh will follow these too."
                    : "SSHine keeps its settings in a file of its own. This one line makes ssh read it.")
                    .foregroundStyle(.secondary)
            }
            .padding([.horizontal, .top], 20)
            if let preview { ConfigChangeView(change: preview.change).padding(20) } else { form }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 20)
            }
            buttons
        }
        .frame(width: 520)
        .task { load(); inherited = await model.shared.inherited(for: server.target) }
        .interactiveDismissDisabled(isSaving)
    }

    private var form: some View {
        Form {
            if needsOwnName {
                Section {
                    TextField("Name", text: $ownName, prompt: Text("for example, \(suggestedName)"))
                } footer: {
                    Text("""
                    \(server.target.host) is in your list on more than one port, and ssh can't keep settings for one of them apart. \
                    Give this one a name, and connect with “ssh name” in Terminal.
                    """).foregroundStyle(.secondary)
                }
            }
            Section {
                TextField("Username", text: $user, prompt: Text(inherited?.user ?? ""))
                TextField("Port", text: $port, prompt: Text(inherited.map { String($0.port) } ?? "22"))
                HStack {
                    TextField("Key", text: $key, prompt: Text("ssh's usual keys"))
                    Menu("Choose", systemImage: "key") {
                        ForEach(privateKeys, id: \.self) { path in Button((path as NSString).lastPathComponent) { key = path } }
                        if !privateKeys.isEmpty { Divider() }
                        Button("Other…", action: chooseKey)
                    }
                    .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
                }
                Toggle("Don't offer the other keys in my agent", isOn: $onlyThisKey)
                Toggle("Let ssh keep the key's passphrase in my Keychain", isOn: Binding(get: { useKeychain ?? (inherited?.values["usekeychain"]?.first == "yes") }, set: { useKeychain = $0 }))
                HStack {
                    TextField("Jump host", text: $jump, prompt: Text(inherited?.proxyJump ?? "none"))
                    Menu("Choose", systemImage: "server.rack") {
                        if inherited?.proxyJump != nil { Button("None") { jump = "none" }; Divider() }
                        ForEach(jumpNames, id: \.self) { name in Button(name) { jump = name } }
                    }
                    .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
                }
            } footer: {
                Text("Grey values come from the rest of your ssh config, and apply if you leave a field empty.").foregroundStyle(.secondary)
            }
            Section("Connection") {
                choice("Agent forwarding", $agent, inherited: inherited?.values["forwardagent"]?.first)
                choice("Compression", $compression, inherited: inherited?.values["compression"]?.first)
                Picker("Keep-alive", selection: $keepAlive) {
                    Text("From ssh config").tag(Int?.none)
                    Text("Off").tag(Int?.some(0))
                    ForEach([15, 30, 60, 120, 300], id: \.self) { Text("Every \($0) seconds").tag(Int?.some($0)) }
                    if let keepAlive, ![0, 15, 30, 60, 120, 300].contains(keepAlive) { Text("Every \(keepAlive) seconds").tag(Int?.some(keepAlive)) }
                }
            }
        }
        .formStyle(.grouped)
        .autocorrectionDisabled()
        .disabled(isSaving)
        .frame(height: needsOwnName ? 550 : 460)
    }

    private func choice(_ title: String, _ value: Binding<Bool?>, inherited: String?) -> some View {
        Picker(title, selection: value) {
            Text("From ssh config\(inherited.map { " (\($0 == "no" ? "off" : "on"))" } ?? "")").tag(Bool?.none)
            Text("On").tag(Bool?.some(true))
            Text("Off").tag(Bool?.some(false))
        }
    }

    private var buttons: some View {
        HStack {
            if preview != nil {
                Button("Back") { preview = nil; problem = nil }
            } else if let saved = model.server(server.id)?.settings, saved.hostName == nil {
                Button("Remove These Settings", role: .destructive) { save(ServerSettings(), change: nil) }
                    .help("Goes back to what the rest of your ssh config says")
            }
            Spacer()
            if isSaving { ProgressView().controlSize(.small) }
            Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button(preview == nil ? "Save" : "Add the Line and Save") { preview.map { save($0.settings, change: $0.change) } ?? prepare() }
                .keyboardShortcut(.defaultAction)
        }
        .disabled(isSaving)
        .padding(20)
    }

    private func load() {
        let settings = server.settings
        // A user or port typed in Quick Connect becomes a setting, so plain ssh gets there as well.
        user = settings?.user ?? server.target.user ?? ""
        port = (settings?.port ?? server.target.port).map(String.init) ?? ""
        key = settings?.identityFile ?? ""
        jump = settings?.proxyJump ?? ""
        onlyThisKey = settings?.identitiesOnly ?? false
        useKeychain = settings?.useKeychain
        agent = settings?.forwardAgent
        compression = settings?.compression
        keepAlive = settings?.keepAlive
    }

    private func typed() throws -> ServerSettings {
        func text(_ field: String) -> String? {
            let field = field.trimmingCharacters(in: .whitespaces)
            return field.isEmpty ? nil : field
        }
        let settings = ServerSettings(
            user: text(user), port: try text(port).map(InputCheck.port), identityFile: text(key).map { ($0 as NSString).abbreviatingWithTildeInPath },
            identitiesOnly: onlyThisKey ? true : nil, useKeychain: useKeychain, proxyJump: text(jump), forwardAgent: agent, compression: compression, keepAlive: keepAlive)
        try settings.validate()
        if let path = settings.identityFile, !FileManager.default.fileExists(atPath: (path as NSString).expandingTildeInPath) {
            throw ResolveError(message: "There's no key at \(path).")
        }
        if let jump = settings.proxyJump, server.configNames.contains(jump) { throw ResolveError(message: "A server can't be its own jump host.") }
        return settings
    }

    /// Checks the fields, then either saves or first shows the change to ~/.ssh/config.
    private func prepare() {
        problem = nil
        do {
            let settings = try typed()
            if needsOwnName, ownName.trimmingCharacters(in: .whitespaces).isEmpty { throw ResolveError(message: "Give the server a name first.") }
            if settings.isEmpty && server.settings == nil { dismiss(); return }
            if let change = try model.neededConfigChange() { preview = Preview(settings: settings, change: change) } else { save(settings, change: nil) }
        } catch { problem = error.localizedDescription }
    }

    private func save(_ settings: ServerSettings, change: SharedConfig.Change?) {
        isSaving = true
        problem = nil
        let name = needsOwnName ? ownName.trimmingCharacters(in: .whitespaces) : nil
        Task {
            defer { isSaving = false }
            do {
                try await model.saveSettings(settings, for: server, ownName: name, change: change)
                dismiss()
            } catch { problem = error.localizedDescription }
        }
    }

    private var suggestedName: String {
        let first = server.target.host.split(separator: ".").first.map(String.init) ?? ""
        // The start of an address says nothing.
        let name = first.contains { $0.isLetter } && !server.target.host.contains(":") ? first : "server"
        return "\(name)-\(server.resolved?.port ?? 22)"
    }

    private var jumpNames: [String] {
        model.snapshot.servers.filter { $0.id != server.id }.compactMap(\.configNames.first).removingRepeats().sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var privateKeys: [String] {
        let folder = model.options.paths.folder
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".pub") }.map { String($0.dropLast(4)) }
            .filter { FileManager.default.fileExists(atPath: folder + "/" + $0) }.sorted()
            .map { (folder + "/" + $0 as NSString).abbreviatingWithTildeInPath }
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: model.options.paths.folder)
        panel.showsHiddenFiles = true
        panel.message = "Choose a private key"
        if panel.runModal() == .OK, let url = panel.url { key = (url.path as NSString).abbreviatingWithTildeInPath }
    }
}

private extension Array where Element: Hashable {
    func removingRepeats() -> [Element] { var seen = Set<Element>(); return filter { seen.insert($0).inserted } }
}

/// Shows exactly what will change in ~/.ssh/config.
struct ConfigChangeView: View {
    let change: SharedConfig.Change

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 0) {
                Text((change.file as NSString).abbreviatingWithTildeInPath).font(.caption.bold()).foregroundStyle(.secondary).padding(8)
                Divider()
                VStack(alignment: .leading, spacing: 2) {
                    if let added = change.added { line("+", added, .green) }
                    // When the line moves to the top, the old one is somewhere further down.
                    if change.added == nil { removed }
                    ForEach(Array(change.context.enumerated()), id: \.offset) { line(" ", $1, nil) }
                    if !change.context.isEmpty { line(" ", "…", nil) }
                    if change.added != nil { removed }
                }
                .padding(.vertical, 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: .rect(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.separator) }
            Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var removed: some View { ForEach(change.removed, id: \.self) { line("−", $0, .red) } }

    private func line(_ mark: String, _ text: String, _ colour: Color?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(mark).foregroundStyle(colour ?? .secondary)
            Text(text.isEmpty ? " " : text).foregroundStyle(colour == nil ? .secondary : .primary).lineLimit(1).truncationMode(.middle)
        }
        .font(.callout.monospaced())
        .padding(.horizontal, 8)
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
        VStack(alignment: .leading, spacing: 14) {
            Text("Password for \(account.description)").font(.title3.bold())
            SecureField("Password", text: $password).onSubmit(save)
            Text("""
            It's kept in your login keychain. ssh still tries your keys first. The app sends the password only when ssh asks for \
            exactly this login, and only once per connection, so a wrong one won't get you banned. Jump hosts never get it.
            """).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let problem { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction).disabled(password.isEmpty)
            }
        }
        .padding(20)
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
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect to \(server.displayName) as").font(.title3.bold())
            TextField("Username", text: $user, prompt: Text(server.resolved?.user ?? "")).onSubmit(connect)
            Text("This is for one connection. To change it for good, use the server's settings.").font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Connect", action: connect).keyboardShortcut(.defaultAction).disabled(user.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func connect() {
        guard !user.isEmpty else { return }
        dismiss()
        model.connect(to: server, as: user.trimmingCharacters(in: .whitespaces))
    }
}
