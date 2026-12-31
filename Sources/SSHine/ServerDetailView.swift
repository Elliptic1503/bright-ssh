import SSHineCore
import SwiftUI

struct ServerDetailView: View {
    @Environment(AppModel.self) private var model
    let server: Server
    @State private var position = ScrollPosition()

    var body: some View {
        let status = model.status(of: server)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header(status)
                Card("Connection", symbol: "point.3.connected.trianglepath.dotted") { connection }
                if let resolved = server.resolved {
                    keyCard
                    passwordCard(PasswordAccount(resolved))
                }
                LoginCheckCard(server: server)
                // It's the last card, so what it found would otherwise be out of sight.
                HostKeysCard(server: server) { withAnimation { position.scrollTo(edge: .bottom) } }
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollPosition($position)
    }

    private func header(_ status: ServerStatus) -> some View {
        HStack(alignment: .top, spacing: 16) {
            MarkView(mark: model.mark(of: server), size: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(server.displayName).font(.largeTitle.bold()).textSelection(.enabled)
                Text(status.summary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if model.isChecking(server) { Text("Checking now…").font(.caption).foregroundStyle(.secondary) }
                Button("Settings…") { model.settingsRequest = server }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private var connection: some View {
        if let resolved = server.resolved {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 8) {
                row("Host", resolved.hostname)
                row("Port", String(resolved.port))
                row("Username", resolved.user)
                if let route = resolved.indirectRoute { row("Route", "Through \(route)") }
                // The host and port are already shown above.
                let names = server.otherNames.map(Server.displayName).filter { ![resolved.hostname, resolved.endpoint.description].contains($0) }
                if !names.isEmpty { row("Also known as", names.joined(separator: ", ")) }
                if let set = server.settings.map(Self.summary), !set.isEmpty { row("Set here", set) }
                row("Source", source)
                if let exchange = model.keyExchange(of: server) {
                    GridRow {
                        Text("Key exchange").foregroundStyle(.secondary)
                        KeyExchangeLabel(exchange: exchange)
                    }
                }
            }
        } else {
            Text(server.problem ?? "Reading the ssh settings…").foregroundStyle(.secondary)
        }
    }

    private var keyCard: some View {
        Card("Key", symbol: "key") {
            HStack(alignment: .firstTextBaseline) {
                Text(server.settings?.identityFile.map { "Logs in with \($0)." } ?? "Log in without a password. SSHine can make a key, put it on this server and check that it works.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Set Up a Key…") { model.keyRequest = server }
            }
        }
    }

    private func passwordCard(_ account: PasswordAccount) -> some View {
        Card("Password", symbol: "lock") {
            let isSaved = model.hasPassword(for: account)
            HStack(alignment: .firstTextBaseline) {
                Text(isSaved ? "A password for \(account.description) is saved in your Keychain. Your keys are still tried first."
                    : "None saved for \(account.description). If your keys don't work, ssh asks in the terminal.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if isSaved { Button("Remove", role: .destructive) { model.removePassword(for: account) } }
                Button(isSaved ? "Change…" : "Save Password…") { model.passwordRequest = account }
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value).textSelection(.enabled)
        }
    }

    /// Which values come from the app rather than from the rest of the ssh config.
    private static func summary(_ settings: ServerSettings) -> String {
        [settings.user.map { _ in "username" }, settings.port.map { _ in "port" }, settings.identityFile.map { "key \($0)" }, settings.useKeychain.map { _ in "Keychain" },
         settings.proxyJump.map { _ in "jump host" }, settings.forwardAgent.map { _ in "agent forwarding" },
         settings.compression.map { _ in "compression" }, settings.keepAlive.map { _ in "keep-alive" }]
            .compactMap { $0 }.joined(separator: ", ")
    }

    private var source: String {
        switch server.origin {
        case .config(_, 0): "Named in SSHine"
        case .config(let file, let line): "\((file as NSString).abbreviatingWithTildeInPath), line \(line)"
        case .knownHosts: "known_hosts"
        case .added: "Added with Quick Connect"
        }
    }
}

/// How the last login agreed on its secret, and what that means.
struct KeyExchangeLabel: View {
    let exchange: KeyExchange

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            switch exchange.isPostQuantum {
            case true?: Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
            case false?: Image(systemName: KeyExchange.classicalSymbol).foregroundStyle(.orange)
            case nil: EmptyView()
            }
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var text: String {
        switch exchange.isPostQuantum {
        case true?: "Post-quantum, with \(exchange.name)"
        case false?: """
            Not post-quantum yet, with \(exchange.name). A quantum computer may one day read what someone records today. \
            OpenSSH 9.0 or later on the server usually fixes this.
            """
        case nil: exchange.name
        }
    }
}

struct Card<Content: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder let content: Content

    init(_ title: String, symbol: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: symbol).font(.headline)
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: .rect(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.separator.opacity(0.6)) }
    }
}
