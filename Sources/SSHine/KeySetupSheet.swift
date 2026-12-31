import AppKit
import Observation
import SSHineCore
import SwiftTerm
import SwiftUI

/// Runs ssh's own tools one after the other in a small terminal. Passwords and passphrases are typed there, and the
/// app only passes them on.
@Observable
final class KeyInstaller: TerminalOwner {
    enum Step: Int, CaseIterable { case create, install, prove }
    enum Phase: Equatable { case choosing, running(Step), done, failed(String) }

    let server: Server
    private(set) var phase = Phase.choosing {
        // From then on, Return and Escape are for the buttons.
        didSet { if phase != oldValue, !isRunning { view.window?.makeFirstResponder(nil) } }
    }
    /// The steps that have worked.
    private(set) var finished: Set<Step> = []
    private(set) var key: KeyFile?
    private(set) var wasThereAlready = false
    var makesKey = true
    var keepsPassphrase = true

    @ObservationIgnored let view = PaneTerminalView()
    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored private var starting: Task<Void, Never>?
    @ObservationIgnored private var newName = ""
    /// A key that exists already may be on the server too.
    @ObservationIgnored private var isFirstTry = false
    @ObservationIgnored private var log = ""

    init(server: Server, model: AppModel) {
        self.server = server
        self.model = model
        view.pane = self
        view.font = PaneTerminalView.font(size: 12)
    }

    var account: String { server.resolved.map { "\($0.user)@\($0.endpoint)" } ?? server.target.display }
    var isRunning: Bool { if case .running = phase { true } else { false } }

    // MARK: Steps

    func make(_ type: KeyType, named name: String, withPassphrase: Bool) {
        makesKey = true
        keepsPassphrase = keepsPassphrase && withPassphrase
        newName = name
        do { run(.create, try model.keySetup.creation(named: name, type: type, asksForPassphrase: withPassphrase)) } catch { phase = .failed(error.localizedDescription) }
    }

    func use(_ key: KeyFile) {
        makesKey = false
        self.key = key
        isFirstTry = true
        prove()
    }

    private func install() {
        guard let key else { return }
        phase = .running(.install)
        starting = Task { [weak self, model, server] in
            let socket = await model.socketWithSavedPassword(for: server), path = await model.environment()["PATH"]
            guard let self, !Task.isCancelled else { return }
            do { run(.install, try model.keySetup.installation(of: key, on: server.target, over: socket, path: path)) } catch { phase = .failed(error.localizedDescription) }
        }
    }

    private func prove() {
        guard let key else { return }
        log = model.newSocketPath() + ".log"
        run(.prove, model.keySetup.proof(of: key, on: server.target, log: log, keepsPassphrase: keepsPassphrase))
    }

    private func run(_ step: Step, _ command: TerminalCommand) {
        phase = .running(step)
        starting = Task { [weak self, model] in
            var environment = await model.environment()
            guard let self, !Task.isCancelled else { return }
            environment.merge(command.environment) { $1 }
            environment["TERM"] = "xterm-256color"
            view.syncSize()
            view.ssh.start(command.executable, arguments: command.arguments, environment: environment, folder: command.folder)
            view.window?.makeFirstResponder(view)
        }
    }

    func didEnd(status: Int32?) {
        guard case .running(let step) = phase else { return }
        switch step {
        case .create:
            guard status == 0, let key = model.keySetup.key(named: newName) else { return phase = .failed("ssh-keygen stopped before the key was finished.") }
            self.key = key
            finished.insert(.create)
            install()
        case .install:
            guard status == 0 else { return phase = .failed(reason(status)) }
            finished.insert(.install)
            prove()
        case .prove:
            let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
            unlink(log)
            if let key { judge(KeyProof(log: text, status: status, key: key)) }
        }
    }

    private func judge(_ proof: KeyProof) {
        let wasFirstTry = isFirstTry
        isFirstTry = false
        switch proof {
        case .works:
            wasThereAlready = wasFirstTry
            finished.formUnion([.install, .prove])
            phase = .done
            model.keyInstalled(on: server.target)
        // It isn't there yet. If the server's own key is new, ssh asks about it in the next step.
        case .refused where wasFirstTry, .otherKey where wasFirstTry, .failed(.hostKeyUnknown) where wasFirstTry: install()
        case .refused, .otherKey:
            phase = .failed("""
            The key was added, but the server doesn't accept it. A wrong passphrase looks the same. Otherwise its sshd may not allow keys, \
            or others may be able to write to the home folder there. SSHine never changes a server's sshd settings.
            """)
        case .failed(let problem): phase = .failed(problem.explanation)
        }
    }

