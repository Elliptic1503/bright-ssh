import AppKit

/// Keeps what's typed right after a shortcut until the view it opens has the keyboard. It mustn't end up in a
/// shell, or get lost.
enum EarlyKeys {
    private static var monitor: Any?
    private static var events: [NSEvent] = []

    static func hold() {
        guard monitor == nil else { return }
        NSApp.keyWindow?.makeFirstResponder(nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { events.append($0); return nil }
        // In case the view never comes.
        Task { try? await Task.sleep(for: .seconds(1)); release() }
    }

    static func release() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        let held = events
        events = []
        for event in held {
            // Shortcuts belong to the menus, such as Command-V to paste an address.
            if event.modifierFlags.contains(.command), NSApp.mainMenu?.performKeyEquivalent(with: event) == true { continue }
            event.window?.sendEvent(event)
        }
    }
}
