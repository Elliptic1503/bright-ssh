import AppKit
import SSHineCore
import SwiftUI

/// The panes of one tab. Each keeps its identity when the tab is split, so no terminal is ever rebuilt.
struct TerminalArea: View {
    @Environment(AppModel.self) private var model
    let tab: TerminalDeck.Tab

    var body: some View {
        GeometryReader { geometry in
            let layout = tab.tree.layout(in: CGRect(origin: .zero, size: geometry.size), spacing: 1)
            let ids = tab.tree.panes
            ZStack(alignment: .topLeading) {
                Color(nsColor: .separatorColor)
                ForEach(ids, id: \.self) { id in
                    if let pane = model.deck.panes[id], let frame = layout.panes[id] {
                        PaneView(pane: pane, isAlone: ids.count == 1, isFocused: tab.focused == id)
                            .frame(width: frame.width, height: frame.height)
                            .offset(x: frame.minX, y: frame.minY)
                    }
                }
                ForEach(layout.dividers) { DividerHandle(divider: $0) }
            }
        }
        .coordinateSpace(.named("panes"))
    }
}

/// Wider than it looks, so it's easy to grab.
private struct DividerHandle: View {
    @Environment(AppModel.self) private var model
    let divider: PaneTree.Divider

    var body: some View {
        let sideBySide = divider.axis == .sideBySide, frame = divider.frame
        Color.clear
            .contentShape(.rect)
            .frame(width: sideBySide ? 9 : frame.width, height: sideBySide ? frame.height : 9)
            .pointerStyle(sideBySide ? .columnResize : .rowResize)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("panes")).onChanged { drag in
                let fraction = sideBySide ? (drag.location.x - divider.area.minX) / divider.area.width
                    : (drag.location.y - divider.area.minY) / divider.area.height
                model.deck.setFraction(fraction, of: divider.id)
            })
            .offset(x: sideBySide ? frame.midX - 4.5 : frame.minX, y: sideBySide ? frame.minY : frame.midY - 4.5)
    }
}

struct PaneView: View {
    @Environment(AppModel.self) private var model
    let pane: TerminalPane
    let isAlone: Bool
    let isFocused: Bool

    var body: some View {
        let isBroadcasting = model.deck.broadcast.isOn
        VStack(spacing: 0) {
            if !isAlone || isBroadcasting { header }
            if pane.isWaiting {
                WaitingPane(name: pane.name, detail: pane.address, symbol: "terminal", action: "reconnect", offersAll: isFocused) {
                    model.deck.didFocus(pane.id)
                    pane.reconnect()
                }
            } else {
                if let stats = pane.stats { StatsStrip(stats: stats, pane: pane) }
                PaneHost(pane: pane, model: model).background(Color(nsColor: pane.view.nativeBackgroundColor))
                if pane.askedForClipboard { clipboardQuestion }
                if case .ended(let ending) = pane.phase { EndedBar(pane: pane, ending: ending) }
            }
        }
        .clipped()
        .overlay {
            if isBroadcasting, model.deck.broadcastRole(of: pane) == .receiving {
                Rectangle().strokeBorder(Color.broadcast, lineWidth: 3).allowsHitTesting(false)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            PhaseSymbol(phase: pane.phase)
            Text(pane.name).fontWeight(isFocused ? .semibold : .regular).lineLimit(1)
            Text(pane.address).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if model.deck.broadcast.isOn { BroadcastBadge(pane: pane).fixedSize() }
            Button("Close Pane", systemImage: "xmark") { model.deck.requestClose(.pane(pane.id)) }
                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).help("Close this pane (⌘W)")
        }
        .font(.caption)
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(isFocused ? AnyShapeStyle(.tint.opacity(0.18)) : AnyShapeStyle(.bar))
        .contentShape(.rect)
        .onTapGesture { model.deck.didFocus(pane.id); model.deck.focusTerminal() }
    }

    private var clipboardQuestion: some View {
        HStack {
            Label("\(pane.name) tried to copy text to your clipboard.", systemImage: "clipboard").lineLimit(2)
            Spacer()
            Button("Ignore") { pane.askedForClipboard = false }
            Button("Allow for All Servers") { model.setAllowsClipboard(true); pane.askedForClipboard = false }
        }
        .controlSize(.small).padding(8).background(.bar)
    }
}

/// Stands in for a reopened tab until it's wanted.
struct WaitingPane: View {
    @Environment(AppModel.self) private var model
    let name: String, detail: String, symbol: String, action: String
    /// Once per tab is enough.
    var offersAll = true
    let start: () -> Void

    var body: some View {
        let count = model.deck.waitingCount
        Button(action: start) {
            VStack(spacing: 8) {
                Image(systemName: symbol).font(.largeTitle).foregroundStyle(.secondary)
                Text(name).font(.title3.weight(.semibold))
                Text(detail).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Text("Click to \(action)").foregroundStyle(.tint).padding(.top, 4)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.5))
        .overlay(alignment: .bottom) {
            if offersAll, count > 1 { Button("Reconnect All \(count)") { model.deck.reconnectAll() }.controlSize(.small).padding(10) }
        }
    }
}

