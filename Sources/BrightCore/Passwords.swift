import Foundation
import Security

/// The login a saved password belongs to. It never applies to another user, address or port.
public struct PasswordAccount: Hashable, Sendable {
    public let user: String
    public let host: String
    public let port: Int
    public init(user: String, host: String, port: Int) { self.user = user; self.host = host.lowercased(); self.port = port }
    public init(_ resolved: ResolvedHost) { self.init(user: resolved.user, host: resolved.hostname, port: resolved.port) }
    public var description: String { "\(user)@\(Endpoint(host: host, port: port))" }
    var key: String { "\(user)@\(host):\(port)" }
}

public struct PasswordError: Error, LocalizedError {
    public let errorDescription: String?
    init(_ status: OSStatus) {
        errorDescription = (SecCopyErrorMessageString(status, nil) as String?) ?? "The Keychain returned error \(status)."
    }
    init(_ message: String) { errorDescription = message }
}

/// Saved passwords, in the login keychain. The data protection keychain needs an entitlement
/// that an ad-hoc signed app can't have.
public struct PasswordStore: Sendable {
    let service: String
    public init(service: String) { self.service = service }

    private func query(_ account: PasswordAccount) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account.key, kSecUseDataProtectionKeychain: false]
    }

    /// Doesn't read the password, so macOS never asks for permission here.
    public func hasPassword(for account: PasswordAccount) -> Bool {
        SecItemCopyMatching(query(account).merging([kSecReturnAttributes: true]) { $1 } as CFDictionary, nil) == errSecSuccess
    }

    public func password(for account: PasswordAccount) -> String? {
        var result: CFTypeRef?
        guard SecItemCopyMatching(query(account).merging([kSecReturnData: true]) { $1 } as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func save(_ password: String, for account: PasswordAccount) throws {
        try Self.check(password)
        let data = Data(password.utf8)
        var status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(account).merging([
                kSecValueData: data, kSecAttrLabel: "Bright SSH: \(account.description)", kSecAttrDescription: "SSH password",
            ]) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw PasswordError(status) }
    }

    public func remove(_ account: PasswordAccount) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw PasswordError(status) }
    }

    /// ssh reads one line of at most 1023 bytes from its helper.
    static func check(_ password: String) throws {
        guard !password.isEmpty else { throw PasswordError("The password is empty.") }
        guard password.utf8.count < 1024, !password.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) else {
            throw PasswordError("ssh can't take a password with line breaks or more than 1023 characters.")
        }
    }
}
