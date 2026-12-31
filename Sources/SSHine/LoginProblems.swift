import SSHineCore
import SwiftUI

/// What a tab shows when it couldn't log in.
struct LoginProblemPage: View {
    let title: String
    let problem: LoginProblem
    let server: Server?
    let retry: () -> Void

    var body: some View {
        StatePage(title: title) { LoginProblemView(problem: problem, server: server, retry: retry) }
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
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                let kind: Concern.Kind = problem == .hostKeyChanged ? .hostKeyChanged : .loginStopped
                Image(systemName: kind.symbol).foregroundStyle(kind.colour).accessibilityHidden(true)
                Text(problem.explanation + When.sentence(date, "Tried")).textSelection(.enabled)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
            Flow(spacing: Space.s, lineSpacing: Space.s) {
                if let server {
                    switch problem {
                    case .refused:
                        if let resolved = server.resolved { Button("Save Password…") { model.passwordRequest = PasswordAccount(resolved) } }
                        Button("Set Up Key…") { model.keyRequest = server }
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
}
