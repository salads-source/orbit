import Foundation
import OrbitCore
import Security
import XCTest

@testable import OrbitKeychain

/// No access to a real Keychain, including a user's search list or default keychain.
private final class TestItems: KeychainItems {
    var values: [String: Data] = [:]
    var locked = false
    var readFailure: OSStatus?

    private func checkScope(_ query: [String: Any]) -> String? {
        XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(
            query[kSecAttrService as String] as? String, Brand.bundleIdentifier + ".providers")
        XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
        return query[kSecAttrAccount as String] as? String
    }

    func lookup(_ query: [String: Any]) -> (OSStatus, Data?) {
        XCTAssertEqual(query[kSecReturnData as String] as? Bool, true)
        XCTAssertEqual(query[kSecMatchLimit as String] as? String, kSecMatchLimitOne as String)
        guard let account = checkScope(query) else { return (errSecParam, nil) }
        if let readFailure { return (readFailure, nil) }
        if locked { return (errSecInteractionNotAllowed, nil) }
        guard let data = values[account] else { return (errSecItemNotFound, nil) }
        return (errSecSuccess, data)
    }
    func update(_ query: [String: Any], _ changes: [String: Any]) -> OSStatus {
        guard let account = checkScope(query) else { return errSecParam }
        if locked { return errSecInteractionNotAllowed }
        guard values[account] != nil else { return errSecItemNotFound }
        XCTAssertEqual(changes.count, 1)
        values[account] = changes[kSecValueData as String] as? Data
        return errSecSuccess
    }
    func add(_ query: [String: Any]) -> OSStatus {
        XCTAssertFalse(locked, "An inaccessible item must never trigger an insert")
        XCTAssertEqual(
            query[kSecAttrAccessible as String] as? String,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        guard let account = checkScope(query) else { return errSecParam }
        guard values[account] == nil else { return errSecDuplicateItem }
        values[account] = query[kSecValueData as String] as? Data
        return errSecSuccess
    }
    func delete(_ query: [String: Any]) -> OSStatus {
        let account = checkScope(query)
        if locked { return errSecInteractionNotAllowed }
        if let account {
            return values.removeValue(forKey: account) == nil ? errSecItemNotFound : errSecSuccess
        }
        values.removeAll()
        return errSecSuccess
    }
}

@MainActor final class VaultTests: XCTestCase {
    func testPromptCancellationAndDenialUsePlainLanguageWithoutReturningCredentials() async {
        for (status, expected) in [(errSecUserCanceled, "cancelled"), (errSecAuthFailed, "denied")] {
            let items = TestItems()
            items.readFailure = status
            let vault = Vault(items: items)
            do {
                _ = try await vault.get("sensitive-account")
                XCTFail("A rejected request was treated as a missing item")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(expected))
                XCTAssertFalse(error.localizedDescription.contains("sensitive-account"))
            }
        }
    }

    func testDestinationAndProviderIsolationReplacementAndDeletion() async throws {
        let vault = Vault(items: TestItems())
        var profile = Profile()
        profile.endpoint = "https://fixture.invalid/v1"
        let first = profile.account(.openai)
        let other = profile.account(.compatible)
        profile.endpoint = "https://different.invalid/v1"
        let moved = profile.account(.openai)
        try await vault.save("synthetic-first", account: first)
        try await vault.save("synthetic-next", account: first)
        let replacement = try await vault.get(first)
        let missing = try await vault.get(moved)
        let separate = try await vault.get(other)
        XCTAssertEqual(replacement, "synthetic-next")
        XCTAssertNil(missing)
        XCTAssertNil(separate)
        try await vault.save("synthetic-other", account: other)
        try await vault.remove(account: first)
        try await vault.remove(account: first)
        let kept = try await vault.get(other)
        let removed = try await vault.get(first)
        XCTAssertEqual(kept, "synthetic-other")
        XCTAssertNil(removed)
        try await vault.remove()
        let cleared = try await vault.get(other)
        XCTAssertNil(cleared)
    }

    func testRejectsInvalidInputAndUnreadableStoredData() async throws {
        let items = TestItems()
        items.values["unreadable"] = Data([0xff])
        items.values["injected"] = Data("unsafe\nvalue".utf8)
        let vault = Vault(items: items)
        for key in ["", "a b", "a\nb", "not-ascii-ç", String(repeating: "A", count: 8193)] {
            do {
                try await vault.save(key, account: "fixture")
                XCTFail("Invalid value accepted")
            } catch is UserIssue {}
        }
        let missing = try await vault.get("fixture")
        XCTAssertNil(missing)
        for account in ["unreadable", "injected"] {
            do {
                _ = try await vault.get(account)
                XCTFail("Invalid value returned")
            } catch is UserIssue {}
        }
    }

    func testLockedStoreErrorsOmitSensitiveValuesAndAreNotTreatedAsMissing() async {
        let items = TestItems()
        items.locked = true
        let vault = Vault(items: items)
        for operation in 0..<3 {
            do {
                switch operation {
                case 0: try await vault.save("NEVER-PRINT", account: "test")
                case 1: _ = try await vault.get("test")
                default: try await vault.remove(account: "test")
                }
                XCTFail("Locked store was treated as successful")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains("NEVER-PRINT"))
                XCTAssertTrue(error.localizedDescription.contains(String(errSecInteractionNotAllowed)))
            }
        }
    }
}
