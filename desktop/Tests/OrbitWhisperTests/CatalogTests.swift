import XCTest

@testable import OrbitWhisper

final class CatalogTests: XCTestCase {
    func testPinnedCatalogAndRestrictedIDs() throws {
        XCTAssertEqual(try SpeechModel.lookup("tiny.en").language, "en")
        XCTAssertEqual(try SpeechModel.lookup("base").language, "auto")
        XCTAssertThrowsError(try SpeechModel.lookup("../tiny.en"))
        XCTAssertThrowsError(try SpeechModel.lookup("https://example.invalid/model"))
        XCTAssertEqual(Set(SpeechModel.all.map(\.id)).count, SpeechModel.all.count)
        for model in SpeechModel.all {
            XCTAssertEqual(model.remote.scheme, "https")
            XCTAssertEqual(model.remote.host, "huggingface.co")
            XCTAssertEqual(model.remote.lastPathComponent, model.file)
            XCTAssertEqual(model.digest.count, 64)
            XCTAssertGreaterThan(model.bytes, 0)
        }
    }
}