struct PhaseSymbol: View {
    let phase: TerminalPane.Phase

    var body: some View {
        switch phase {
        case .waiting:
            Image(systemName: "pause.circle").foregroundStyle(.secondary).accessibilityLabel("Waiting to reconnect")
        case .connecting:
            Image(systemName: "ellipsis.circle").foregroundStyle(.secondary).accessibilityLabel("Connecting")
        case .connected:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, .green).accessibilityLabel("Connected")
        case .ended(.finished):
            Image(systemName: "stop.circle").foregroundStyle(.secondary).accessibilityLabel("Ended")
        case .ended:
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.white, .orange).accessibilityLabel("Not connected")
        }
    }
}

/// Says why ssh stopped, under its own last words, and offers the likely way on.
private struct EndedBar: View {
    @Environment(AppModel.self) private var model
    let pane: TerminalPane
    let ending: PaneEnding
    @State private var username = ""
    @State private var keepsUsername = true

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                Text(message).fixedSize(horizontal: false, vertical: true)
                if case .loginRefused = ending {
                    HStack {
                        TextField("Username", text: $username, prompt: Text("Another username")).frame(width: 150).onSubmit(connectAs)
                        Toggle("Make it the default if it works", isOn: $keepsUsername)
                    }
                }
            }
            Spacer(minLength: 0)
            Button("Close") { model.deck.close(pane: pane.id) }
            switch ending {
            case .loginRefused:
                Button(username.isEmpty ? "Try Again" : "Connect", action: connectAs).buttonStyle(.borderedProminent)
            case .hostKeyChanged:
                Button("Compare Keys…") { model.compareKeys(ofServer: pane.serverID) }.buttonStyle(.borderedProminent)
            case .tooManyKeys:
                Button("Server Settings…") { model.editSettings(ofServer: pane.serverID) }.buttonStyle(.borderedProminent)
            default:
                Button("Reconnect") { pane.reconnect() }.buttonStyle(.borderedProminent)
            }
        }
        .controlSize(.small)
        .padding(10)
        .background(ending == .hostKeyChanged ? AnyShapeStyle(.red.opacity(0.18)) : AnyShapeStyle(.bar))
    }

    private var message: String {
        switch ending {
        case .finished: "The session has ended."
        case .loginRefused(let user):
            "\(pane.name) refused the login for “\(user)”. The username, key or password may be wrong. Servers don't say which."
        case .tooManyKeys: "\(pane.name) hung up because ssh offered too many keys. Choose one key for it in its settings."
        case .hostKeyChanged:
            "This server's key has changed, so ssh refused to connect. It may have been reinstalled, or something may be intercepting the connection."
        case .hostKeyNotAccepted: "The server's key wasn't accepted, so nothing was sent."
        case .failed(let reason): reason ?? "ssh couldn't connect."
        case .disconnected(let reason): "The connection was lost." + (reason.map { " \($0)" } ?? "")
        }
    }

    private func connectAs() {
        let name = username.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return pane.reconnect() }
        do { try InputCheck.user(name) } catch { model.errorMessage = error.localizedDescription; return }
        pane.reconnect(as: name, keepUsername: keepsUsername)
    }
}

/// Puts the pane's own terminal view on screen. The terminal outlives this wrapper.
private struct PaneHost: NSViewRepresentable {
    let pane: TerminalPane
    let model: AppModel

    func makeNSView(context: Context) -> PaneContainer { PaneContainer(pane: pane, deck: model.deck) }
    func updateNSView(_ view: PaneContainer, context: Context) {}
}

private final class PaneContainer: NSView {
    private let pane: TerminalPane
    private let deck: TerminalDeck
    private var observation: NSKeyValueObservation?

    init(pane: TerminalPane, deck: TerminalDeck) {
        self.pane = pane
        self.deck = deck
        super.init(frame: .zero)
        addSubview(pane.view)
    }

    required init?(coder: NSCoder) { fatalError("Not used") }

    override func layout() {
        super.layout()
        let area = bounds.insetBy(dx: 8, dy: 4)
        // While SwiftUI is still arranging things the size can be zero, which would rewrap the whole history.
        guard pane.view.superview === self, area.width > 40, area.height > 30 else { return }
        pane.view.frame = area
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observation = window?.observe(\.firstResponder) { [weak self] window, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let focused = window.firstResponder as? NSView, focused.isDescendant(of: self.pane.view) {
                    self.deck.keyboardMoved(to: self.pane.id)
                } else if self.deck.isFocused(self.pane.id) {
                    self.deck.keyboardMoved(to: nil)
                }
            }
        }
        if let window, pane.view.superview === self, deck.isFocused(pane.id), deck.takesKeyboard { window.makeFirstResponder(pane.view) }
    }
}

