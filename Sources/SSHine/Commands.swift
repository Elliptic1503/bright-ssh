import AppKit
import SSHineCore
import SwiftUI

// Every menu keeps its shape. A shortcut pressed while an item comes or goes gets lost, so items are disabled instead.

struct FileCommands: Commands {
    let model: AppModel

    var body: some Commands {
        let deck = model.deck, hasPane = deck.pane != nil
        CommandGroup(replacing: .newItem) {
            Button("Open…") { model.showOpener() }.keyboardShortcut("o")
            Button("New Tab") { model.newTab() }.keyboardShortcut("t")
            Button("Split Right") { deck.split(.sideBySide) }.keyboardShortcut("d").disabled(!hasPane)
            Button("Split Down") { deck.split(.stacked) }.keyboardShortcut("d", modifiers: [.command, .shift]).disabled(!hasPane)
            Divider()
            Button("New Group…") { model.newGroupRequest = .init() }
        }
        // Replaces Close, so that Command-W closes one pane and not the window with every tab in it.
        CommandGroup(replacing: .saveItem) {
            Button(hasPane ? "Close Pane" : "Close", action: close).keyboardShortcut("w")
            Button("Close Tab") { if let id = deck.selected { deck.requestClose(.tab(id)) } }
                .keyboardShortcut("w", modifiers: [.command, .shift]).disabled(deck.tab == nil)
        }
    }

    private func close() {
        let deck = model.deck
        // Settings and other windows close as usual.
        guard NSApp.keyWindow?.isMain == true, let tab = deck.tab else { NSApp.keyWindow?.performClose(nil); return }
        deck.requestClose(deck.pane.map { .pane($0.id) } ?? .tab(tab.id))
    }
}

struct EditCommands: Commands {
    let model: AppModel

    var body: some Commands {
        let hasPane = model.deck.pane != nil
        CommandGroup(after: .textEditing) {
            Button("Find…") { find(.showFindInterface) }.keyboardShortcut("f")
            Button("Find Next") { find(.nextMatch) }.keyboardShortcut("g").disabled(!hasPane)
            Button("Find Previous") { find(.previousMatch) }.keyboardShortcut("g", modifiers: [.command, .shift]).disabled(!hasPane)
            Divider()
            Button("Clear Screen") { model.deck.clearScreen() }.keyboardShortcut("k").disabled(!hasPane)
        }
    }

    /// The terminal has its own find bar, which works like the one in a text view. Elsewhere there are only servers to find.
    private func find(_ action: NSTextFinder.Action) {
        guard let pane = model.deck.pane, !pane.isWaiting, case let view = pane.view, view.window?.isKeyWindow == true else {
            model.showOpener()
            return
        }
        let item = NSMenuItem()
        item.tag = action.rawValue
        view.performTextFinderAction(item)
    }
}

struct ViewCommands: Commands {
    let model: AppModel

    var body: some Commands {
        let state = model.state, deck = model.deck
        CommandGroup(before: .sidebar) {
            Button("Overview") { model.showOverview() }.keyboardShortcut("h", modifiers: [.command, .shift])
            Divider()
            Button(deck.showsNumbers ? "Hide Live Numbers" : "Show Live Numbers") { model.toggleNumbers() }.keyboardShortcut("b").disabled(model.current == nil)
            Button(state.showsInspector ? "Hide Inspector" : "Show Inspector") { model.setShowsInspector(!state.showsInspector) }.keyboardShortcut("i")
            Button(state.showsTabBar ? "Hide Tab Bar" : "Show Tab Bar") { model.setShowsTabBar(!state.showsTabBar) }.keyboardShortcut("t", modifiers: [.command, .shift])
            Button(model.showsHidden ? "Hide Hidden Servers" : "Show Hidden Servers") { model.showsHidden.toggle() }
            Divider()
            Button("Bigger Text") { model.setFontSize(state.fontSize + 1) }.keyboardShortcut("+")
            Button("Smaller Text") { model.setFontSize(state.fontSize - 1) }.keyboardShortcut("-")
            Button("Default Text Size") { model.setFontSize(SavedState().fontSize) }.keyboardShortcut("0")
            Divider()
        }
    }
}

struct ServerCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandMenu("Server") {
            let server = model.current, id = server?.id ?? "", state = model.state, isPinned = state.pinned.contains(id), isHidden = state.hidden.contains(id)
            Group {
                Button("Open Terminal") { if let server { model.open(server) } }.keyboardShortcut(.return)
                Button("Open in New Tab") { if let server { model.connect(to: server) } }
                Button("Open in Split") { if let server { model.connect(to: server, inSplit: true) } }.keyboardShortcut(.return, modifiers: [.command, .option])
                Button("Connect As…") { model.connectAsRequest = server }
                Button("Files") { if let server { model.openFiles(server) } }.keyboardShortcut("e")
                Divider()
                Button("Server Settings…") { if let server { model.editSettings(of: server) } }.keyboardShortcut(",", modifiers: [.command, .option])
                Button("Set Up Key…") { model.keyRequest = server }.keyboardShortcut("k", modifiers: [.command, .shift])
                Button("Save Password…") { model.passwordRequest = server?.resolved.map { PasswordAccount($0) } }.disabled(server?.resolved == nil)
                Button("Compare Host Keys…") { model.compareRequest = server }.disabled(server?.resolved == nil)
                Button("Copy ssh Command") { if let server { model.copyCommand(for: server) } }.keyboardShortcut("c", modifiers: [.command, .shift])
                Divider()
            }
            .disabled(server == nil)
            Button("Check All Servers") { model.checkAll() }.keyboardShortcut("r").disabled(state.checkInterval == 0)
            Group {
                Button("Check This Server") { if let server { model.checkNow([server]) } }.disabled(server.map { !model.canCheck($0) } ?? true)
                Toggle("Login Checks", isOn: Binding(get: { state.loginChecks.contains(id) }, set: { if let server { model.setLoginChecks($0, for: server) } }))
                Divider()
                Button(isPinned ? "Unpin" : "Pin") { if isPinned { model.unpin(id) } else { model.pin(id) } }
                Menu("Move to Group") {
                    let current = state.group(of: id)?.id
                    ForEach(state.groups) { group in Button(group.name) { model.move(id, toGroup: group.id) }.disabled(group.id == current) }
                    Divider()
                    Button("New Group…") { model.newGroupRequest = .init(server: id) }
                    Button("Remove from Group") { model.move(id, toGroup: nil) }.disabled(current == nil)
                }
                Button(isHidden ? "Show in List" : "Hide") { model.setHidden(!isHidden, id) }
                Button("Remove from List") { if let server { model.forgetAdded(server) } }.disabled(server?.origin != .added)
            }
            .disabled(server == nil)
        }
    }
}

