import BrightCore
import SwiftUI

@main
struct BrightSSHApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        Window("Bright SSH", id: "main") {
            MainView()
                .environment(model)
                .frame(minWidth: 720, minHeight: 440)
        }
        .defaultSize(width: 1040, height: 680)
        .commands { ServerCommands(model: model) }

        Settings { SettingsView().environment(model) }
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
            Button("Copy ssh Command") { if let server { model.copyCommand(for: server) } }
                .keyboardShortcut("c", modifiers: [.command, .shift]).disabled(server == nil)
            Divider()
            Button("Check All Servers Now") { model.checkAll() }.keyboardShortcut("r")
            Toggle("Show Hidden Servers", isOn: Binding(get: { model.showsHidden }, set: { model.showsHidden = $0 }))
        }
    }
}
