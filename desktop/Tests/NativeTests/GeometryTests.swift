import CoreGraphics
import OrbitCore
import OrbitOverlay
import OrbitPrivacy
import XCTest

@testable import OrbitAccessibility
@testable import OrbitCapture

final class GeometryTests: XCTestCase {
    func testVisionUsesTopLeftWithPadding() {
        let area = LocalOCR.viewport(
            CGRect(x: 0.25, y: 0.75, width: 0.5, height: 0.125),
            width: 400, height: 200)
        XCTAssertEqual(area, Rect(x: 98, y: 23, width: 204, height: 29))
    }

    func testSecondaryDisplayAndWindowMovement() {
        let window = CGRect(x: -1540, y: -200, width: 200, height: 140)
        XCTAssertTrue(WindowCapture.matches(window, window))
        XCTAssertFalse(WindowCapture.matches(window, window.offsetBy(dx: 1, dy: 0)))
        XCTAssertEqual(
            Annotation.convert(window, primaryHeight: 900),
            CGRect(x: -1540, y: 960, width: 200, height: 140))
    }

    func testStableIdentifiersOmitContent() {
        let a = NativeIdentity.identifier("bundle:account-number:123456", stable: true)
        XCTAssertTrue(a.hasPrefix("ax_"))
        XCTAssertFalse(a.contains("account"))
        XCTAssertFalse(a.contains(where: \.isNumber))
        XCTAssertEqual(a, NativeIdentity.identifier("bundle:account-number:123456", stable: true))
        XCTAssertNotEqual(a, NativeIdentity.identifier("other-app:account-number:123456", stable: true))
    }
}
