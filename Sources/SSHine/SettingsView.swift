import SSHineCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var request: SharedConfig.Change?
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                Picker("Check if servers are online", selection: Binding(get: { model.state.checkInterval }, set: { model.setCheckInterval($0) })) {
                    ForEach([1, 2, 5, 10, 15, 30], id: \.self) { Text("Every \($0) minute\($0 == 1 ? "" : "s")").tag(TimeInterval($0 * 60)) }
                    Divider()
                    Text("Never").tag(TimeInterval(0))
                }
            } footer: {
                Text("""
                A check opens a connection to the ssh port and closes it again, without logging in. \
                If a server runs fail2ban in its ddos or aggressive mode, checking more often than every 5 minutes can get this Mac banned.
                """)
                .foregroundStyle(.secondary)
            }
            Section {
                Picker("Check for reboots by logging in", selection: Binding(get: { model.state.loginInterval }, set: { model.setLoginInterval($0) })) {
                    ForEach([5, 15, 30, 60], id: \.self) { Text($0 == 60 ? "Every hour" : "Every \($0) minutes").tag(TimeInterval($0 * 60)) }
                }
            } footer: {
                Text("Only for servers where you've turned on login checks. If one refuses the login, SSHine stops trying it until you say so.")
                    .foregroundStyle(.secondary)
            }
            Section("Terminal") {
                Stepper("Text size: \(Int(model.state.fontSize))", value: Binding(get: { model.state.fontSize }, set: { model.setFontSize($0) }), in: 8...40)
                Toggle("Ask before closing a connected terminal", isOn: Binding(get: { model.state.confirmsClosing }, set: { model.setConfirmsClosing($0) }))
                Toggle("Reconnect reopened terminals without a click", isOn: Binding(get: { model.state.reconnects }, set: { model.setReconnects($0) }))
                    .help("SSHine reopens your tabs when it starts. If a server refuses the login, its other terminals keep waiting.")
                Toggle("Let servers copy text to the clipboard", isOn: Binding(get: { model.state.allowsClipboard }, set: { model.setAllowsClipboard($0) }))
                    .help("Lets tmux and vim on a server copy to this Mac. Servers can never read the clipboard.")
            }
            Section {
                LabeledContent("Settings shared with ssh", value: status)
                if case .notFirst(let line, let above, let block) = model.snapshot.sharedStatus {
                    Text(block.map { "SSHine's line is now line \(line), inside “\($0)”, so ssh ignores it for all other servers." }
                        ?? "SSHine's line is now line \(line), below “\(above)”. Whatever is above it wins.").foregroundStyle(.orange)
                    Button("Move It to the Top…") { plan { try model.shared.planSetUp() } }
                }
                if model.snapshot.sharedStatus != .notSetUp || !model.snapshot.appConfig.blocks.isEmpty {
                    Button("Undo Everything…", role: .destructive) { plan { try model.shared.planUndo() ?? leftover } }
                }
            } footer: {
                Text("""
                Server settings live in \((model.shared.appFile as NSString).abbreviatingWithTildeInPath). \
                One Include line at the top of your ssh config makes Terminal and other apps follow them too.
                """).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .sheet(item: $request) { change in
            VStack(alignment: .leading, spacing: 16) {
                Text(change.kind == .undo ? "Undo changes to your ssh config" : "Change to your ssh config").font(.title2.bold())
                ConfigChangeView(change: change)
                if change.kind == .undo {
                    let count = model.snapshot.appConfig.blocks.count
                    Text("This also moves sshine.conf to the Trash, with the settings for \(count) server\(count == 1 ? "" : "s"). Saved passwords stay in your Keychain.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let problem { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { request = nil }.keyboardShortcut(.cancelAction)
                    if change.kind == .undo {
                        Button("Undo Everything", role: .destructive) { model.undoSharedConfig(change); request = nil }
                    } else {
                        Button("Move to the Top") { repair(change) }.keyboardShortcut(.defaultAction)
                    }
                }
            }
            .padding(20)
            .frame(width: 500)
        }
        .alert("SSHine", isPresented: Binding(get: { problem != nil && request == nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") {}
        } message: { Text(problem ?? "") }
    }

    private var status: String {
        let count = model.snapshot.appConfig.blocks.count
        return switch model.snapshot.sharedStatus {
        case .notSetUp: count == 0 ? "Not set up" : "Not in use: the Include line is missing"
        case .active: "In use for \(count) server\(count == 1 ? "" : "s")"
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
