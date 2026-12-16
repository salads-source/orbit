import Foundation

/// The durable copy always restores temporarily disabled masks on the next launch.
public enum PreferencesArchive {
    public static func encode(_ preferences: Preferences) throws -> Data {
        var durable = preferences
        for scope in Array(durable.masks.keys) { durable.masks[scope]?.enabled = true }
        return try JSONEncoder().encode(durable)
    }

    /// Adding a setting must not discard masks created by the previous version.
    /// The v1 privacy fields are mandatory, even during migration.
    public static func decode(_ data: Data) throws -> Preferences {
        guard let saved = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let standard = try JSONSerialization.jsonObject(with: encode(Preferences()))
                as? [String: Any],
            ["masks", "categories", "excludedApps", "sites", "localOnly"].allSatisfy({ saved[$0] != nil }
            )
        else {
            throw UserIssue("Stored privacy settings are unavailable.")
        }
        let updated = standard.merging(saved, uniquingKeysWith: { _, existing in existing })
        let payload = try JSONSerialization.data(withJSONObject: updated)
        var preferences = try JSONDecoder().decode(Preferences.self, from: payload)
        for (key, set) in preferences.masks {
            guard !key.isEmpty, set.rectangles.allSatisfy(\.valid),
                set.hidden.allSatisfy({ !$0.isEmpty }),
                (set.referenceWidth == nil) == (set.referenceHeight == nil),
                (set.referenceWidth ?? 1) > 0, (set.referenceHeight ?? 1) > 0
            else { throw UserIssue("A saved privacy mask could not be validated.") }
            preferences.masks[key]?.enabled = true
        }
        return preferences
    }
}
