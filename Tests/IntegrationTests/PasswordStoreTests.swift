import Foundation
import Testing
@testable import BrightCore

/// Uses the login keychain, under a name nothing else has, and tidies up.
@Suite struct PasswordStoreTests {
    @Test func savesChangesAndRemoves() throws {
        let store = PasswordStore(service: "bright-ssh-test-\(UUID().uuidString)")
        let account = PasswordAccount(user: "alice", host: "Web.example.org", port: 22)
        let others = [PasswordAccount(user: "bob", host: "web.example.org", port: 22), PasswordAccount(user: "alice", host: "web.example.org", port: 2222)]
        defer { try? store.remove(account) }

        #expect(!store.hasPassword(for: account) && store.password(for: account) == nil)
        try store.save("first ✓", for: account)
        #expect(store.hasPassword(for: account) && store.password(for: account) == "first ✓")
        try store.save("second", for: account)
        #expect(store.password(for: PasswordAccount(user: "alice", host: "web.example.org", port: 22)) == "second")
        // Another user or port is another login.
        #expect(others.allSatisfy { !store.hasPassword(for: $0) && store.password(for: $0) == nil })
        try store.remove(account)
        #expect(!store.hasPassword(for: account))
        #expect(throws: Never.self) { try store.remove(account) }
    }
}
