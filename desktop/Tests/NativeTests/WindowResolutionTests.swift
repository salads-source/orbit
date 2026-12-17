import ApplicationServices
import XCTest

@testable import OrbitAccessibility

final class WindowResolutionTests: XCTestCase {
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
