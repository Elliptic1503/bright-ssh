import SSHineCore
import SwiftUI

/// The stored host keys next to the one the server offers right now. Keeping what's stored is the default.
struct CompareKeysSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let server: Server
    @State private var comparison: Result<HostKeyComparison, ResolveError>?
    @State private var confirmsRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            HStack(alignment: .top, spacing: Space.m) {
                if let mark { mark.font(.title2).accessibilityHidden(true) } else { ProgressView().controlSize(.small) }
                VStack(alignment: .leading, spacing: Space.s) {
                    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                    if !text.isEmpty { Text(text).foregroundStyle(.secondary).textSelection(.enabled) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: 200, maxWidth: .infinity, alignment: .leading)
            }
            if !rows.isEmpty {
                VStack(alignment: .leading, spacing: Space.m) {
                    ForEach(rows, id: \.self) { row in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.title).font(.callout).foregroundStyle(.secondary)
                            Text(row.key.fingerprint).font(.body.monospaced()).textSelection(.enabled)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            HStack {
                if hasChanged { Button("Remove Stored Keys…") { confirmsRemoval = true }.help("Only once you're sure that the new key is genuine") }
                Spacer()
                Button(hasChanged ? "Keep Stored Keys" : comparison == nil ? "Cancel" : "Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(Space.l)
        .frame(width: 540)
        .onExitCommand { dismiss() }
        .task {
            do { comparison = .success(.compare(stored: server.keys, offered: try await model.hostKeyTool.currentKey(of: server))) } catch {
                if !Task.isCancelled { comparison = .failure(ResolveError(message: error.localizedDescription)) }
            }
        }
        .removesHostKeys(of: server, isPresented: $confirmsRemoval) { dismiss() }
    }

    private var hasChanged: Bool {
        if case .success(.changed) = comparison { return true }
        return false
    }

    private var mark: AnyView? {
        switch comparison {
        case nil: nil
        case .success(.matches), .success(.certificateAuthority): AnyView(Image(systemName: "checkmark.seal.fill").foregroundStyle(.green))
        case .success(.changed), .success(.revoked): AnyView(MarkView(mark: .concern(.hostKeyChanged), size: 20))
        case .success(.differentType): AnyView(Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.warning))
        case .success(.unknownServer): AnyView(Image(systemName: "info.circle").foregroundStyle(.secondary))
        case .failure: AnyView(MarkView(mark: .concern(.offline), size: 20))
        }
    }

    private var title: String {
        let name = server.displayName
        return switch comparison {
        case nil: "Asking \(name) for its host key…"
        case .success(.matches): "\(name)'s host key matches the stored one"
        case .success(.changed): "\(name)'s host key has changed"
        case .success(.revoked): "\(name) uses a key that's been revoked"
        case .success(.differentType): "\(name) offers a different type of key"
        case .success(.certificateAuthority): "\(name) is trusted through a certificate authority"
        case .success(.unknownServer): "No key is stored for \(name) yet"
        case .failure: "\(name) didn't show its host key"
        }
    }

    private var text: String {
        switch comparison {
        case nil: "This doesn't log in."
        case .success(.matches): ""
        case .success(.changed): """
            If the server was reinstalled, that's expected. If not, something may be intercepting the connection. Check the new \
            fingerprint on the server itself, or with whoever runs it, before you remove the stored key.
            """
        case .success(.revoked): "known_hosts marks it as @revoked. Don't connect."
        case .success(.differentType(let known, _)): "Only \(known.map(name).inWords) is stored, so there's nothing to compare it with."
        case .success(.certificateAuthority): "This is the server's own key."
        case .success(.unknownServer): "ssh will ask about this one the first time you connect."
        case .failure(let error): error.message
        }
    }

    private struct Row: Hashable { let title: String, key: ServerKey }

    private var rows: [Row] {
        switch comparison {
        case .success(.matches(let key)): [Row(title: name(key), key: key)]
        case .success(.changed(let old, let new)): old.map { Row(title: "Stored \(name($0))", key: $0) } + [Row(title: "New \(name(new))", key: new)]
        case .success(.revoked(let key)): [Row(title: "Revoked \(name(key))", key: key)]
        case .success(.differentType(_, let new)), .success(.certificateAuthority(let new)), .success(.unknownServer(let new)): [Row(title: name(new), key: new)]
        case nil, .failure: []
        }
    }

    private func name(_ key: ServerKey) -> String { HostKeyFingerprint.displayName(forKeyType: key.type) }
}

extension View {
    /// Asks before the stored keys of a server go. Nothing puts a new one in their place but ssh's own question.
    func removesHostKeys(of server: Server, isPresented: Binding<Bool>, done: @escaping () -> Void = {}) -> some View {
        modifier(HostKeyRemoval(server: server, isPresented: isPresented, done: done))
    }
}

private struct HostKeyRemoval: ViewModifier {
    @Environment(AppModel.self) private var model
    let server: Server
    @Binding var isPresented: Bool
    let done: () -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog("Remove the stored keys for \(server.displayName)?", isPresented: $isPresented) {
            Button("Remove Stored Keys", role: .destructive) { Task { await model.removeHostKeys(of: server); done() } }
        } message: {
            Text("""
            ssh will show you the server's fingerprint and ask again the next time you connect. \
            ssh-keygen keeps the previous file as known_hosts.old.\(server.origin == .knownHosts
                ? "\n\nThis server will also leave the list, because known_hosts is the only place it's recorded." : "")
            """)
        }
    }
}
