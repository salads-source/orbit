import Foundation
import OrbitCore
import XCTest

final class ArchiveTests: XCTestCase {
    private func sample() -> Preferences {
        var profile = Profile()
        profile.model = "synthetic"
        var mask = MaskSet()
        mask.hidden = ["account"]
        mask.enabled = false
        mask.rectangles = [Rect(x: 4, y: 4, width: 12, height: 12)]
        var prefs = Preferences()
        prefs.profiles[.compatible] = profile
        prefs.excludedApps = ["com.example.fixture"]
        prefs.sites = ["https://fixture.test"]
        prefs.masks["https://fixture.test"] = mask
        return prefs
    }

    func testAddedSettingsKeepMasksAndReenableTemporaryOverrides() throws {
        let data = try PreferencesArchive.encode(sample())
        var stored = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        stored.removeValue(forKey: "whisperModel")
        stored.removeValue(forKey: "quickScroll")
        stored.removeValue(forKey: "plannerScroll")
        let loaded = try PreferencesArchive.decode(JSONSerialization.data(withJSONObject: stored))
        var expected = sample()
        expected.masks["https://fixture.test"]?.enabled = true
        XCTAssertEqual(loaded, expected)
        XCTAssertFalse(loaded.quickScroll)
        XCTAssertFalse(loaded.plannerScroll)
    }

    func testScrollChoicesSurviveRelaunchWithoutChangingOtherGrants() throws {
        var prefs = Preferences()
        prefs.quickScroll = true
        for permitted in [false, true] {
            prefs.plannerScroll = permitted
            let decoded = try PreferencesArchive.decode(PreferencesArchive.encode(prefs))
            XCTAssertEqual(decoded, prefs)
            XCTAssertTrue(decoded.localOnly)
            XCTAssertEqual(decoded.startMode, .dryRun)
        }
    }

    func testDamagedPolicyCannotSilentlyRevertToDefaults() throws {
        var invalid = sample()
        invalid.masks["https://fixture.test"]?.rectangles[0].width = 0
        XCTAssertThrowsError(try PreferencesArchive.decode(PreferencesArchive.encode(invalid)))
        let data = try PreferencesArchive.encode(sample())
        var stored = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        stored.removeValue(forKey: "masks")
        XCTAssertThrowsError(
            try PreferencesArchive.decode(JSONSerialization.data(withJSONObject: stored)))
    }
}
