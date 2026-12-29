import AppKit
import SSHineCore
import SwiftUI

@main
struct SSHineApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("SSHine", id: "main") {
            MainView()
                .environment(model)
                .frame(minWidth: 720, minHeight: 440)
                .onAppear { delegate.model = model }
        }
        .defaultSize(width: 1100, height: 720)
        .commands { ServerCommands(model: model); TerminalCommands(model: model); FileCommands(model: model); HelpCommands() }

        Settings { SettingsView().environment(model) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    /// Closing the window leaves open terminals running. Clicking the Dock icon brings them back.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard let deck = model?.deck else { return true }
        return deck.connectedCount == 0 && !deck.browsers.contains(where: \.isBusy)
    }

    func applicationWillTerminate(_ notification: Notification) {
        model?.saveSession()
        model?.closeBackgroundConnections()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        let count = model.state.confirmsClosing ? model.deck.connectedCount : 0
        var reasons: [String] = []
        if count > 0 {
            reasons.append("\(count) terminal\(count == 1 ? " is" : "s are") still connected. Programs running in \(count == 1 ? "it" : "them") will be stopped, unless they run in tmux or screen.")
        }
        if model.deck.browsers.contains(where: \.isBusy) { reasons.append("Files are still being copied. Those that aren't finished won't be kept.") }
        guard !reasons.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Quit SSHine?"
        alert.informativeText = reasons.joined(separator: "\n\n")
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }
}

struct HelpCommands: Commands {
    private static let page = URL(string: "https://github.com/Elliptic1503/sshine")!

    var body: some Commands {
        CommandGroup(replacing: .help) {
            // These open in the browser. The app itself never contacts GitHub.
            Link("SSHine Help", destination: Self.page.appending(path: "blob/main/README.md"))
            Link("Report a Problem", destination: Self.page.appending(path: "issues"))
            Divider()
            Button("Acknowledgements") {
                if let file = Bundle.main.url(forResource: "Acknowledgements", withExtension: "txt") { NSWorkspace.shared.open(file) }
            }
        }
    }
}

struct ServerCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Quick Connect") { model.quickConnectFocusRequests += 1 }.keyboardShortcut("k")
            Button("New Group…") { model.newGroupRequest = .init() }.keyboardShortcut("n", modifiers: [.command, .shift])
        }
        CommandMenu("Server") {
            let server = model.server(model.selection)
            Button("Connect") { if let server { model.connect(to: server) } }
                .keyboardShortcut(.return).disabled(server == nil)
            Button("Connect As…") { model.connectAsRequest = server }.disabled(server == nil)
            Button("Dashboard") { if let server { model.deck.openDashboard(server) } }.keyboardShortcut("b").disabled(server == nil)
            Button("Files") { if let server { model.deck.openFiles(server) } }.keyboardShortcut("e").disabled(server == nil)
            Button("Settings for Server…") { model.settingsRequest = server }.keyboardShortcut("i").disabled(server == nil)
            Button("Set Up a Key…") { model.keyRequest = server }.keyboardShortcut("k", modifiers: [.command, .shift]).disabled(server == nil)
            Button("Copy ssh Command") { if let server { model.copyCommand(for: server) } }
                .keyboardShortcut("c", modifiers: [.command, .shift]).disabled(server == nil)
            Divider()
            Button("Check All Servers Now") { model.checkAll() }.keyboardShortcut("r")
            Toggle("Show Hidden Servers", isOn: Binding(get: { model.showsHidden }, set: { model.showsHidden = $0 }))
        }
    }
}

struct TerminalCommands: Commands {
    let model: AppModel

