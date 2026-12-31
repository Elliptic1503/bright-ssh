import SSHineCore
import SwiftUI

/// What a tab shows when it couldn't log in.
struct LoginProblemPage: View {
    let title: String
    let problem: LoginProblem
    let server: Server?
    let retry: () -> Void

    var body: some View {
        StatePage(mark: .concern(problem.kind), title: title, text: problem.explanation) { LoginProblemButtons(problem: problem, server: server, retry: retry) }
    }
}

/// Says why a background login didn't work, and offers what would help.
struct LoginProblemView: View {
    let problem: LoginProblem
    var date: Date?
    /// Nil for a server that has gone from the list.
    let server: Server?
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(alignment: .firstTextBaseline, spacing: Space.gap) {
                Image(systemName: problem.kind.symbol).foregroundStyle(problem.kind.colour).accessibilityHidden(true)
                Text(problem.explanation + When.sentence(date, "Tried")).textSelection(.enabled)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
            LoginProblemButtons(problem: problem, server: server, retry: retry)
        }
    }
}

private struct LoginProblemButtons: View {
    @Environment(AppModel.self) private var model
    let problem: LoginProblem, server: Server?, retry: () -> Void

    var body: some View {
        Flow(spacing: Space.s, lineSpacing: Space.s) {
            if let server {
                switch problem {
                case .refused:
                    Button("Set Up Key…") { model.keyRequest = server }
                    if let resolved = server.resolved { Button("Save Password…") { model.passwordRequest = PasswordAccount(resolved) } }
                    Button("Open Terminal") { model.connect(to: server) }
                case .tooManyKeys: Button("Choose Key…") { model.editSettings(of: server, .key) }
                case .hostKeyChanged: Button("Compare Keys…") { model.compareKeys(ofServer: server.id) }
                case .hostKeyUnknown: Button("Open Terminal") { model.connect(to: server) }
                case .failed: EmptyView()
                }
            }
            Button("Try Again", action: retry)
        }
    }
}

private extension LoginProblem {
    var kind: Concern.Kind { self == .hostKeyChanged ? .hostKeyChanged : .loginStopped }
}
