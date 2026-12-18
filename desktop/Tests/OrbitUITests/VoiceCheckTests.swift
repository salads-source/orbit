import ApplicationServices
import XCTest

@testable import OrbitUI

@MainActor final class VoiceCheckTests: XCTestCase {
    func testOnlyOneNamedRecordingCanReachReview() async throws {
        for (title, artist) in [("North Wind", "Amber Sky"), ("Lagoon", "Blue Amber")] {
            let prompt = "Open Spotify and play \(title) by \(artist)"
            let expected = try VoiceCheck.validate(prompt)
            XCTAssertEqual(expected.title, title)
            XCTAssertEqual(expected.artist, artist)
            let entry = try VoiceCheck.validate(prompt.lowercased() + ".", against: expected)
            XCTAssertEqual(entry.service, .spotify)
            for other in [
                "Launch Notes", "Open Spotify", "Play \(title) on Spotify",
                "Play \(title) by another artist on Spotify", "Play a cover by \(artist) on Spotify",
                "Open Music and play \(title) by \(artist)", "\(prompt) then do something else",
                "\(prompt)\n", "\(prompt); open mail",
            ] {
                XCTAssertThrowsError(try VoiceCheck.validate(other, against: expected))
            }
        }
    }

    func testPartialTreeIsNeverAResult() async {
        XCTAssertTrue(SpotifySurface.transient(.cannotComplete))
        XCTAssertTrue(SpotifySurface.transient(.invalidUIElement))
        XCTAssertFalse(SpotifySurface.transient(.success))
        XCTAssertFalse(SpotifySurface.transient(.apiDisabled))
        XCTAssertFalse(SpotifySurface.transient(.actionUnsupported))
        XCTAssertFalse(SpotifySurface.transient(.attributeUnsupported))
    }
}
