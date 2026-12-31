import SSHineCore
import SwiftUI

struct HostKeysCard: View {
    @Environment(AppModel.self) private var model
    let server: Server
    @State private var confirmsRemoval = false

    private var plainKeys: [KnownHostEntry] { server.keys.filter { $0.marker == nil } }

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
            HStack {
                Button("Compare with Server…") { model.compareRequest = server }.disabled(server.resolved == nil)
                    .help("Asks the server for its current key without logging in")
                Spacer()
                if !plainKeys.isEmpty { Button("Remove Stored Keys…", role: .destructive) { confirmsRemoval = true } }
            }
        }
        .removesHostKeys(of: server, isPresented: $confirmsRemoval)
    }

    private var otherKeyFiles: String? {
        guard !model.options.paths.isOverride, let files = server.resolved?.knownHostsFiles else { return nil }
        let others = files.filter { $0 != model.options.paths.knownHosts && $0 != model.options.paths.knownHosts + "2" }
        return others.isEmpty ? nil : others.map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: ", ")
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
