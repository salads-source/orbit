import Foundation
import OrbitCore
import Security

/// Isolate synchronous Keychain operations off the UI thread.
public actor Vault {
    private let service = Brand.bundleIdentifier + ".providers"
    public init() {}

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
        if status != errSecSuccess {
            throw UserIssue(
                "Keychain operation failed (\(status)). Unlock your login Keychain and try again.")
        }
    }

    public func get(_ account: String) throws -> String? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var output: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &output)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = output as? Data, let key = String(data: data, encoding: .utf8) else {
            throw UserIssue("Keychain returned an unreadable credential.")
        }
        return key
    }

    public func save(_ key: String, account: String) throws {
        guard !key.isEmpty, key.utf8.count <= 8192, key.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw UserIssue("Enter a valid key without whitespace.") }
        var request = query(account)
        let update = [kSecValueData as String: Data(key.utf8)]
        let status = SecItemUpdate(request as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            request[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            request[kSecValueData as String] = Data(key.utf8)
            try check(SecItemAdd(request as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    public func remove(account: String? = nil) throws {
        let result = SecItemDelete(query(account) as CFDictionary)
        if result != errSecItemNotFound { try check(result) }
    }
}
