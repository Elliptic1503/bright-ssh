import BrightCore
import SwiftUI

struct ServerDetailView: View {
    @Environment(AppModel.self) private var model
    let server: Server

    var body: some View {
        let status = model.status(of: server)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header(status)
                Card("Connection", symbol: "point.3.connected.trianglepath.dotted") { connection }
                HostKeysCard(server: server)
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(alignment: .top) {
            LinearGradient(colors: [status.state.colour.opacity(0.16), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 220).ignoresSafeArea()
        }
        .navigationTitle(server.displayName)
    }

    private func header(_ status: ServerStatus) -> some View {
        HStack(alignment: .top, spacing: 16) {
            StatusBadge(status: status, size: 40)
            VStack(alignment: .leading, spacing: 4) {
                Text(server.displayName).font(.largeTitle.bold()).textSelection(.enabled)
                Text(status.explanation).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if model.isChecking(server) { Text("Checking now…").font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            Button("Connect", systemImage: "terminal") { model.connect(to: server) }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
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
                row("Source", source)
            }
        } else {
            Text(server.problem ?? "Reading the ssh settings…").foregroundStyle(.secondary)
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value).textSelection(.enabled)
        }
    }

    private var source: String {
        switch server.origin {
        case .config(let file, let line): "\((file as NSString).abbreviatingWithTildeInPath), line \(line)"
        case .knownHosts: "known_hosts"
        case .added: "Added with Quick Connect"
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
