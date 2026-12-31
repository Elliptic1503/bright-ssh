import SSHineCore
import SwiftUI

let broadcastSymbol = "antenna.radiowaves.left.and.right"

private func terminals(_ count: Int) -> String { "\(count) terminal\(count == 1 ? "" : "s")" }

/// Such as "4 terminals on 3 servers".
func reach(of panes: [TerminalPane]) -> String {
    let servers = Set(panes.map(\.serverID)).count
    return terminals(panes.count) + (panes.count > 1 ? " on \(servers) server\(servers == 1 ? "" : "s")" : "")
}

/// Stays above whatever is shown for as long as broadcast is on. Before that, it asks who should receive.
struct BroadcastBar: View {
    @Environment(AppModel.self) private var model
    @FocusState private var hasFocus: Bool
    @State private var index = 0

    var body: some View {
        let deck = model.deck, candidates = deck.candidates, isChoosing = deck.choice != nil
        let count = candidates.count { deck.isIncluded($0.pane) }
        HStack(alignment: .firstTextBaseline, spacing: Space.m) {
            Image(systemName: broadcastSymbol).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Space.xs) {
                Flow(spacing: Space.m, lineSpacing: Space.xs) {
                    Text(title(count, isChoosing)).fontWeight(.semibold)
                    ForEach(Array(candidates.enumerated()), id: \.element.pane.id) { place, candidate in
                        BroadcastCheckbox(pane: candidate.pane, label: candidate.label, isCurrent: isChoosing && hasFocus && place == index)
                    }
                }
                if let note = note(count, isChoosing) { Text(note).font(.callout) }
            }
            .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
            if isChoosing {
                Button("Cancel") { deck.stopBroadcast() }.help("Cancel (esc)")
                Button("Start") { deck.startBroadcast() }.buttonStyle(.borderedProminent).tint(.broadcastBar).disabled(count == 0).help("Start broadcasting (↩)")
            } else { Button("Stop") { deck.stopBroadcast() }.help("Stop broadcasting (⇧⌘I)") }
        }
        .foregroundStyle(isChoosing ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
        .padding(.horizontal, Space.m).padding(.vertical, 7)
        .background(isChoosing ? AnyShapeStyle(Color.broadcast.opacity(0.16)) : AnyShapeStyle(Color.broadcastBar), ignoresSafeAreaEdges: [])
        .transformEnvironment(\.colorScheme) { if !isChoosing { $0 = .dark } }
        .focusable(isChoosing).focusEffectDisabled().focused($hasFocus)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .space, .return, .escape]) { press in
            guard isChoosing else { return .ignored }
            switch press.key {
            case .leftArrow: index = max(0, index - 1)
            case .rightArrow: index = min(candidates.count - 1, index + 1)
            case .space: if candidates.indices.contains(index) { deck.toggleIncluded(candidates[index].pane) }
            case .return: deck.startBroadcast()
            default: deck.stopBroadcast()
            }
            return .handled
        }
        .onChange(of: isChoosing, initial: true) { if isChoosing { hasFocus = true; index = 0 } }
        .onChange(of: hasFocus) { if hasFocus { EarlyKeys.release() } }
        .accessibilityElement(children: .contain).accessibilityLabel(title(count, isChoosing))
    }

    private func title(_ count: Int, _ isChoosing: Bool) -> String {
        if isChoosing { return "Type into" }
        return count == 0 ? "Broadcast is on, but nothing receives" : count == 1 ? "Typing goes to 1 terminal" : "Typing goes to \(count) terminals"
    }

    private func note(_ count: Int, _ isChoosing: Bool) -> String? {
        let deck = model.deck
        if isChoosing { return count == 0 ? "Tick at least one terminal that's logged in." : nil }
        guard let pane = deck.pane, deck.broadcastRole(of: pane) != .receiving else { return nil }
        return "The terminal with the keyboard isn't included, so what you type stays there."
    }
}

private struct BroadcastCheckbox: View {
    @Environment(AppModel.self) private var model
    let pane: TerminalPane, label: String, isCurrent: Bool

    var body: some View {
        let isIncluded = model.deck.isIncluded(pane)
        Button { model.deck.toggleIncluded(pane) } label: {
            HStack(spacing: Space.xs) {
                Image(systemName: isIncluded ? "checkmark.square.fill" : "square")
                Text(label).lineLimit(1).truncationMode(.middle).frame(maxWidth: 200).fixedSize()
                if !pane.isConnected { Text("not logged in") }
            }
            .padding(.horizontal, 5).padding(.vertical, 1)
            .overlay { if isCurrent { RoundedRectangle(cornerRadius: Radius.small).strokeBorder(.tint, lineWidth: 2) } }
            .contentShape(.rect)
        }
        .buttonStyle(.plain).disabled(!pane.isConnected).focusable(false)
        .help("\(pane.address)")
        .accessibilityLabel(label).accessibilityValue(isIncluded ? "Included" : pane.isConnected ? "Not included" : "Not logged in")
        .accessibilityAddTraits(.isToggle)
    }
}

/// Lays things out in lines, as text does.
private struct Flow: Layout {
    let spacing: CGFloat, lineSpacing: CGFloat

    private func places(_ width: CGFloat, _ subviews: Subviews) -> (places: [CGPoint], size: CGSize) {
        var places: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, height: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += height + lineSpacing; height = 0 }
            places.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            height = max(height, size.height)
            widest = max(widest, x - spacing)
        }
        return (places, CGSize(width: min(widest, width), height: y + height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { places(proposal.width ?? .infinity, subviews).size }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, place) in zip(subviews, places(bounds.width, subviews).places) {
            subview.place(at: CGPoint(x: bounds.minX + place.x, y: bounds.minY + place.y), proposal: .unspecified)
        }
    }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? {
        guard guide == .firstTextBaseline, let first = subviews.first else { return nil }
        return bounds.minY + first.dimensions(in: .unspecified)[.firstTextBaseline]
    }
}

/// Says in words whether a pane receives, and lets it be left out.
struct BroadcastBadge: View {
    @Environment(AppModel.self) private var model
    let pane: TerminalPane, role: Broadcast.Role

    var body: some View {
        switch role {
        case .receiving:
            Button { model.deck.setLeftOut(true, pane) } label: { Label("Receiving", systemImage: broadcastSymbol).foregroundStyle(Color.broadcast).fontWeight(.medium) }
                .buttonStyle(.plain).help("Leave this terminal out (⌥⌘I)")
        case .leftOut:
            Button { model.deck.setLeftOut(false, pane) } label: { Text("Left out").foregroundStyle(.secondary) }
                .buttonStyle(.plain).help("Include this terminal (⌥⌘I)")
        case .notLoggedIn: Text("Not logged in").foregroundStyle(.secondary)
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
                    .buttonStyle(.borderedProminent).tint(.broadcastBar)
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
