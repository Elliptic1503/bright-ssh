import AppKit
import SSHineCore
import SwiftUI

/// One tab: its panes, and the live numbers next to them if they're wanted.
struct TerminalArea: View {
    @Environment(AppModel.self) private var model
    let tab: TerminalDeck.Tab
    /// While the edge is being dragged.
    @State private var dragged: Double?

    /// About 55 columns. If the numbers don't leave that much, they go below the terminal.
    private static let least: CGFloat = 440
    static let widths: ClosedRange<Double> = 280...560

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size, pane = tab.showsNumbers ? model.deck.panes[tab.focused].flatMap { $0.isWaiting ? nil : $0 } : nil
            let width = dragged ?? model.state.numbersWidth, isBeside = size.width - width >= Self.least, height = min(236, size.height * 0.48)
            let room = pane == nil ? size : isBeside ? CGSize(width: size.width - width - 1, height: size.height) : CGSize(width: size.width, height: size.height - height - 1)
            // The frames are worked out here, so that no terminal is rebuilt when the numbers come, go or move.
            ZStack(alignment: .topLeading) {
                Color(nsColor: .separatorColor)
                Panes(tab: tab).frame(width: max(0, room.width), height: max(0, room.height))
                if let pane {
                    NumbersPanel(pane: pane, isWide: !isBeside)
                        .frame(width: isBeside ? width : size.width, height: isBeside ? size.height : height)
                        .offset(x: isBeside ? room.width + 1 : 0, y: isBeside ? 0 : room.height + 1)
                    if isBeside { edge.offset(x: room.width - 4) }
                }
            }
            .coordinateSpace(.named("tab"))
            .environment(\.tabWidth, size.width)
        }
    }

    private var edge: some View {
        ResizeEdge { width in dragged = min(Self.widths.upperBound, max(Self.widths.lowerBound, width)) } ended: {
            if let dragged { model.setNumbersWidth(dragged) }
            dragged = nil
        }
    }
}

private struct ResizeEdge: View {
    @Environment(\.tabWidth) private var tabWidth
    let changed: (Double) -> Void, ended: () -> Void

    var body: some View {
        Color.clear.contentShape(.rect).frame(width: 9).frame(maxHeight: .infinity)
            .pointerStyle(.columnResize)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("tab")).onChanged { changed(tabWidth - $0.location.x) }.onEnded { _ in ended() })
            .accessibilityHidden(true)
    }
}

extension EnvironmentValues {
    @Entry fileprivate var tabWidth: CGFloat = 0
}

/// The panes of one tab. Each keeps its identity when the tab is split, so no terminal is ever rebuilt.
private struct Panes: View {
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
                        PaneView(pane: pane, isFocused: tab.focused == id)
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
    let isFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(pane: pane, isFocused: isFocused)
            if pane.isWaiting {
                WaitingPage(name: pane.name, detail: pane.address, isFocused: isFocused) {
                    model.deck.didFocus(pane.id)
                    pane.reconnect()
                }
            } else {
                PaneHost(pane: pane, model: model).background(Color.terminal).overlay { cover }
                if pane.askedForClipboard { clipboardQuestion }
                if case .ended(let ending) = pane.phase, !pane.hasFailedPage { EndedBar(pane: pane, ending: ending) }
            }
        }
        .clipped()
    }

    @ViewBuilder private var cover: some View {
        if pane.phase == .connecting, !pane.hasOutput { ConnectingPage(pane: pane) }
        if case .ended(let ending) = pane.phase, pane.hasFailedPage { FailedPage(pane: pane, ending: ending) }
    }

    private var clipboardQuestion: some View {
        HStack {
            Text("\(pane.name) tried to put text on your clipboard.").lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            Button("Ignore") { pane.askedForClipboard = false }
            Button("Allow for All Servers") { model.setAllowsClipboard(true); pane.askedForClipboard = false }
        }
        .padding(.horizontal, Space.m).padding(.vertical, Space.gap).background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

/// Whose terminal this is, always. The line on top says where the keyboard is.
private struct PaneHeader: View {
    @Environment(AppModel.self) private var model
    let pane: TerminalPane
    let isFocused: Bool
    @State private var isHovering = false

    var body: some View {
        let deck = model.deck, role = deck.broadcast.isOn ? deck.broadcastRole(of: pane) : nil
        HStack(spacing: Space.gap) {
            Text(pane.name).fontWeight(.semibold).foregroundStyle(isFocused ? Color.primary : .quietText).lineLimit(1).truncationMode(.middle).layoutPriority(1)
            Text(pane.user).foregroundStyle(.quiet).lineLimit(1)
            Spacer(minLength: 0)
            if let role { BroadcastBadge(pane: pane, role: role).fixedSize() } else if let note { Text(note).foregroundStyle(.quiet).fixedSize() }
            Button("Close Pane", systemImage: "xmark") { deck.requestClose(.pane(pane.id)) }
                .labelStyle(.iconOnly).font(.caption.weight(.semibold)).buttonStyle(.plain).foregroundStyle(.quiet)
                .frame(width: 16, height: Height.paneHeader).contentShape(.rect).help("Close this pane (⌘W)")
                .opacity(isHovering ? 1 : 0)
        }
        .font(.callout)
        .padding(.leading, Space.s).padding(.trailing, Space.gap)
        .frame(height: Height.paneHeader)
        .background {
            Color(nsColor: .windowBackgroundColor)
            if role == .receiving { Color.broadcast.opacity(0.16) }
        }
        .overlay(alignment: .top) { line(role).frame(height: 2) }
        .contentShape(.rect)
        .onHover { isHovering = $0 }
        .onTapGesture { deck.didFocus(pane.id); deck.focusTerminal() }
        .contextMenu {
            if pane.canReconnect { Button("Reconnect") { pane.reconnect() } }
            Button("Split Right") { deck.didFocus(pane.id); deck.split(.sideBySide) }
            Button("Split Down") { deck.didFocus(pane.id); deck.split(.stacked) }
            Divider()
            Button("Close Pane") { deck.requestClose(.pane(pane.id)) }
        }
        .help(pane.title.isEmpty ? pane.address : "\(pane.address)\n\(pane.title)")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(pane.name), \(pane.user)")
    }

    private var note: String? {
        switch pane.phase {
        case .connecting: "Connecting…"
        case .waiting, .ended: "Not connected"
        case .connected: nil
        }
    }

    @ViewBuilder private func line(_ role: Broadcast.Role?) -> some View {
        if role == .receiving { Color.broadcast } else if isFocused, !isAlone { model.deck.hasKeyboard ? AnyView(Rectangle().fill(.tint)) : AnyView(Rectangle().fill(.tertiary)) }
    }

    private var isAlone: Bool { model.deck.tab?.tree.panes.count == 1 && model.deck.hasKeyboard }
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
