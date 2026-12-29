import SSHineCore
import SwiftUI

/// Turns login checks on for one server, and shows what they found.
struct LoginCheckCard: View {
    @Environment(AppModel.self) private var model
    let server: Server

    var body: some View {
        let isOn = model.state.loginChecks.contains(server.id), report = model.login(of: server)
        Card("Login checks", symbol: "arrow.triangle.2.circlepath") {
            HStack(alignment: .firstTextBaseline) {
                Text("Log in every \(Int(model.state.loginInterval / 60)) minutes to see if a reboot is needed\(server.resolved?.indirectRoute == nil ? "" : ", and if the server is online"). Uses your keys\(hasPassword ? " and the saved password" : "").")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Toggle("Login checks", isOn: Binding(get: { isOn }, set: { model.setLoginChecks($0, for: server) })).labelsHidden().toggleStyle(.switch)
            }
            if let report {
                if let problem = report.problem {
                    LoginProblemView(problem: problem, date: report.attemptedAt, server: server) { model.retryLogin(server.target) }
                }
                if let system = report.system { SystemRows(system: system, date: report.loggedInAt) }
                if report.isChecking { Text("Checking now…").font(.caption).foregroundStyle(.secondary) }
            }
        }
    }

    private var hasPassword: Bool { server.resolved.map { model.hasPassword(for: PasswordAccount($0)) } ?? false }
}

private struct SystemRows: View {
    let system: SystemReport
    let date: Date?

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 8) {
            GridRow {
                Text("Reboot").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                RebootLabel(need: system.reboot, isLong: true)
            }
            GridRow {
                Text("System").foregroundStyle(.secondary)
                Text("\(system.name), \(system.kernel) \(system.machine)").textSelection(.enabled)
            }
            if let date {
                GridRow {
                    Text("Last login").foregroundStyle(.secondary)
                    Text(date, format: .dateTime.day().month().hour().minute())
                }
            }
        }
    }
}

/// Whether a reboot is pending, with a symbol so that it doesn't depend on colour.
struct RebootLabel: View {
    let need: RebootNeed
    var isLong = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            switch need {
            case .needed: Image(systemName: ServerState.rebootNeeded.symbol).foregroundStyle(.white, .orange)
            case .notNeeded: Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
            case .unknown: Image(systemName: "questionmark.circle.dashed").foregroundStyle(.secondary)
            }
            Text(title + (isLong ? ". \(need.reason)" : "")).fixedSize(horizontal: false, vertical: isLong)
        }
        .help(need.reason)
        .accessibilityElement(children: .combine)
    }

    private var title: String {
        switch need {
        case .needed: "Reboot needed"
        case .notNeeded: "No reboot needed"
        case .unknown: "Can't tell if a reboot is needed"
        }
    }
}

/// What a tab shows when it couldn't log in.
struct LoginProblemPage: View {
    let title: String
    let problem: LoginProblem
    let server: Server?
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title2.bold())
            LoginProblemView(problem: problem, server: server, retry: retry)
        }
        // Without a minimum, the split view asks how high this is with no width at all. Every letter then gets
        // a line of its own, and the window's contents are pushed out at the top.
        .padding(24).frame(minWidth: 320, maxWidth: 520).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Says why a background login didn't work, and offers what would help.
struct LoginProblemView: View {
    @Environment(AppModel.self) private var model
    let problem: LoginProblem
    var date: Date?
    /// Nil for a server that has gone from the list.
    let server: Server?
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(problem.explanation + ServerStatus.when(date, "Tried"), systemImage: problem == .hostKeyChanged ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(problem == .hostKeyChanged ? .red : .primary)
                .symbolRenderingMode(.multicolor).fixedSize(horizontal: false, vertical: true)
            HStack {
                if let server {
                    switch problem {
                    case .refused:
                        if let resolved = server.resolved { Button("Save Password…") { model.passwordRequest = PasswordAccount(resolved) } }
                        Button("Set Up a Key…") { model.keyRequest = server }
                        Button("Open Terminal") { model.connect(to: server) }
                    case .tooManyKeys: Button("Settings…") { model.settingsRequest = server }
                    case .hostKeyChanged: Button("Compare Keys…") { model.compareKeys(ofServer: server.id) }
                    case .hostKeyUnknown: Button("Open Terminal") { model.connect(to: server) }
                    case .failed: EmptyView()
                    }
                }
                Button("Try Again", action: retry)
            }
        }
    }
}
