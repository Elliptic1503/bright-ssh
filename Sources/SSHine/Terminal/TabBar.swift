import SSHineCore
import SwiftUI

/// A thin strip of equally wide tabs. A single tab doesn't need one.
struct TabBar: View {
    @Environment(AppModel.self) private var model
    @State private var width: CGFloat = 0

    var body: some View {
        let deck = model.deck, count = CGFloat(max(1, deck.tabs.count))
        HStack(spacing: Space.xs) {
            ScrollViewReader { scroller in
                ScrollView(.horizontal) {
                    HStack(spacing: 2) {
                        ForEach(Array(deck.tabs.enumerated()), id: \.element.id) { index, tab in
                            TabItem(tab: tab, number: index + 1)
                                .frame(width: max(120, (width + 2) / count - 2))
                                .id(tab.id)
                        }
                    }
                }
                .scrollIndicators(.never)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                .onChange(of: deck.selected, initial: true) { if let id = deck.selected { scroller.scrollTo(id) } }
            }
            Button("Open", systemImage: "plus") { model.showOpener() }
                .labelStyle(.iconOnly).buttonStyle(QuietButtonStyle()).foregroundStyle(.secondary).help("Open a server in another tab (⌘O)")
        }
        .padding(.horizontal, 6)
        .frame(height: Height.tabs)
        .accessibilityElement(children: .contain).accessibilityLabel("Tabs")
    }
}

private struct TabItem: View {
    @Environment(AppModel.self) private var model
    let tab: TerminalDeck.Tab
    let number: Int
    @State private var isHovering = false

    var body: some View {
        let deck = model.deck, isSelected = deck.selected == tab.id
        Button { deck.show(tab.id) } label: {
            HStack(spacing: 5) {
                symbol
                Text(deck.title(of: tab)).lineLimit(1).truncationMode(.middle)
            }
            .font(.callout)
            .foregroundStyle(isSelected ? .primary : .secondary)
            .padding(.horizontal, 22)
            .frame(maxWidth: .infinity).frame(height: Height.tab)
            .background(isSelected ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.quaternary.opacity(isHovering ? 0.5 : 0)), in: .rect(cornerRadius: Radius.small + 1))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .overlay(alignment: .leading) {
            Button("Close Tab", systemImage: "xmark") { deck.requestClose(.tab(tab.id)) }
                .labelStyle(.iconOnly).font(.caption.weight(.semibold)).buttonStyle(.plain).foregroundStyle(.secondary)
                .frame(width: 22, height: Height.tab).contentShape(.rect).help("Close this tab (⇧⌘W)")
                .opacity(isHovering ? 1 : 0)
        }
        .onHover { isHovering = $0 }
        .help(help)
        .contextMenu {
            Button("Close Tab") { deck.requestClose(.tab(tab.id)) }
            Button("Close Other Tabs") { deck.closeOthers(than: tab.id) }.disabled(deck.tabs.count < 2)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Close Tab") { deck.requestClose(.tab(tab.id)) }
    }

    /// Nothing at all for terminals that just work.
    @ViewBuilder private var symbol: some View {
        let deck = model.deck, panes = deck.panes(of: tab)
        if deck.broadcast.isOn, panes.contains(where: { deck.broadcastRole(of: $0) == .receiving }) {
            Image(systemName: broadcastSymbol).foregroundStyle(Color.broadcast).accessibilityLabel("Receiving")
        } else if tab.browser?.isBusy == true {
            Image(systemName: "arrow.up.arrow.down").accessibilityLabel("Copying")
        } else if tab.kind != .terminals {
            Image(systemName: tab.kind.symbol).accessibilityHidden(true)
        } else if panes.contains(where: \.hasFailed) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.warning).accessibilityLabel("Not connected")
        } else if panes.contains(where: \.isWaiting) {
            Image(systemName: "pause.circle").accessibilityLabel("Waiting to reconnect")
        }
    }

    private var help: String {
        let pane = model.deck.panes[tab.focused]
        return ([pane?.address ?? tab.kind.title, pane?.title ?? "", number < 10 ? "⌘\(number)" : ""]).filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

extension SavedSession.Tab.Kind {
    var title: String {
        switch self {
        case .terminals: "Terminal"
        case .dashboard: "Dashboard"
        case .files: "Files"
        }
    }
    var symbol: String {
        switch self {
        case .terminals: "terminal"
        case .dashboard: "gauge.with.dots.needle.bottom.50percent"
        case .files: "folder"
        }
    }
}
