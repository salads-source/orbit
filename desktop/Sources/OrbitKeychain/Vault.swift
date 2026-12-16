import Foundation
import OrbitCore
import Security

/// Actor-confined boundary to the synchronous Security framework.
protocol KeychainItems {
    func lookup(_ query: [String: Any]) -> (OSStatus, Data?)
    func update(_ query: [String: Any], _ changes: [String: Any]) -> OSStatus
    func add(_ query: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

private struct SystemItems: KeychainItems {
    func lookup(_ query: [String: Any]) -> (OSStatus, Data?) {
        var output: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &output)
        return (status, output as? Data)
    }
    func update(_ query: [String: Any], _ changes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, changes as CFDictionary)
    }
    func add(_ query: [String: Any]) -> OSStatus { SecItemAdd(query as CFDictionary, nil) }
    func delete(_ query: [String: Any]) -> OSStatus { SecItemDelete(query as CFDictionary) }
}

/// Isolate synchronous Keychain operations off the UI thread.
public actor Vault {
    private let service = Brand.bundleIdentifier + ".providers"
    private let items: any KeychainItems
    public init() { items = SystemItems() }
    init(items: sending any KeychainItems) { self.items = items }

    private func query(_ account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    private func check(_ status: OSStatus) throws {
        if status == errSecUserCanceled {
            throw UserIssue("Keychain access was cancelled. Retry when you’re ready.")
        }
        if status == errSecAuthFailed {
            throw UserIssue(
                "Keychain denied access. Check your Mac login password and the requested item before retrying."
            )
        }
        if status != errSecSuccess {
            throw UserIssue(
                "Keychain operation failed (\(status)). Unlock your login Keychain and try again.")
        }
    }

    private func valid(_ key: String) -> Bool {
        (1...8192).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) }
    }

    public func get(_ account: String) throws -> String? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, data) = items.lookup(request)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data, let key = String(data: data, encoding: .utf8), valid(key) else {
            throw UserIssue("Keychain returned an unreadable credential.")
        }
        return key
    }

    public func save(_ key: String, account: String) throws {
        guard valid(key)
        else { throw UserIssue("Enter a valid key without whitespace.") }
        var request = query(account)
        let update = [kSecValueData as String: Data(key.utf8)]
        let status = items.update(request, update)
        if status == errSecItemNotFound {
            request[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            request[kSecValueData as String] = Data(key.utf8)
            try check(items.add(request))
        } else {
            try check(status)
        }
    }

    public func remove(account: String? = nil) throws {
        let result = items.delete(query(account))
        if result != errSecItemNotFound { try check(result) }
    }
}
