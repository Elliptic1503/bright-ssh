import SSHineCore
import SwiftUI

/// Edits of one server's settings that aren't saved yet. The model keeps them, so they survive a look at another server.
@Observable
final class SettingsDraft {
    var fields: SettingsFields
    private(set) var saved: SettingsFields
    /// For a server that ssh can't keep settings for without a name of its own.
    var ownName = ""
    var problem: String?
    var isSaving = false

    init(_ server: Server) {
        let fields = SettingsFields(server)
        (self.fields, saved) = (fields, fields)
    }

    var isChanged: Bool { fields != saved }

    func revert() { fields = saved; ownName = ""; problem = nil }

    /// Follows what's in the files, but never over something that was typed.
    func refresh(_ server: Server) {
        let new = SettingsFields(server)
        if !isChanged { fields = new }
        saved = new
    }
}

/// A change to ~/.ssh/config that saving needs, to be looked at first.
struct ConfigRequest: Identifiable {
    let id = UUID()
    let server: Server, settings: ServerSettings, ownName: String?, change: SharedConfig.Change
}

enum SettingsField: Hashable { case name, user, port, key, jump }

/// Settings, keys and fingerprints of the current server. Each value says where it comes from.
struct Inspector: View {
    @Environment(AppModel.self) private var model
    let server: Server
    @State private var origins: SettingOrigins?
    @State private var showsMore = false
    @State private var confirmsReset = false
    @State private var confirmsKeyRemoval = false
    @FocusState private var focus: SettingsField?

    var body: some View {
        let draft = model.draft(of: server)
        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                header
                connection(draft)
                if let resolved = server.resolved { login(PasswordAccount(resolved)) }
                checks
                hostKeys
            }
            .padding(Space.l)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { if needsSaving(draft) { saveBar(draft) } }
        .onChange(of: server) { draft.refresh(server) }
        .task(id: server.settings) { origins = await model.shared.origins(for: server.target) }
        .onChange(of: model.inspectorFocus, initial: true) {
            guard let field = model.inspectorFocus else { return }
            model.inspectorFocus = nil
            // The field may only just be on its way to the window.
            Task { focus = field }
        }
        .onExitCommand { model.leaveInspector() }
        .removesHostKeys(of: server, isPresented: $confirmsKeyRemoval)
        .confirmationDialog("Remove SSHine's settings for \(server.displayName)?", isPresented: $confirmsReset) {
            Button("Remove Settings", role: .destructive) { draft.revert(); model.save(ServerSettings(), of: server, ownName: nil, draft: draft) }
        } message: { Text("What the rest of your ssh config says still applies.") }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            MarkView(mark: model.mark(of: server), size: 15).alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(server.displayName).font(.title3.weight(.semibold)).textSelection(.enabled).accessibilityAddTraits(.isHeader)
                Text(model.isChecking(server) ? "Checking now…" : model.status(of: server).summary).foregroundStyle(.quiet)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Connection

