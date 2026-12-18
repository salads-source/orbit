import ApplicationServices
import XCTest

@testable import OrbitAccessibility

final class WindowResolutionTests: XCTestCase {
    func testLaunchWaitsOnlyUntilTheFirstWindowExists() throws {
        XCTAssertFalse(try WindowResolution.hasLaunchWindow(.success, count: 0))
        XCTAssertFalse(try WindowResolution.hasLaunchWindow(.noValue, count: 0))
        XCTAssertTrue(try WindowResolution.hasLaunchWindow(.success, count: 1))
        XCTAssertTrue(try WindowResolution.hasLaunchWindow(.success, count: 3))
        XCTAssertThrowsError(try WindowResolution.hasLaunchWindow(.success, count: -1))
        XCTAssertThrowsError(try WindowResolution.hasLaunchWindow(.noValue, count: 1))
        for error: AXError in [.cannotComplete, .attributeUnsupported, .apiDisabled, .failure] {
            XCTAssertThrowsError(try WindowResolution.hasLaunchWindow(error, count: 0))
        }
    }

    func testDocumentScopeSurvivesTitleStatusButRejectsReplacementAndLostIdentity() throws {
        func metadata(_ path: String, _ title: String = "Report", id: String = "editor")
            -> WindowMetadata
        {
            WindowMetadata(document: path, title: title, identifier: id)
        }
        for automatic in [true, false] {
            let first = try metadata("local/A").requireScope(nil, automatic: automatic)
            XCTAssertFalse(first.contains("local/A"))
            XCTAssertEqual(
                try metadata("local/A", "Report – Edited").requireScope(
                    first, automatic: automatic), first)
            for changed in [metadata("local/B"), metadata(""), metadata("local/A", id: "other")] {
                XCTAssertThrowsError(try changed.requireScope(first, automatic: automatic))
            }
        }
    }

    func testAutomaticTitleFallbackProtectsTheSameWindowAcrossLaterObservations() throws {
        let first = WindowMetadata(document: "", title: "First", identifier: "main")
        let changed = WindowMetadata(document: "", title: "Second", identifier: "main")
        let bound = try first.requireScope(nil, automatic: true)
        for _ in 0..<5 {
            XCTAssertEqual(try first.requireScope(bound, automatic: true), bound)
        }
        XCTAssertThrowsError(try changed.requireScope(bound, automatic: true))
        // A manually selected window has window scope when the app offers no document.
        XCTAssertEqual(try first.scope(automatic: false), try changed.scope(automatic: false))
        let newDocument = WindowMetadata(document: "local/B", title: "First", identifier: "main")
        XCTAssertThrowsError(try newDocument.requireScope(bound, automatic: true))
    }

    func testFailedMetadataReadIsNotTheSameAsAnUnsupportedAttribute() throws {
        XCTAssertEqual(try WindowMetadata.value(.success, "Report" as CFString), "Report")
        XCTAssertEqual(try WindowMetadata.value(.attributeUnsupported, nil), "")
        XCTAssertEqual(try WindowMetadata.value(.noValue, nil), "")
        XCTAssertThrowsError(try WindowMetadata.value(.success, 42))
        XCTAssertThrowsError(try WindowMetadata.value(.success, nil))
        for status: AXError in [.failure, .cannotComplete, .apiDisabled, .invalidUIElement] {
            XCTAssertThrowsError(try WindowMetadata.value(status, nil))
        }
    }

    private func resolve(
        _ first: (AXError, Int?), _ second: (AXError, Int?)? = nil, inactive: Bool = true,
        choices: [[Int]] = [[1]], usable: Bool = true, forbidEnumeration: Bool = false
    ) -> Int? {
        var focused = [first, second ?? first]
        var windows = choices
        return WindowResolution.stable(
            focus: { focused.removeFirst() }, inactive: { inactive },
            windows: {
                if forbidEnumeration { XCTFail("Unnecessary window enumeration") }
                return windows.count == 1 ? windows[0] : windows.removeFirst()
            },
            usable: { _, _ in usable }, same: ==)
    }

    func testFocusedIdentityDoesNotReadOtherWindows() {
        XCTAssertEqual(resolve((.success, 3), inactive: false, forbidEnumeration: true), 3)
        XCTAssertNil(resolve((.success, 3), (.success, 4), forbidEnumeration: true))
        XCTAssertNil(resolve((.success, nil), forbidEnumeration: true))
        XCTAssertNil(resolve((.success, 3), usable: false, forbidEnumeration: true))
    }

    func testOnlyOneStableEligibleWindowWithoutFocus() {
        for status: AXError in [.noValue, .attributeUnsupported] {
            XCTAssertEqual(resolve((status, nil)), 1)
            XCTAssertNil(resolve((status, nil), inactive: false, forbidEnumeration: true))
            XCTAssertNil(resolve((status, nil), choices: [[]]))
            XCTAssertNil(resolve((status, nil), choices: [[1, 2]]))
            XCTAssertNil(resolve((status, nil), choices: [[1], [2]]))
            XCTAssertNil(resolve((status, nil), choices: [[1], [1, 2]]))
            XCTAssertNil(resolve((status, nil), usable: false))
            XCTAssertNil(resolve((status, nil), (.success, 1)))
            XCTAssertNil(resolve((.success, 1), (status, nil)))
        }
    }

    func testAXErrorNeverFallsThroughToWindowList() {
        for status: AXError in [.cannotComplete, .apiDisabled, .invalidUIElement, .failure] {
            XCTAssertNil(resolve((status, nil), forbidEnumeration: true))
            XCTAssertNil(resolve((.success, 1), (status, nil), forbidEnumeration: true))
        }
    }
}