    private func reason(_ status: Int32?) -> String {
        let user = server.resolved?.user ?? "", host = server.resolved?.promptHost ?? server.target.host
        return switch PaneEnding(status: status, loggedIn: false, lines: view.lastLines, user: user, host: host) {
        case .loginRefused: "The server refused the login, so the key wasn't copied."
        case .tooManyKeys: "The server hung up because ssh offered too many keys. Choose one key for it in its settings first."
        case .hostKeyChanged: "This server's key has changed, so ssh refused to connect. Compare the keys in its details first."
        case .hostKeyNotAccepted: "The server's key wasn't accepted, so nothing was copied."
        case .failed(let message?), .disconnected(let message?): message
        default: "The key couldn't be copied. The terminal above shows why."
        }
    }

    func stop() {
        starting?.cancel()
        view.pane = nil
        if isRunning {
            view.ssh.send(Array(KeySetup.interrupt.utf8)[...])
            Task { [ssh = view.ssh] in
                try? await Task.sleep(for: .seconds(1))
                ssh.terminate()
            }
        }
        if !log.isEmpty { unlink(log) }
    }

    func useFromNowOn() { if let key { model.keepKey(key, usingKeychain: keepsPassphrase, for: server) } }

    // MARK: TerminalOwner

    func didFail(_ error: LocalProcessError) { phase = .failed("The tool couldn't be started: \(error)") }
    func didType(_ bytes: [UInt8]) {}
    func broadcastPaste(_ text: String) -> Bool { false }
    func didSetTitle(_ title: String) {}
    func serverCopied(_ text: String) {}
}

