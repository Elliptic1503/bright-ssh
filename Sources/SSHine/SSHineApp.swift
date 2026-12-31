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
        .commands { SidebarCommands(); FileCommands(model: model); EditCommands(model: model); ViewCommands(model: model); ServerCommands(model: model); TerminalCommands(model: model); WindowCommands(model: model); HelpCommands() }

        Settings { SettingsView().environment(model) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Control-Tab is in the Window menu, but AppKit would use it to move between the parts of the window first.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 48, event.modifierFlags.intersection([.control, .command, .option]) == .control,
                  let deck = self?.model?.deck, !deck.tabs.isEmpty, event.window?.isMain == true, event.window?.attachedSheet == nil else { return event }
            deck.selectTab(offset: event.modifierFlags.contains(.shift) ? -1 : 1)
            return nil
        }
    }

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

extension NSWindow {
    /// False for the settings, panels and sheets.
    var isMain: Bool { identifier?.rawValue.hasPrefix("main") == true }
}
