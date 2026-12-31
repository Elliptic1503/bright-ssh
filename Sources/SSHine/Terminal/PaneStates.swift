import SSHineCore
import SwiftUI

/// Stands where a terminal would be: what happened, what's known about it, and the way on.
struct StatePage<Actions: View>: View {
    var mark: Mark?
    let title: String
    var text = ""
    @ViewBuilder let actions: Actions

    var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: Space.m) {
                if let mark { MarkView(mark: mark, size: 20) }
                VStack(alignment: .leading, spacing: Space.s) {
                    Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    if !text.isEmpty { Text(text).foregroundStyle(.quiet).textSelection(.enabled) }
                    actions.padding(.top, Space.xs)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: 180, maxWidth: 480, alignment: .leading)
            }
            .padding(Space.l)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.terminal)
    }
}

/// Until ssh or the server says something. Quick logins don't need it, so it waits a moment.
struct ConnectingPage: View {
    @Environment(AppModel.self) private var model
    let pane: TerminalPane
    @State private var isShown = false
    @State private var isSlow = false

    var body: some View {
        StatePage(title: "Connecting to \(pane.name) as \(pane.user)…",
                  text: isSlow ? "There's no answer yet. The server may be down, or a firewall may be in the way. ssh gives up by itself after a while." : "") {
            Button("Stop") { model.deck.close(pane: pane.id) }
        }
        .opacity(isShown ? 1 : 0)
        .task {
            try? await Task.sleep(for: .milliseconds(500))
            isShown = true
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { isSlow = true }
        }
    }
}

/// A login that never happened. What ssh printed is one click away.
struct FailedPage: View {
    @Environment(AppModel.self) private var model
    let pane: TerminalPane
    let ending: PaneEnding
    @State private var username = ""
    @State private var keepsUsername = true

    var body: some View {
        StatePage(mark: .concern(kind), title: title, text: text) {
            VStack(alignment: .leading, spacing: Space.m) {
                if case .loginRefused = ending {
                    HStack {
                        TextField("Username", text: $username, prompt: Text("Another username")).accessibilityLabel("Another username").textFieldStyle(.roundedBorder).frame(width: 170).onSubmit(connectAs)
                        Toggle("Use it from now on if it works", isOn: $keepsUsername).disabled(username.isEmpty)
                    }
                }
                HStack {
                    Button(username.isEmpty ? pane.wayOn.title : "Connect") { if username.isEmpty { pane.goOn() } else { connectAs() } }
                        .buttonStyle(.borderedProminent).help("\(pane.wayOn.title) (↩)")
                    switch ending {
                    case .loginRefused: Button("Set Up Key…") { model.keyRequest = model.server(pane.serverID) }
                    case .hostKeyChanged: Button("Close") { model.deck.close(pane: pane.id) }
                    case .tooManyKeys: Button("Try Again") { pane.reconnect() }
                    default: Button("Server Settings…") { if let server = model.server(pane.serverID) { model.editSettings(of: server) } }
                    }
                    Button("Show ssh's Output") { pane.showsOutput = true }
                }
            }
        }
    }

    private var kind: Concern.Kind {
        switch ending {
        case .hostKeyChanged: .hostKeyChanged
        case .loginRefused, .tooManyKeys, .hostKeyNotAccepted: .loginStopped
        default: .offline
        }
    }

    private var title: String {
        switch ending {
        case .loginRefused(let user): "\(pane.name) refused the login as \(user)"
        case .tooManyKeys: "\(pane.name) hung up because ssh offered too many keys"
        case .hostKeyChanged: "\(pane.name)'s host key has changed"
        case .hostKeyNotAccepted: "You didn't accept \(pane.name)'s host key"
        default: "ssh couldn't connect to \(pane.name)"
        }
    }