struct KeySetupSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var installer: KeyInstaller
    @State private var keys: [KeyFile] = []
    @State private var chosen: KeyFile.ID?
    @State private var isLocked = false
    /// Empty until the server has said which keys it takes, because the usual name depends on that.
    @State private var name = ""
    @State private var choice: KeyChoice?
    @State private var hasPassphrase = true
    @State private var problem: String?

    init(server: Server, model: AppModel) { _installer = State(initialValue: KeyInstaller(server: server, model: model)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Set Up a Key for \(installer.server.displayName)").font(.title2.bold())
                Text("For logging in as \(installer.account) without a password").foregroundStyle(.secondary)
            }
            if installer.phase == .choosing { choices } else { progress }
            buttons
        }
        .padding(20)
        .frame(width: 600)
        .onAppear {
            keys = model.keySetup.keys
            installer.makesKey = keys.isEmpty
            // The names ssh tries by itself come first.
            chosen = (keys.first { $0.name.hasPrefix("id_") } ?? keys.first)?.id
        }
        .task {
            let choice = await model.keyChoice(for: installer.server)
            self.choice = choice
            if name.isEmpty { name = model.keySetup.suggestedName(for: installer.server.displayName, type: choice.type) }
        }
        .task(id: chosen) { if let key = keys.first(where: { $0.id == chosen }) { isLocked = await model.keySetup.isLocked(key) } }
        .onDisappear { installer.stop() }
        .interactiveDismissDisabled(installer.isRunning)
    }

    private var choices: some View {
        Form {
            Picker("Key", selection: $installer.makesKey) {
                Text("Make a new one").tag(true)
                Text("Use one I have").tag(false)
            }
            .pickerStyle(.segmented).disabled(keys.isEmpty)
            if installer.makesKey {
                LabeledContent("Type", value: choice.map { HostKeyFingerprint.displayName(forKeyType: $0.type.name) } ?? "Asking the server…")
                TextField("Name", text: $name).autocorrectionDisabled().onChange(of: name) { problem = nil }
                Toggle("Protect it with a passphrase", isOn: $hasPassphrase)
                if hasPassphrase { keychainToggle }
            } else {
                Picker("Which", selection: $chosen) { ForEach(keys) { Text("\($0.name) (\($0.type))").tag(Optional($0.id)) } }
                if let key = keys.first(where: { $0.id == chosen }) { LabeledContent("Fingerprint") { Text(key.fingerprint).font(.caption.monospaced()).textSelection(.enabled) } }
                if isLocked { keychainToggle }
                if choice?.serverTakesPostQuantum == false, keys.first(where: { $0.id == chosen })?.algorithm == KeyType.postQuantum.name {
                    Label("\(installer.server.displayName) doesn't take post-quantum keys yet, so this one won't work there.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            Text(explanation).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .formStyle(.grouped).scrollDisabled(true).padding(.horizontal, -20).padding(.vertical, -14).fixedSize(horizontal: false, vertical: true)
    }

    private var keychainToggle: some View {
        Toggle("Let ssh keep the passphrase in my Keychain", isOn: $installer.keepsPassphrase)
            .help("Otherwise you type it for every login, and login checks and live numbers can't use the key.")
    }

    private var explanation: String {
        """
        \(installer.makesKey ? "\(reason)The new key goes into your ssh folder. " : "")Only the public half goes to the server, with ssh-copy-id. \
        If a password or passphrase is needed, ssh asks for it in the terminal that opens here. SSHine doesn't keep it.
        """
    }

    /// Why the new key is of this type.
    private var reason: String {
        guard let choice else { return "" }
        return switch (choice.type, choice.serverTakesPostQuantum) {
        case (.postQuantum, _): "Even a quantum computer shouldn't be able to forge this key. "
        case (_, nil): "The server couldn't be asked which keys it takes, so this is one that nearly every server does. "
        case (_, true?): "The server takes post-quantum keys, but this Mac's ssh can't make them yet. "
        case (_, false?): "The server doesn't take post-quantum keys yet, so this is the best one for now. "
        }
    }

    @ViewBuilder private var progress: some View {
        HStack(spacing: 20) {
            ForEach(KeyInstaller.Step.allCases.filter { installer.makesKey || $0 != .create }, id: \.self) { step in
                HStack(spacing: 6) {
                    symbol(step)
                    Text(title(step)).fontWeight(installer.phase == .running(step) ? .semibold : .regular)
                }
                .accessibilityElement(children: .combine)
            }
        }
        TerminalHost(view: installer.view)
            .frame(height: 230)
            .background(Color(nsColor: installer.view.nativeBackgroundColor))
            .clipShape(.rect(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.separator) }
        switch installer.phase {
        case .done:
            VStack(alignment: .leading, spacing: 6) {
                Label { Text("\(installer.key?.name ?? "The key") works for \(installer.account).") } icon: { Image(systemName: "checkmark.seal.fill").foregroundStyle(.white, .green) }
                    .font(.headline)
                Text("\(installer.wasThereAlready ? "It was on the server already, so nothing was changed. " : "")Should ssh always use this key for \(installer.server.displayName)? It then leaves out the other keys in your agent, here and in Terminal.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        case .failed(let reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        default: EmptyView()
        }
    }

    private var buttons: some View {
        HStack {
            Spacer()
            switch installer.phase {
            case .choosing:
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(installer.makesKey ? "Make and Copy" : "Copy to Server", action: start).keyboardShortcut(.defaultAction)
                    .disabled(installer.makesKey ? name.isEmpty || choice == nil : chosen == nil)
            // Return and Escape belong to the terminal here.
            case .running: Button("Stop", role: .cancel) { dismiss() }
            case .done:
                Button("Not Now", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Always Use It") { dismiss(); installer.useFromNowOn() }.keyboardShortcut(.defaultAction)
            case .failed: Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    private func start() {
        if installer.makesKey {
            guard let choice else { return }
            do { try model.keySetup.check(newName: name) } catch { problem = error.localizedDescription; return }
            installer.make(choice.type, named: name, withPassphrase: hasPassphrase)
        } else if let key = keys.first(where: { $0.id == chosen }) {
            installer.keepsPassphrase = installer.keepsPassphrase && isLocked
            installer.use(key)
        }
    }

    private func title(_ step: KeyInstaller.Step) -> String {
        switch step {
        case .create: "Make the key"
        case .install: "Copy it to the server"
        case .prove: "Log in with it"
        }
    }

    @ViewBuilder private func symbol(_ step: KeyInstaller.Step) -> some View {
        if installer.finished.contains(step) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, .green).accessibilityLabel("Done")
        } else if installer.phase == .running(step) {
            Image(systemName: "ellipsis.circle.fill").foregroundStyle(.white, Color.accentColor).accessibilityLabel("Now")
        } else {
            Image(systemName: "circle").foregroundStyle(.secondary).accessibilityLabel("Not yet")
        }
    }
}

/// A terminal that isn't part of a tab.
private struct TerminalHost: NSViewRepresentable {
    let view: PaneTerminalView

    func makeNSView(context: Context) -> Container { Container(view) }
    func updateNSView(_ view: Container, context: Context) {}

    final class Container: NSView {
        private let terminal: PaneTerminalView

        init(_ terminal: PaneTerminalView) {
            self.terminal = terminal
            super.init(frame: .zero)
            addSubview(terminal)
        }

        required init?(coder: NSCoder) { fatalError("Not used") }

        override func layout() {
            super.layout()
            let area = bounds.insetBy(dx: 8, dy: 6)
            if area.width > 40, area.height > 30 { terminal.frame = area }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(terminal)
        }
    }
}
