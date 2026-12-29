import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model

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
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}
