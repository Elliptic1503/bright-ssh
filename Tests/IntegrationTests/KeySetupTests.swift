import Foundation
import Testing
@testable import SSHineCore

/// Makes real keys and tries them against a throwaway sshd. Nothing here may run ssh-copy-id: that sshd runs as
/// the current user, so it would change the real authorized_keys. The container tests do that part.
@Suite struct KeyToolTests {
    private let sshd: LocalSSHD
    private let setup: KeySetup
    private let box: SSHTarget

    init() throws {
        sshd = try LocalSSHD()
        setup = KeySetup(paths: .override(sshd.folder))
        box = try SSHTarget(host: "box")
        try sshd.write("known_hosts", "[127.0.0.1]:\(sshd.port) \(sshd.hostKey)\n")
        try sshd.write("config", "Host box\n  HostName 127.0.0.1\n  Port \(sshd.port)\n  IdentityFile \"\(sshd.folder)/user_key\"\n  IdentityAgent none\n")
    }

    private func run(_ command: TerminalCommand) throws -> PTYProcess { try PTYProcess(command.executable, command.arguments, environment: command.environment, folder: command.folder) }

    private func prove(_ key: KeyFile, answering passphrase: String? = nil) async throws -> KeyProof {
        let log = sshd.folder + "/proof.log"
        try? FileManager.default.removeItem(atPath: log)
        let process = try run(setup.proof(of: key, on: box, log: log, keepsPassphrase: false))
        if let passphrase {
            #expect(await process.waitFor("Enter passphrase for key"), "\(process.describe)")
            process.type(passphrase + "\n")
        }
        let status = await process.exitStatus()
        return KeyProof(log: sshd.read("proof.log"), status: status, key: key)
    }

    private static let types: [KeyType] = LocalSSHD.knowsPostQuantumKeys ? [.postQuantum, .p384, .ed25519] : [.p384, .ed25519]

    @Test(arguments: types) func makesAKeyAndProvesIt(type: KeyType) async throws {
        let made = try run(setup.creation(named: "id_new", type: type, asksForPassphrase: false))
        #expect(await made.exitStatus() == 0, "\(made.describe)")
        let key = try #require(setup.key(named: "id_new"))
        #expect(key.algorithm == type.name)
        #expect(try FileManager.default.attributesOfItem(atPath: key.path)[.posixPermissions] as? Int == 0o600)
        #expect(sshd.read("id_new.pub").hasSuffix(" id_new\n"), "no username or name of this Mac")
        #expect(made.output.contains(key.fingerprint))
        // The key from the config still gets in, and that mustn't count.
        #expect(try await prove(key) == .otherKey)
        try sshd.write("authorized_keys", sshd.read("id_new.pub"))
        #expect(try await prove(key) == .works)
        try sshd.write("authorized_keys", "")
        #expect(try await prove(key) == .refused)
        #expect(throws: (any Error).self) { try setup.creation(named: "id_new", type: type, asksForPassphrase: false) }
    }

    /// The server decides, and is asked without logging in.
    @Test func theServerSaysWhichKeysItTakes() async throws {
        func choice(_ settings: String) async throws -> KeyChoice {
            let other = try LocalSSHD(settings: settings)
            let server = Server(typed: try SSHTarget(host: "127.0.0.1", port: other.port))
            let choice = await HostKeyTool(paths: .override(other.folder)).keyChoice(for: server)
            #expect(!other.read("sshd.log").contains("Accepted") && other.read("known_hosts").isEmpty)
            return choice
        }
        #expect(try await choice("").type == (LocalSSHD.knowsPostQuantumKeys ? .postQuantum : .p384))
        let older = try await choice("PubkeyAcceptedAlgorithms ssh-ed25519,ecdsa-sha2-nistp384,rsa-sha2-512")
        #expect(older.type == .p384 && older.serverTakesPostQuantum == false)
        #expect(try await choice("PubkeyAcceptedAlgorithms ssh-ed25519").type == .ed25519)

        sshd.stop()
        let gone = await HostKeyTool(paths: .override(sshd.folder)).keyChoice(for: Server(typed: box))
        #expect(gone.type == .p384 && gone.serverTakesPostQuantum == nil)
    }

    @Test(arguments: types) func aPassphraseIsOnlyTypedIntoTheTerminal(type: KeyType) async throws {
        let passphrase = UUID().uuidString, command = try setup.creation(named: "locked", type: type, asksForPassphrase: true)
        let made = try run(command)
        #expect(await made.waitFor("Enter passphrase"), "\(made.describe)")
        made.type(passphrase + "\n")
        #expect(await made.waitFor("again"))
        made.type(passphrase + "\n")
        #expect(await made.exitStatus() == 0, "\(made.describe)")
        try sshd.write("authorized_keys", sshd.read("locked.pub"))
        let key = try #require(setup.key(named: "locked")), open = try #require(setup.key(named: "user_key"))
        #expect(await setup.isLocked(key)); #expect(await !setup.isLocked(open))
        #expect(try await prove(key, answering: passphrase) == .works)
        #expect(!made.output.contains(passphrase) && !sshd.read("proof.log").contains(passphrase))
    }

    @Test func proofNeedsAKnownHostKey() async throws {
        try sshd.write("known_hosts", "")
        let key = try #require(setup.key(named: "user_key"))
        #expect(try await prove(key) == .failed(.hostKeyUnknown))
        #expect(sshd.read("known_hosts").isEmpty)
    }
}
