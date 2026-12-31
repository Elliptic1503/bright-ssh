import SSHineCore
import SwiftUI

extension Color {
    /// Only broadcast uses this colour. Orange and red already mean that something needs attention.
    static let broadcast = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(srgbRed: 0.95, green: 0.33, blue: 0.56, alpha: 1)
            : NSColor(srgbRed: 0.76, green: 0.09, blue: 0.36, alpha: 1)
    })
    /// Dark enough for white text in both appearances.
    static let broadcastBanner = Color(.sRGB, red: 0.76, green: 0.09, blue: 0.36)
}

let broadcastSymbol = "antenna.radiowaves.left.and.right"

private func terminals(_ count: Int) -> String { "\(count) terminal\(count == 1 ? "" : "s")" }

/// Such as "4 terminals on 3 servers".
func reach(of panes: [TerminalPane]) -> String {
    let servers = Set(panes.map(\.serverID)).count
    return terminals(panes.count) + (panes.count > 1 ? " on \(servers) server\(servers == 1 ? "" : "s")" : "")
}

/// Stays above whatever is shown for as long as broadcast is on.
struct BroadcastBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let deck = model.deck, receivers = deck.receivers, others = deck.nonReceivers
        HStack(spacing: 10) {
            Image(systemName: broadcastSymbol).font(.title3)
            VStack(alignment: .leading, spacing: 1) {
                Text(title(receivers)).fontWeight(.semibold)
                if let note = note(receivers) { Text(note).font(.callout) }
            }
            Spacer(minLength: 0)
            if !others.isEmpty {
                Text("\(others.count) not included").font(.callout)
                    .help(others.map { "\($0.name): \($0.isConnected ? "left out" : "not logged in")" }.joined(separator: "\n"))
            }
            Button("Turn Off") { deck.toggleBroadcast() }.help("Stop broadcasting (⇧⌘I)")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Color.broadcastBanner)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .combine)
    }

    private func title(_ receivers: [TerminalPane]) -> String {
        guard !receivers.isEmpty else { return "Broadcast is on, but no terminal can receive" }
        return "Typing goes to \(reach(of: receivers))"
    }

    private func note(_ receivers: [TerminalPane]) -> String? {
        guard let pane = model.deck.pane, !receivers.contains(where: { $0.id == pane.id }) else { return nil }
        return pane.isConnected ? "This terminal is left out, so what you type here stays here."
            : "This terminal isn't logged in, so what you type here stays here."
    }
}

/// Says in words whether a pane receives, and lets it be left out.
struct BroadcastBadge: View {
    @Environment(AppModel.self) private var model
    let pane: TerminalPane

    var body: some View {
        switch model.deck.broadcastRole(of: pane) {
        case .receiving:
            Button { model.deck.setLeftOut(true, pane) } label: {
                Label("Receiving", systemImage: broadcastSymbol).foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 1).background(Color.broadcastBanner, in: .capsule)
            }
            .buttonStyle(.plain).help("Click to leave this terminal out (⌥⌘I)")
        case .leftOut:
            Button { model.deck.setLeftOut(false, pane) } label: {
                Label("Left Out", systemImage: "nosign").padding(.horizontal, 7).padding(.vertical, 1)
                    .overlay { Capsule().strokeBorder(.secondary) }.contentShape(.capsule)
            }
            .buttonStyle(.plain).help("Click to include this terminal (⌥⌘I)")
        case .notLoggedIn:
            Text("Not logged in").foregroundStyle(.secondary).help("Terminals join the broadcast once they've logged in.")
        }
    }
}

/// Shows what is about to be sent, and to whom.
struct SendSheet: View {
    @Environment(AppModel.self) private var model
    let request: TerminalDeck.SendRequest

    var body: some View {
        let targets = model.deck.targets(of: request), others = model.deck.nonReceivers
        VStack(alignment: .leading, spacing: 14) {
            Text(title(targets.count)).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(request.text).font(.body.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            .frame(maxHeight: 150).fixedSize(horizontal: false, vertical: true)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
            if request.snippet == nil {
                Text("Each line can run as a command as soon as it's pasted.").foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(servers(targets), id: \.pane.id) { entry in
                        HStack(spacing: 8) {
                            Image(systemName: broadcastSymbol).foregroundStyle(Color.broadcast)
                            Text(entry.pane.name).fontWeight(.medium)
                            Text(entry.pane.address).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                            if entry.count > 1 { Text(terminals(entry.count)).foregroundStyle(.secondary) }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 200).fixedSize(horizontal: false, vertical: true)
            if !others.isEmpty {
                Text("Not included: " + summary(of: others))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.deck.sendRequest = nil; model.deck.focusTerminal() }.keyboardShortcut(.cancelAction)
                // Not plain Return: many people press it straight after pasting, without looking.
                Button("\(verb) in \(terminals(targets.count).capitalized)") { model.deck.sendRequest = nil; model.deck.perform(request) }
                    .buttonStyle(.borderedProminent).tint(.broadcastBanner)
                    .keyboardShortcut(.return, modifiers: .command).disabled(targets.isEmpty).help("⌘↩")
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    /// Such as "aurora (left out) and staging (2 not logged in)".
    private func summary(of panes: [TerminalPane]) -> String {
        var entries: [(name: String, reason: String, count: Int)] = []
        for pane in panes {
            let reason = pane.isConnected ? "left out" : "not logged in"
            if let index = entries.firstIndex(where: { $0.name == pane.name && $0.reason == reason }) { entries[index].count += 1 } else { entries.append((pane.name, reason, 1)) }
        }
        return entries.map { "\($0.name) (\($0.count > 1 ? "\($0.count) " : "")\($0.reason))" }.formatted(.list(type: .and))
    }

    private var verb: String { request.snippet == nil ? "Paste" : request.thenReturn ? "Run" : "Insert" }

    private func title(_ count: Int) -> String {
        let place = count == 0 ? "no terminal" : terminals(count)
        if let snippet = request.snippet { return "\(verb) “\(snippet)” in \(place)?" }
        let lines = request.text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline).count
        return "Paste \(lines) line\(lines == 1 ? "" : "s") into \(place)?"
    }

    /// One row for each login, however many terminals it has.
    private func servers(_ targets: [TerminalPane]) -> [(pane: TerminalPane, count: Int)] {
        targets.reduce(into: []) { rows, pane in
            if let index = rows.firstIndex(where: { $0.pane.name == pane.name && $0.pane.address == pane.address }) { rows[index].count += 1 } else { rows.append((pane, 1)) }
        }
    }
}