    @ViewBuilder private func connection(_ draft: SettingsDraft) -> some View {
        @Bindable var draft = draft
        let inherited = origins?.inherited
        InspectorSection("Connection") {
            if let problem = server.problem, server.resolved == nil { Text(problem).foregroundStyle(.quiet).textSelection(.enabled) }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Space.m, verticalSpacing: Space.m) {
                if model.snapshot.needsOwnName(server), draft.isChanged {
                    row("Name", "ssh can't keep the ports of \(server.target.host) apart, so this one needs a name.") {
                        TextField("Name", text: $draft.ownName, prompt: prompt(suggestedName)).focused($focus, equals: .name).accessibilityLabel("Name")
                    }
                }
                if let resolved = server.resolved {
                    row("Address", source("hostname", isSet: server.settings?.hostName != nil, isInName: origins?.source(of: "hostname", isSetHere: false) == .standard)) { Text(resolved.hostname).font(.body.monospaced()).textSelection(.enabled) }
                }
                row("Username", source("user", isSet: server.settings?.user != nil, draft.fields.user != draft.saved.user, isInName: server.target.user != nil)) {
                    TextField("Username", text: $draft.fields.user, prompt: prompt(inherited?.user)).focused($focus, equals: .user).accessibilityLabel("Username")
                }
                row("Port", source("port", isSet: server.settings?.port != nil, draft.fields.port != draft.saved.port, isInName: server.target.port != nil)) {
                    TextField("Port", text: $draft.fields.port, prompt: prompt(inherited.map { String($0.port) })).focused($focus, equals: .port).accessibilityLabel("Port")
                }
                row("Key", source("identityfile", isSet: server.settings?.identityFile != nil, draft.fields.key != draft.saved.key)) {
                    HStack(spacing: Space.xs) {
                        TextField("Key", text: $draft.fields.key, prompt: prompt(inheritedKey)).focused($focus, equals: .key).accessibilityLabel("Key")
                        Menu("Choose Key", systemImage: "chevron.up.chevron.down") {
                            ForEach(privateKeys, id: \.self) { path in Button((path as NSString).lastPathComponent) { draft.fields.key = path } }
                            if !privateKeys.isEmpty { Divider() }
                            Button("Other…") { if let path = chooseKey() { draft.fields.key = path } }
                        }
                        .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).labelStyle(.iconOnly).fixedSize()
                    }
                }
                row("Jump host", source("proxyjump", isSet: server.settings?.proxyJump != nil, draft.fields.jump != draft.saved.jump)) {
                    HStack(spacing: Space.xs) {
                        TextField("Jump host", text: $draft.fields.jump, prompt: prompt(inherited.map { $0.proxyJump ?? "None" })).focused($focus, equals: .jump).accessibilityLabel("Jump host")
                        Menu("Choose Jump Host", systemImage: "chevron.up.chevron.down") {
                            if inherited?.proxyJump != nil { Button("None") { draft.fields.jump = "none" }; Divider() }
                            ForEach(jumpNames, id: \.self) { name in Button(name) { draft.fields.jump = name } }
                        }
                        .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).labelStyle(.iconOnly).fixedSize()
                    }
                }
            }
            .textFieldStyle(.roundedBorder).autocorrectionDisabled()
            .onSubmit { model.prepareToSave(server) }
            more(draft)
        }
        .disabled(draft.isSaving)
    }

    private func more(_ draft: SettingsDraft) -> some View {
        @Bindable var draft = draft
        let values = origins?.inherited.values
        return DisclosureGroup("More options", isExpanded: $showsMore) {
            VStack(alignment: .leading, spacing: Space.m) {
                Toggle("Offer only this key, not the others in the agent", isOn: $draft.fields.onlyThisKey)
                Toggle("Let ssh keep the key's passphrase in the Keychain",
                       isOn: Binding(get: { draft.fields.useKeychain ?? (values?["usekeychain"]?.first == "yes") }, set: { draft.fields.useKeychain = $0 }))
                choice("Agent forwarding", $draft.fields.forwardAgent, "forwardagent")
                choice("Compression", $draft.fields.compression, "compression")
                Picker("Keep-alive", selection: $draft.fields.keepAlive) {
                    let seconds = values?["serveraliveinterval"]?.first.flatMap(Int.init) ?? 0
                    Text("\(seconds == 0 ? "Off" : "Every \(seconds) seconds") (\(sourceName("serveraliveinterval")))").tag(Int?.none)
                    Divider()
                    Text("Off").tag(Int?.some(0))
                    ForEach(([15, 30, 60, 120, 300] + (draft.fields.keepAlive.map { [$0] } ?? [])).filter { $0 > 0 }.removingRepeats(), id: \.self) { Text("Every \($0) seconds").tag(Int?.some($0)) }
                }
                if let settings = server.settings, settings.hostName == nil { Button("Remove SSHine's Settings…") { confirmsReset = true }.help("Goes back to what the rest of your ssh config says") }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
            .padding(.top, Space.s)
        }
    }

    private func choice(_ title: String, _ value: Binding<Bool?>, _ key: String) -> some View {
        Picker(title, selection: value) {
            Text("\(origins?.inherited.values[key]?.first == "yes" ? "On" : "Off") (\(sourceName(key)))").tag(Bool?.none)
            Divider()
            Text("On").tag(Bool?.some(true))
            Text("Off").tag(Bool?.some(false))
        }
    }

    private func row(_ title: String, _ source: String, @ViewBuilder content: () -> some View) -> some View {
        GridRow {
            Text(title).foregroundStyle(.quiet)
            VStack(alignment: .leading, spacing: 3) {
                content()
                if !source.isEmpty { Text(source).font(.callout).foregroundStyle(.quiet).fixedSize(horizontal: false, vertical: true).frame(minWidth: 100, alignment: .leading) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain).accessibilityHint(source)
        }
    }

    /// The value that applies if the field stays empty. It has to be readable, so it isn't as pale as other prompts.
    private func prompt(_ text: String?) -> Text { Text(text ?? "").foregroundStyle(.quiet) }

    private func sourceName(_ key: String) -> String {
        switch origins?.source(of: key, isSetHere: false) {
        case .config?: "~/.ssh/config"
        default: "ssh default"
        }
    }

    /// Where a value comes from. `isInName` is for what's part of the server's own entry instead of its settings.
    private func source(_ key: String, isSet: Bool, _ isEdited: Bool = false, isInName: Bool = false) -> String {
        if isEdited { return "Not saved yet" }
        if isSet { return "Set in SSHine" }
        // Such as the port of "[example.org]:2222".
        if isInName, server.origin == .added { return "Typed when you connected" }
        if isInName, server.origin == .knownHosts { return "From known_hosts" }
        return origins == nil ? "" : "From \(sourceName(key))".replacingOccurrences(of: "From ssh default", with: "ssh default")
    }

    private var inheritedKey: String? {
        guard let origins else { return nil }
        // Nobody needs to see the list of names that ssh tries by itself.
        guard origins.source(of: "identityfile", isSetHere: false) == .config, let first = origins.inherited.identityFiles.first else { return "ssh's usual keys" }
        let path = (first as NSString).abbreviatingWithTildeInPath
        // The name says more than the start of a long path.
        return path.count > 24 ? "…/" + (path as NSString).lastPathComponent : path
    }

    // MARK: Saving

    private func needsSaving(_ draft: SettingsDraft) -> Bool {
        draft.isChanged || (server.origin == .added && server.settings == nil && (server.target.user != nil || server.target.port != nil))
    }

    private func saveBar(_ draft: SettingsDraft) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if let problem = draft.problem {
                HStack(alignment: .firstTextBaseline, spacing: Space.gap) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.warning).accessibilityHidden(true)
                    Text(problem).textSelection(.enabled)
                }
                .fixedSize(horizontal: false, vertical: true).frame(minWidth: 200, alignment: .leading)
            }
            HStack {
                Text(draft.isSaving ? "Checking with ssh…" : "Terminal and other apps use these too").font(.callout).foregroundStyle(.quiet).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if draft.isChanged { Button("Revert") { draft.revert() } }
                Button("Save") { model.prepareToSave(server) }.buttonStyle(.borderedProminent)
            }
            .disabled(draft.isSaving)
        }
        .padding(.horizontal, Space.l).padding(.vertical, Space.m)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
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

    private func chooseKey() -> String? {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: model.options.paths.folder)
        panel.showsHiddenFiles = true
        panel.message = "Choose a private key"
        return panel.runModal() == .OK ? panel.url.map { ($0.path as NSString).abbreviatingWithTildeInPath } : nil
    }

    // MARK: Logging in

    private func login(_ account: PasswordAccount) -> some View {
        let isSaved = model.hasPassword(for: account)
        return InspectorSection("Key and password") {
            Text(isSaved ? "A password for \(account.description) is saved in your Keychain. Your keys are tried first." : "No password is saved. If no key works, ssh asks in the terminal.")
                .foregroundStyle(.quiet)
            Flow(spacing: Space.s, lineSpacing: Space.s) {
                Button("Set Up Key…") { model.keyRequest = server }
                Button(isSaved ? "Change Password…" : "Save Password…") { model.passwordRequest = account }
                if isSaved { Button("Remove Password") { model.removePassword(for: account) } }
            }
        }
    }

    private var checks: some View {
        let report = model.login(of: server), minutes = Int(model.state.loginInterval / 60)
        return InspectorSection("Login checks") {
            Toggle(isOn: Binding(get: { model.state.loginChecks.contains(server.id) }, set: { model.setLoginChecks($0, for: server) })) {
                Text("Log in every \(minutes) minutes to see if a reboot is needed\(server.resolved?.indirectRoute == nil ? "" : ", and if the server is online")")
            }
            if let report {
                if let problem = report.problem { LoginProblemView(problem: problem, date: report.attemptedAt, server: server) { model.retryLogin(server.target) } }
                if let system = report.system {
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Space.m, verticalSpacing: Space.gap) {
                        fact("Reboot", Self.title(system.reboot), help: system.reboot.reason)
                        fact("System", system.name)
                        fact("Kernel", system.kernel)
                        if let date = report.loggedInAt { fact("Last login", When.text(date)) }
                    }
                }
                if report.isChecking { Text("Checking now…").foregroundStyle(.quiet) }
            }
        }
    }

    private static func title(_ need: RebootNeed) -> String {
        switch need {
        case .needed: "Needed. \(need.reason)"
        case .notNeeded: "Not needed"
        case .unknown: "Can't tell. \(need.reason)"
        }
    }

    // MARK: Host keys

    private var hostKeys: some View {
        InspectorSection(server.keys.count > 1 ? "Host keys" : "Host key") {
            if server.keys.isEmpty { Text("None stored yet. ssh shows you the fingerprint the first time you connect.").foregroundStyle(.quiet) }
            ForEach(server.keys) { key in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: Space.gap) {
                        Text(HostKeyFingerprint.displayName(forKeyType: key.keyType))
                        if key.marker == .revoked { Label("Revoked", systemImage: Concern.Kind.hostKeyChanged.symbol).foregroundStyle(Color.alarm) }
                        if key.marker == .certAuthority { Text("Certificate authority").foregroundStyle(.quiet) }
                    }
                    if let fingerprint = key.fingerprint { Fingerprint(fingerprint) } else { Text("Unreadable key") }
                    Text((["known_hosts, line \(key.line)", key.isHashed ? "hashed" : "", key.comment]).filter { !$0.isEmpty }.joined(separator: ", ")).font(.callout).foregroundStyle(.quiet)
                }
                .accessibilityElement(children: .combine)
            }
            if let files = otherKeyFiles { Text("Your ssh config also looks in \(files).").foregroundStyle(.quiet) }
            Flow(spacing: Space.s, lineSpacing: Space.s) {
                Button("Compare with Server…") { model.compareRequest = server }.disabled(server.resolved == nil).help("Asks the server for its current key without logging in")
                if server.keys.contains(where: { $0.marker == nil }) { Button("Remove Stored Keys…") { confirmsKeyRemoval = true } }
            }
            if let exchange = model.keyExchange(of: server) { keyExchange(exchange).padding(.top, Space.xs) }
            Text(listed).font(.callout).foregroundStyle(.quiet).textSelection(.enabled)
        }
    }

    /// How the last login agreed on its secret, and what that means.
    private func keyExchange(_ exchange: KeyExchange) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: Space.gap) {
                if exchange.isPostQuantum == false { Image(systemName: KeyExchange.classicalSymbol).foregroundStyle(Color.warning).accessibilityHidden(true) }
                Text(exchange.isPostQuantum == true ? "Post-quantum key exchange" : exchange.isPostQuantum == false ? "Key exchange isn't post-quantum yet" : "Key exchange")
            }
            Text(exchange.name).font(.callout.monospaced()).textSelection(.enabled)
            if exchange.isPostQuantum == false {
                Text("A quantum computer may one day read what someone records today. OpenSSH 9.0 or later on the server usually fixes this.").font(.callout).foregroundStyle(.quiet)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var otherKeyFiles: String? {
        guard !model.options.paths.isOverride, let files = server.resolved?.knownHostsFiles else { return nil }
        let others = files.filter { $0 != model.options.paths.knownHosts && $0 != model.options.paths.knownHosts + "2" }
        return others.isEmpty ? nil : others.map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: ", ")
    }

    /// Why the server is in the list at all.
    private var listed: String {
        let origin = switch server.origin {
        case .config(_, 0): "Named in SSHine"
        case .config(let file, let line): "Listed in \(model.options.paths.isOverride ? (file as NSString).lastPathComponent : (file as NSString).abbreviatingWithTildeInPath), line \(line)"
        case .knownHosts: "Listed in known_hosts"
        case .added: "Added when you connected to it"
        }
        let names = server.otherNames.map(Server.displayName).filter { ![server.resolved?.hostname, server.resolved?.endpoint.description].contains($0) }
        return origin + (names.isEmpty ? "." : ". Also known as \(names.inWords).")
    }

    private func fact(_ title: String, _ value: String, help: String? = nil) -> some View {
        GridRow {
            Text(title).foregroundStyle(.quiet)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).frame(minWidth: 100, maxWidth: .infinity, alignment: .leading).help(help ?? "")
        }
        .accessibilityElement(children: .combine)
    }
}

