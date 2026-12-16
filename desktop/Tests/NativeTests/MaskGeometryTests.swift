import OrbitCore
import OrbitPrivacy
import XCTest

final class MaskGeometryTests: XCTestCase {
    let geometry = MaskGeometry(size: CGSize(width: 400, height: 200), scale: 0.5)

    func testDrawMoveResizeAndClamp() {
        let initial = geometry.modify(
            .draw, from: .init(x: 120, y: 120), to: .init(x: 20, y: -4), original: [])
        XCTAssertEqual(initial, [Rect(x: 20, y: 0, width: 100, height: 120)])
        let move = geometry.operation(at: CGPoint(x: 70, y: 40), masks: initial)
        XCTAssertEqual(move, .move(0))
        let moved = geometry.modify(
            move, from: .init(x: 70, y: 40), to: .init(x: 500, y: 300), original: initial)
        XCTAssertEqual(moved, [Rect(x: 300, y: 80, width: 100, height: 120)])
        let resize = geometry.operation(at: CGPoint(x: 390, y: 190), masks: moved)
        XCTAssertEqual(resize, .resize(0))
        XCTAssertEqual(
            geometry.modify(
                resize, from: .init(x: 390, y: 190), to: .init(x: 365, y: 124),
                original: moved), [Rect(x: 300, y: 80, width: 65, height: 44)])
    }

    func testMaskConservativelyCoversOriginalAndScaledRegions() {
        var set = MaskSet()
        set.referenceWidth = 200
        set.referenceHeight = 100
        set.rectangles = [Rect(x: 15, y: 35, width: 20, height: 30)]
        let resized = geometry.suggested(set)
        XCTAssertEqual(resized.rectangles, [Rect(x: 15, y: 35, width: 55, height: 95)])
        XCTAssertEqual(resized.referenceWidth, 400)
        XCTAssertEqual(resized.referenceHeight, 200)
    }
}