/// Tabs for the open terminals, with the server details as the first one.
struct TabBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let deck = model.deck
        HStack(spacing: 6) {
            Button("Overview", systemImage: "sun.max") { model.showOverview() }
                .labelStyle(.iconOnly).buttonStyle(TabButtonStyle(isSelected: deck.selected == nil)).help("Overview (⇧⌘H)")
            ScrollViewReader { scroller in
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(Array(deck.tabs.enumerated()), id: \.element.id) { TabItem(tab: $1, number: $0 + 1).id($1.id) }
                    }
                }
                .scrollIndicators(.never)
                .onChange(of: deck.selected) { if let id = deck.selected { scroller.scrollTo(id) } }
            }
            Group {
                Button("Split Right", systemImage: "rectangle.split.2x1") { deck.split(.sideBySide) }.help("Split side by side (⌘D)")
                Button("Split Down", systemImage: "rectangle.split.1x2") { deck.split(.stacked) }.help("Split one above the other (⇧⌘D)")
                Button("Live Stats", systemImage: deck.pane?.stats == nil ? "gauge.with.dots.needle.bottom.50percent" : "gauge.with.dots.needle.bottom.50percent.badge.minus") {
                    deck.pane?.toggleStats()
                }
                .help("Live numbers above this terminal (⇧⌘B)")
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(deck.pane == nil)
            Button("Broadcast", systemImage: broadcastSymbol) { deck.toggleBroadcast() }
                .foregroundStyle(deck.broadcast.isOn ? AnyShapeStyle(Color.broadcast) : AnyShapeStyle(.primary))
                .help(deck.broadcast.isOn ? "Stop broadcasting (⇧⌘I)" : "Type into all terminals at once (⇧⌘I)")
                .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(deck.panes.isEmpty)
            Button("Snippets", systemImage: "text.badge.plus") { model.showsSnippets = true }
                .help("Saved commands (⇧⌘S)").labelStyle(.iconOnly).buttonStyle(.borderless)
                .popover(isPresented: Binding(get: { model.showsSnippets }, set: { model.showsSnippets = $0 }), arrowEdge: .bottom) {
                    SnippetsPanel().environment(model)
                }
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}

private struct TabItem: View {
    @Environment(AppModel.self) private var model
    let tab: TerminalDeck.Tab
    let number: Int
    @State private var isHovering = false

    var body: some View {
        let deck = model.deck, panes = deck.panes(of: tab), pane = deck.panes[tab.focused] ?? panes.first
        if tab.serverID ?? pane?.serverID != nil {
            let isSelected = deck.selected == tab.id
            HStack(spacing: 2) {
                Button { deck.show(tab.id) } label: {
                    HStack(spacing: 6) {
                        if let name = tab.name {
                            Image(systemName: tab.kind.symbol).accessibilityLabel(tab.kind.title).foregroundStyle(tab.isWaiting ? .secondary : .primary)
                            Text(name).lineLimit(1)
                            if tab.browser?.isBusy == true { Image(systemName: "arrow.up.arrow.down").font(.caption).foregroundStyle(.tint).accessibilityLabel("Copying") }
                        } else if let pane {
                            PhaseSymbol(phase: pane.phase)
                            Text(pane.name).lineLimit(1)
                        }
                        if panes.count > 1 { Text("\(panes.count)").font(.caption).foregroundStyle(.secondary).accessibilityLabel("\(panes.count) panes") }
                        if deck.broadcast.isOn, panes.contains(where: { deck.broadcastRole(of: $0) == .receiving }) {
                            Image(systemName: broadcastSymbol).foregroundStyle(Color.broadcast).accessibilityLabel("Receiving the broadcast")
                        }
                    }
                }
                .buttonStyle(TabButtonStyle(isSelected: isSelected))
                .overlay(alignment: .trailing) {
                    if isHovering {
                        Button("Close Tab", systemImage: "xmark") { deck.requestClose(.tab(tab.id)) }
                            .labelStyle(.iconOnly).font(.caption2.bold()).buttonStyle(.plain)
                            .padding(4).background(.regularMaterial, in: .circle).padding(.trailing, 4)
                            .help("Close this tab (⇧⌘W)")
                    }
                }
            }
            .onHover { isHovering = $0 }
            .help((pane.map { "\($0.address)\($0.title.isEmpty ? "" : "\n\($0.title)")" } ?? tab.kind.title) + (number < 10 ? "\n⌘\(number)" : ""))
            .contextMenu {
                Button("Close Tab") { deck.requestClose(.tab(tab.id)) }
            }
        }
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

private struct TabButtonStyle: ButtonStyle {
    let isSelected: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 10).frame(height: 26)
            .background(isSelected ? AnyShapeStyle(.tint.opacity(0.22)) : AnyShapeStyle(.quaternary.opacity(configuration.isPressed ? 1 : 0.5)), in: .capsule)
            .contentShape(.capsule)
    }
}