private struct InspectorSection<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) { self.title = title; self.content = content() }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            content
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(minWidth: 200, maxWidth: .infinity, alignment: .leading)
    }
}

extension AppModel {
    /// Shows a server's settings with the keyboard in one of the fields.
    func editSettings(of server: Server, _ field: SettingsField = .user) {
        if current?.id != server.id { show(.server(server.id)) }
        setShowsInspector(true)
        inspectorFocus = field
    }

    func leaveInspector() { if deck.tab == nil { focusPage() } else { deck.focusTerminal() } }

    /// Checks what's typed, then either saves it or first shows the change to ~/.ssh/config.
    func prepareToSave(_ server: Server) {
        let draft = draft(of: server)
        draft.problem = nil
        do {
            let settings = try draft.fields.settings(for: server)
            var name: String?
            if snapshot.needsOwnName(server) {
                name = draft.ownName.trimmingCharacters(in: .whitespaces)
                guard name?.isEmpty == false else {
                    inspectorFocus = .name
                    throw ResolveError(message: "Give the server a name first.")
                }
            }
            if settings.isEmpty, server.settings == nil { draft.revert(); return }
            if let change = try neededConfigChange() { configRequest = ConfigRequest(server: server, settings: settings, ownName: name, change: change) } else {
                save(settings, of: server, ownName: name, draft: draft)
            }
        } catch { draft.problem = error.localizedDescription }
    }

    func save(_ settings: ServerSettings, of server: Server, ownName: String?, draft: SettingsDraft) {
        draft.isSaving = true
        Task {
            defer { draft.isSaving = false }
            do {
                try await saveSettings(settings, for: server, ownName: ownName, change: nil)
                forgetDraft(of: server)
            } catch { draft.problem = error.localizedDescription }
        }
    }
}
