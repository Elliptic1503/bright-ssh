import SSHineCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var request: SharedConfig.Change?
    @State private var problem: String?

    var body: some View {
        TabView {
            Tab("Checks", systemImage: "checkmark.circle") { pane { checks } }
            Tab("Terminal", systemImage: "terminal") { pane { terminal } }
            Tab("ssh Config", systemImage: "doc.text") { pane { config } }
        }
        .frame(width: 520)
        .sheet(item: $request) { change in
            VStack(alignment: .leading, spacing: Space.l) {
                Text(change.kind == .undo ? "Undo SSHine's changes to your ssh config?" : "Move SSHine's line to the top?").font(.headline).accessibilityAddTraits(.isHeader)
                ConfigChangeView(change: change)
                if change.kind == .undo {
                    let count = model.snapshot.appConfig.blocks.count
                    Text("This also moves sshine.conf to the Trash, with the settings for \(count) server\(count == 1 ? "" : "s"). Saved passwords stay in your Keychain.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let problem { SheetProblem(problem) }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { request = nil }.keyboardShortcut(.cancelAction)
                    if change.kind == .undo {
                        Button("Undo Everything", role: .destructive) { model.undoSharedConfig(change); request = nil }
                    } else {
                        Button("Move Line to Top") { repair(change) }.keyboardShortcut(.defaultAction)
                    }
                }
            }
            .padding(Space.l)
            .frame(width: 500)
        }
        .alert("Your ssh config wasn't changed", isPresented: Binding(get: { problem != nil && request == nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") {}
        } message: { Text(problem ?? "") }
    }

    private func pane(@ViewBuilder _ content: () -> some View) -> some View {
        Form(content: content).formStyle(.grouped).scrollDisabled(true).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var checks: some View {
        Section {
            Picker("Check if servers are online", selection: Binding(get: { model.state.checkInterval }, set: { model.setCheckInterval($0) })) {
                ForEach([1, 2, 5, 10, 15, 30], id: \.self) { Text("Every \($0) minute\($0 == 1 ? "" : "s")").tag(TimeInterval($0 * 60)) }
                Divider()
                Text("Never").tag(TimeInterval(0))
            }
        } footer: {
            footer("""
                A check opens a connection to the ssh port and closes it again, without logging in. If a server runs fail2ban in its \
                ddos or aggressive mode, checking more often than every 5 minutes can get this Mac banned.
                """)
        }
        Section {
            Picker("Log in to check for reboots", selection: Binding(get: { model.state.loginInterval }, set: { model.setLoginInterval($0) })) {
                ForEach([5, 15, 30, 60], id: \.self) { Text($0 == 60 ? "Every hour" : "Every \($0) minutes").tag(TimeInterval($0 * 60)) }
            }
        } footer: { footer("Only for servers with login checks turned on in the inspector. If one refuses the login, SSHine stops until you try again.") }
    }

    @ViewBuilder private var terminal: some View {
        Section { Stepper("Text size: \(Int(model.state.fontSize)) pt", value: Binding(get: { model.state.fontSize }, set: { model.setFontSize($0) }), in: 8...40) }
        Section {
            Toggle("Ask before closing a connected terminal", isOn: Binding(get: { model.state.confirmsClosing }, set: { model.setConfirmsClosing($0) }))
            Toggle(isOn: Binding(get: { model.state.reconnects }, set: { model.setReconnects($0) })) {
                Text("Reconnect terminals when SSHine starts")
                Text("If a server refuses the login, its other terminals keep waiting.")
            }
            Toggle(isOn: Binding(get: { model.state.allowsClipboard }, set: { model.setAllowsClipboard($0) })) {
                Text("Let servers copy text to the clipboard")
                Text("For tmux and vim. Servers can never read the clipboard.")
            }
        }
    }

    @ViewBuilder private var config: some View {
        Section {
            LabeledContent("Settings made in SSHine", value: status)
            if case .notFirst(let line, let above, let block) = model.snapshot.sharedStatus {
                SheetProblem(block.map { "SSHine's line is now line \(line), inside “\($0)”, so ssh ignores it for all other servers." }
                    ?? "SSHine's line is now line \(line), below “\(above)”. Whatever is above it wins.")
                Button("Move Line to Top…") { plan { try model.shared.planSetUp() } }
            }
            if model.snapshot.sharedStatus != .notSetUp || !model.snapshot.appConfig.blocks.isEmpty {
                Button("Undo Everything…") { plan { try model.shared.planUndo() ?? leftover } }
            }
        } footer: {
            footer("""
                Server settings live in \((model.shared.appFile as NSString).abbreviatingWithTildeInPath). One Include line at the top of \
                your ssh config makes Terminal and other apps follow them too.
                """)
        }
    }

    private func footer(_ text: String) -> some View { Text(text).foregroundStyle(.quiet).frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading) }

    private var status: String {
        let count = model.snapshot.appConfig.blocks.count
        return switch model.snapshot.sharedStatus {
        case .notSetUp: count == 0 ? "Not set up" : "Not in use: the Include line is missing"
        case .active: count == 0 ? "None" : "In use for \(count) server\(count == 1 ? "" : "s")"
        case .notFirst(_, _, let block): block == nil ? "Partly in use" : "Ignored for most servers"
        }
    }

    /// The Include line is already gone, so only the app's own file is left to clear away.
    private var leftover: SharedConfig.Change? {
        model.undoSharedConfig(nil)
        return nil
    }

    private func plan(_ make: () throws -> SharedConfig.Change?) {
        problem = nil
        do { request = try make() } catch { problem = error.localizedDescription }
    }

    private func repair(_ change: SharedConfig.Change) {
        Task {
            do { try await model.repairSharedConfig(change); request = nil } catch { problem = error.localizedDescription }
        }
    }
}
