import SSHineCore
import SwiftUI

struct HostKeysCard: View {
    @Environment(AppModel.self) private var model
    let server: Server
    /// Called once the result of a comparison is on the page.
    let reveal: () -> Void
    @State private var comparison: Result<HostKeyComparison, ResolveError>?
    @State private var isComparing = false
    @State private var confirmsRemoval = false

    private var plainKeys: [KnownHostEntry] { server.keys.filter { $0.marker == nil } }

    /// The warning has its own button for removing the old key.
    private var showsChangedKey: Bool {
        if case .success(.changed) = comparison { return true }
        return false
    }

    var body: some View {
        Card("Host keys", symbol: "key.horizontal") {
            if server.keys.isEmpty {
                Text("No key is stored for this server yet. ssh will show you its fingerprint the first time you connect.")
                    .foregroundStyle(.secondary)
            }
            ForEach(server.keys) { KeyRow(entry: $0) }
            if let files = otherKeyFiles {
                Text("Your ssh config also looks in \(files).").font(.caption).foregroundStyle(.secondary)
            }
            if let comparison { ComparisonResult(comparison: comparison) { confirmsRemoval = true }.onAppear { Task { reveal() } } }
            HStack {
                Button("Compare with Server") { compare() }
                    .disabled(isComparing || server.resolved == nil)
                    .help("Asks the server for its current key without logging in")
                if isComparing { ProgressView().controlSize(.small) }
                Spacer()
                if !plainKeys.isEmpty, !showsChangedKey { Button("Remove Stored Keys…", role: .destructive) { confirmsRemoval = true } }
            }
        }
        .confirmationDialog("Remove the stored keys for \(server.displayName)?", isPresented: $confirmsRemoval) {
            Button("Remove", role: .destructive) { remove() }
        } message: {
            Text("""
            The next connection will ask you to check the server's fingerprint again. \
            ssh-keygen keeps the previous file as known_hosts.old.\(server.origin == .knownHosts
                ? "\n\nThis server will also leave the list, because known_hosts is the only place it's recorded." : "")
            """)
        }
        // A result only makes sense for the keys it was compared with.
        .onChange(of: server.keys) { comparison = nil }
        .onChange(of: model.compareRequest, initial: true) {
            guard model.compareRequest?.id == server.id else { return }
            model.compareRequest = nil
            compare()
        }
    }

    private var otherKeyFiles: String? {
        guard !model.options.paths.isOverride, let files = server.resolved?.knownHostsFiles else { return nil }
        let others = files.filter { $0 != model.options.paths.knownHosts && $0 != model.options.paths.knownHosts + "2" }
        return others.isEmpty ? nil : others.map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: ", ")
    }

    private func compare() {
        isComparing = true
        comparison = nil
        Task {
            defer { isComparing = false }
            do {
                let offered = try await model.hostKeyTool.currentKey(of: server)
                comparison = .success(.compare(stored: server.keys, offered: offered))
            } catch {
                comparison = .failure(ResolveError(message: error.localizedDescription))
            }
        }
    }

    private func remove() {
        Task {
            do { try await model.hostKeyTool.removeKeys(of: server) } catch { model.errorMessage = error.localizedDescription }
            model.reload()
        }
    }
}

private struct KeyRow: View {
    let entry: KnownHostEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(HostKeyFingerprint.displayName(forKeyType: entry.keyType)).fontWeight(.medium)
                switch entry.marker {
                case .certAuthority: Tag("Certificate authority", colour: .blue)
                case .revoked: Tag("Revoked", colour: .red)
                case nil: EmptyView()
                }
                if entry.isHashed { Tag("Hashed", colour: .secondary) }
                Spacer()
                Text("line \(entry.line)").font(.caption).foregroundStyle(.tertiary)
            }
            Fingerprint(entry.fingerprint ?? "Unreadable key")
            if !entry.comment.isEmpty { Text(entry.comment).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

private struct Tag: View {
    let text: String, colour: Color
    init(_ text: String, colour: Color) { self.text = text; self.colour = colour }
    var body: some View {
        Text(text).font(.caption2.weight(.semibold)).foregroundStyle(colour)
            .padding(.horizontal, 6).padding(.vertical, 1).background(colour.opacity(0.14), in: .capsule)
    }
}

private struct Fingerprint: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.callout.monospaced()).textSelection(.enabled) }
}

private struct ComparisonResult: View {
    let comparison: Result<HostKeyComparison, ResolveError>
    let removeOldKeys: () -> Void

    var body: some View {
        switch comparison {
        case .success(.matches(let key)):
            note("The server's \(name(key)) key matches the stored one.", symbol: "checkmark.seal.fill", colour: .green)
        case .success(.changed(let old, let new)):
            warning("This server's key has changed", """
            Either the server was reinstalled or replaced, or something is intercepting the connection. \
            Don't connect until you've checked the new fingerprint on the server itself or with whoever runs it.
            """) {
                ForEach(old, id: \.self) { labelled("Stored \(name($0)) key", $0.fingerprint) }
                labelled("New \(name(new)) key", new.fingerprint)
                Button("Remove Stored Keys…", role: .destructive, action: removeOldKeys)
                    .help("Only do this once you're sure the new key is genuine")
            }
        case .success(.revoked(let key)):
            warning("This server is using a revoked key", "The key is marked @revoked in known_hosts. Don't connect.") {
                labelled("Revoked \(name(key)) key", key.fingerprint)
            }
        case .success(.differentType(let known, let new)):
            note("""
            The server offered an \(name(new)) key, but only \(known.map(name).joined(separator: " and ")) is stored, so they can't be compared. \
            Its fingerprint is \(new.fingerprint).
            """, symbol: "exclamationmark.triangle.fill", colour: .orange)
        case .success(.certificateAuthority(let new)):
            note("This server is trusted through a certificate authority. Its own key is \(new.fingerprint).", symbol: "checkmark.shield", colour: .blue)
        case .success(.unknownServer(let new)):
            note("Nothing is stored to compare with. The server's \(name(new)) key is \(new.fingerprint).", symbol: "info.circle", colour: .blue)
        case .failure(let error):
            note(error.message, symbol: "xmark.octagon", colour: .secondary)
        }
    }

    private func name(_ key: ServerKey) -> String { HostKeyFingerprint.displayName(forKeyType: key.type) }

    private func note(_ text: String, symbol: String, colour: Color) -> some View {
        Label { Text(text).textSelection(.enabled) } icon: { Image(systemName: symbol).foregroundStyle(colour) }
    }

    private func labelled(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Fingerprint(value)
        }
    }

    private func warning(_ title: String, _ text: String, @ViewBuilder details: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: "exclamationmark.octagon.fill").font(.headline).foregroundStyle(.red)
            Text(text).fixedSize(horizontal: false, vertical: true)
            details()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.red.opacity(0.1), in: .rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.red, lineWidth: 2) }
    }
}
