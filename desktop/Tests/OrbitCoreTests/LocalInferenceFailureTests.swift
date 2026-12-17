import Foundation
import XCTest

@testable import OrbitCore

#if canImport(FoundationModels) && compiler(>=6.3)
    import FoundationModels
#endif

final class LocalInferenceFailureTests: XCTestCase {
    func testRejectsCancellationAndUnknownErrors() throws {
        XCTAssertNil(LocalInferenceFailure(CancellationError()))
        XCTAssertNil(LocalInferenceFailure(UserIssue("PRIVATE_MARKER")))
        let error = DecodingError.dataCorrupted(
            .init(codingPath: [], debugDescription: "PRIVATE_MARKER"))
        try check(error, .incomplete)
    }

    private func check(_ error: Error, _ expected: LocalInferenceFailure.Kind) throws {
        let message = try XCTUnwrap(LocalInferenceFailure(error))
        XCTAssertEqual(message.failure, expected)
        let body = try JSONEncoder().encode(message)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "{\"failure\":\"\(expected.rawValue)\"}")
    }

    #if canImport(FoundationModels) && compiler(>=6.3)
        func testFrameworkErrorsOmitContextAndNeverIncludeActions() throws {
            guard #available(macOS 26, *) else { throw XCTSkip("Requires Foundation Models.") }
            typealias Issue = LanguageModelSession.GenerationError
            let context = Issue.Context(debugDescription: "PRIVATE_MARKER")
            try check(Issue.guardrailViolation(context), .declined)
            try check(Issue.concurrentRequests(context), .busy)
            try check(Issue.rateLimited(context), .busy)
            try check(Issue.exceededContextWindowSize(context), .context)
            try check(Issue.unsupportedLanguageOrLocale(context), .language)
            try check(Issue.unsupportedGuide(context), .unsupported)
            try check(Issue.assetsUnavailable(context), .unavailable)
            try check(Issue.decodingFailure(context), .incomplete)
        }
    #endif
}