    var body: some Commands {
        let deck = model.deck, hasPane = deck.pane != nil, hasTab = deck.tab != nil
        // Replaces Close, so that Command-W closes one pane and not the window with every tab in it.
        CommandGroup(replacing: .saveItem) {
            Button(hasPane ? "Close Pane" : deck.tab.map { "Close \($0.kind.title)" } ?? "Close Window") {
                // Settings and other windows close as usual.
                let isMain = NSApp.keyWindow?.identifier?.rawValue.hasPrefix("main") == true
                if let pane = deck.pane, isMain {
                    deck.requestClose(.pane(pane.id))
                } else if let tab = deck.tab, isMain {
                    deck.requestClose(.tab(tab.id))
                } else {
                    NSApp.keyWindow?.performClose(nil)
                }
            }
            .keyboardShortcut("w")
            Button("Close Tab") { if let id = deck.selected { deck.requestClose(.tab(id)) } }
                .keyboardShortcut("w", modifiers: [.command, .shift]).disabled(!hasTab)
        }
        CommandGroup(after: .textEditing) {
            Button("Find…") { find(.showFindInterface) }.keyboardShortcut("f")
            Button("Find Next") { find(.nextMatch) }.keyboardShortcut("g").disabled(!hasPane)
            Button("Find Previous") { find(.previousMatch) }.keyboardShortcut("g", modifiers: [.command, .shift]).disabled(!hasPane)
        }
        CommandMenu("Terminal") {
            Button("New Tab") { if let server = model.server(deck.pane?.serverID ?? model.selection) { deck.open(server) } }
                .keyboardShortcut("t").disabled(!hasPane && model.selection == nil)
            Button("Split Right") { deck.split(.sideBySide) }.keyboardShortcut("d").disabled(!hasPane)
            Button("Split Down") { deck.split(.stacked) }.keyboardShortcut("d", modifiers: [.command, .shift]).disabled(!hasPane)
            Button(deck.pane?.stats == nil ? "Show Live Stats" : "Hide Live Stats") { deck.pane?.toggleStats() }
                .keyboardShortcut("b", modifiers: [.command, .shift]).disabled(!hasPane)
            Button("Reconnect") { if let pane = deck.pane { pane.reconnect() } else if let id = deck.selected { deck.wake(id) } }
                .keyboardShortcut("r", modifiers: [.command, .shift]).disabled(deck.pane?.canReconnect != true && deck.tab?.isWaiting != true)
            Button("Reconnect All") { deck.reconnectAll() }.disabled(deck.waitingCount == 0)
            Divider()
            Toggle("Broadcast to All Terminals", isOn: Binding(get: { deck.broadcast.isOn }, set: { _ in deck.toggleBroadcast() }))
                .keyboardShortcut("i", modifiers: [.command, .shift]).disabled(deck.panes.isEmpty)
            // Always there, because a shortcut pressed while a menu gains or loses an item gets lost.
            Toggle("Include This Terminal", isOn: Binding(get: { deck.pane.map { deck.broadcastRole(of: $0) } == .receiving }, set: { if let pane = deck.pane { deck.setLeftOut(!$0, pane) } }))
                .keyboardShortcut("i", modifiers: [.command, .option]).disabled(!deck.broadcast.isOn || deck.pane?.isConnected != true)
            Button("Snippets…") { model.showsSnippets = true }.keyboardShortcut("s", modifiers: [.command, .shift]).disabled(deck.tabs.isEmpty)
            Divider()
            Button("Bigger Text") { model.setFontSize(model.state.fontSize + 1) }.keyboardShortcut("+")
            Button("Smaller Text") { model.setFontSize(model.state.fontSize - 1) }.keyboardShortcut("-")
            Divider()
            Group {
                Button("Pane on the Left") { deck.focus(.left) }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                Button("Pane on the Right") { deck.focus(.right) }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                Button("Pane Above") { deck.focus(.up) }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Button("Pane Below") { deck.focus(.down) }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
            }
            .disabled(!hasPane)
            Divider()
            Button("Server Details") { deck.selected = nil }.keyboardShortcut("0").disabled(deck.tabs.isEmpty)
            Button("Previous Tab") { deck.selectTab(offset: -1) }.keyboardShortcut("[", modifiers: [.command, .shift]).disabled(deck.tabs.isEmpty)
            Button("Next Tab") { deck.selectTab(offset: 1) }.keyboardShortcut("]", modifiers: [.command, .shift]).disabled(deck.tabs.isEmpty)
            ForEach(Array(deck.tabs.prefix(9).enumerated()), id: \.element.id) { index, tab in
                Button("\(index + 1): \(deck.panes[tab.focused]?.name ?? tab.name.map { "\($0) \(tab.kind.title.lowercased())" } ?? "Tab")") { deck.selected = tab.id }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
            }
        }
    }

    /// The terminal has its own find bar, which works like the one in a text view.
    private func find(_ action: NSTextFinder.Action) {
        guard let pane = model.deck.pane, !pane.isWaiting, case let view = pane.view, view.window?.isKeyWindow == true else {
            model.searchFocusRequests += 1
            return
        }
        let item = NSMenuItem()
        item.tag = action.rawValue
        view.performTextFinderAction(item)
    }
}