struct TerminalCommands: Commands {
    let model: AppModel

    var body: some Commands {
        let deck = model.deck
        CommandMenu("Terminal") {
            Button("Reconnect") { if let pane = deck.pane { pane.reconnect() } else if let id = deck.selected { deck.wake(id) } }
                .keyboardShortcut("r", modifiers: [.command, .shift]).disabled(deck.pane?.canReconnect != true && deck.tab?.isWaiting != true)
            Button("Reconnect All") { deck.reconnectAll() }.disabled(deck.waitingCount == 0)
            Divider()
            Button(deck.broadcast.isOn ? "Stop Broadcast" : "Broadcast…") { deck.toggleBroadcast() }
                .keyboardShortcut("i", modifiers: [.command, .shift]).disabled(deck.panes.isEmpty)
            Toggle("Include This Terminal", isOn: Binding(get: { deck.pane.map { deck.broadcastRole(of: $0) } == .receiving }, set: { if let pane = deck.pane { deck.setLeftOut(!$0, pane) } }))
                .keyboardShortcut("i", modifiers: [.command, .option]).disabled(!deck.broadcast.isOn || deck.pane?.isConnected != true)
            Divider()
            Button("Snippets…") { model.showsSnippets = true }.keyboardShortcut("s", modifiers: [.command, .shift])
        }
        CommandMenu("Remote Files") {
            let browser = deck.tab?.browser.flatMap { $0.isReady ? $0 : nil }, items = browser?.selectedItems ?? []
            Group {
                Button("New Folder…") { browser?.sheet = .newFolder }.keyboardShortcut("n", modifiers: [.command, .shift])
                Button("Upload…") { browser?.chooseUpload() }.keyboardShortcut("u", modifiers: [.command, .shift])
                Divider()
                Button("Back") { browser?.goBack() }.keyboardShortcut("[").disabled(browser?.back.isEmpty != false)
                Button("Forward") { browser?.goForward() }.keyboardShortcut("]").disabled(browser?.forward.isEmpty != false)
                Button("Enclosing Folder") { browser?.goUp() }.keyboardShortcut(.upArrow)
                Button("Go to Folder…") { browser?.sheet = .goToFolder }.keyboardShortcut("g", modifiers: [.command, .option])
                Button("Reload") { browser?.reload() }
                Button(model.state.showsHiddenFiles ? "Hide Hidden Files" : "Show Hidden Files") { browser?.toggleHidden() }.keyboardShortcut(".", modifiers: [.command, .shift])
                Divider()
            }
            .disabled(browser == nil)
            Group {
                Button("Download…") { browser?.downloadSelection() }.keyboardShortcut("l", modifiers: [.command, .shift])
                Button("Rename") { browser?.renaming = items.first?.path }.disabled(items.count != 1)
                Button("Permissions…") { browser?.sheet = .permissions(items) }
                Button("Delete…") { browser?.deleting = items }.keyboardShortcut(.delete)
            }
            .disabled(items.isEmpty)
        }
    }
}

struct WindowCommands: Commands {
    let model: AppModel

    var body: some Commands {
        let deck = model.deck, hasTabs = !deck.tabs.isEmpty
        CommandGroup(before: .windowList) {
            Button("Next Tab") { deck.selectTab(offset: 1) }.keyboardShortcut(.tab, modifiers: .control).disabled(!hasTabs)
            Button("Previous Tab") { deck.selectTab(offset: -1) }.keyboardShortcut(.tab, modifiers: [.control, .shift]).disabled(!hasTabs)
            Menu("Go to Tab") {
                ForEach(0..<9, id: \.self) { index in
                    let tab = deck.tabs.indices.contains(index) ? deck.tabs[index] : nil
                    Button("\(index + 1): \(tab.map(deck.title(of:)) ?? "No Tab")") { if let tab { deck.show(tab.id) } }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1)))).disabled(tab == nil)
                }
            }
            Divider()
            Group {
                Button("Pane on the Left") { deck.focus(.left) }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                Button("Pane on the Right") { deck.focus(.right) }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                Button("Pane Above") { deck.focus(.up) }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Button("Pane Below") { deck.focus(.down) }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
            }
            .disabled((deck.tab?.tree.panes.count ?? 0) < 2)
            Divider()
        }
    }
}

/// The other shortcuts for going through tabs in Terminal and Safari. A menu item can only have one.
struct TabShortcuts: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            Button("Next Tab") { model.deck.selectTab(offset: 1) }.keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Tab") { model.deck.selectTab(offset: -1) }.keyboardShortcut("[", modifiers: [.command, .shift])
        }
        .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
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