    private var text: String {
        switch ending {
        case .loginRefused: "The username, the key or the password is wrong. Servers don't say which."
        case .tooManyKeys: "Choose the one key it should get, and ssh won't offer the others."
        case .hostKeyChanged where pane.wayOn == .tryAgain: "The stored key is gone. ssh will show you the new one and ask."
        case .hostKeyChanged: """
            ssh stopped before sending anything. The server may have been reinstalled, or something may be intercepting the connection. \
            Compare the keys before you decide.
            """
        case .hostKeyNotAccepted: "Nothing was sent."
        case .failed(let reason): [reason.map(Self.sentence), known].compactMap { $0 }.joined(separator: "\n\n")
        case .finished, .disconnected: ""
        }
    }

    /// What the checks say, if that's about the same trouble.
    private var known: String? {
        guard let server = model.server(pane.serverID) else { return nil }
        let status = model.status(of: server)
        guard status.state != .unknown else { return nil }
        if status.state == .offline {
            let since = model.concerns(of: server).first { $0.kind == .offline }.flatMap { model.since($0, server) }
            return "SSHine's own checks find it offline too" + (since.map { ", \(When.since($0))" } ?? "") + "."
        }
        return "SSHine's last check found it online, so the network path or the settings are more likely the cause." + When.sentence(status.checkedAt)
    }

    static func sentence(_ text: String) -> String { text.hasSuffix(".") ? text : text + "." }

    private func connectAs() {
        let name = username.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return pane.reconnect() }
        do { try InputCheck.user(name) } catch { return model.report("SSHine didn't connect", error) }
        pane.reconnect(as: name, keepUsername: keepsUsername)
    }
}

/// Under a terminal that's no longer connected. What was on screen stays readable.
struct EndedBar: View {
    @Environment(AppModel.self) private var model
    let pane: TerminalPane
    let ending: PaneEnding

    var body: some View {
        HStack(spacing: Space.s) {
            if ending != .finished { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.warning).accessibilityHidden(true) }
            Text(message).lineLimit(3).frame(maxWidth: .infinity, alignment: .leading).help(message)
            Button("Close") { model.deck.close(pane: pane.id) }
            Button(pane.wayOn.title) { pane.goOn() }.buttonStyle(.borderedProminent).help("\(pane.wayOn.title) (↩)")
        }
        .padding(.horizontal, Space.m).padding(.vertical, Space.gap)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private var message: String {
        switch ending {
        case .finished: "The session has ended."
        case .disconnected(let reason): "The connection was lost." + (reason.map { " \(FailedPage.sentence($0))" } ?? "")
        default: "This is all that ssh printed."
        }
    }
}

/// Stands in for a reopened tab until it's wanted.
struct WaitingPage: View {
    @Environment(AppModel.self) private var model
    let name: String, detail: String
    /// The Return key belongs to the pane that would have the keyboard.
    var isFocused = true
    let start: () -> Void

    var body: some View {
        let count = model.deck.waitingCount
        StatePage(title: name, text: "\(detail), open when you quit last time.") {
            HStack {
                if isFocused { Button("Reconnect", action: start).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction) } else { Button("Reconnect", action: start) }
                if count > 1 { Button("Reconnect All \(count)") { model.deck.reconnectAll() } }
            }
        }
    }
}

extension TerminalPane {
    /// What the Return key does once ssh is gone.
    enum WayOn {
        case tryAgain, reconnect, compareKeys, chooseKey

        var title: String {
            switch self {
            case .tryAgain: "Try Again"
            case .reconnect: "Reconnect"
            case .compareKeys: "Compare Keys…"
            case .chooseKey: "Choose Key…"
            }
        }
    }

    var wayOn: WayOn {
        switch phase {
        // Once the stored keys are gone there's nothing to compare, and ssh asks about the new one.
        case .ended(.hostKeyChanged): model.server(serverID)?.keys.isEmpty == false ? .compareKeys : .tryAgain
        case .ended(.tooManyKeys): .chooseKey
        case .ended(.finished), .ended(.disconnected): .reconnect
        default: .tryAgain
        }
    }
}
