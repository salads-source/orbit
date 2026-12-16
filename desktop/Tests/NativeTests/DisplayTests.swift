import CoreGraphics
import CoreText
import Foundation
import OrbitCore
import XCTest

@testable import OrbitCapture

enum DisplayFixture {
    static let first = DisplayScreen(
        id: 12, frame: CGRect(x: -700, y: -100, width: 700, height: 480), uuid: "fixture-a")
    static let second = DisplayScreen(
        id: 14, frame: CGRect(x: 0, y: 0, width: 760, height: 580), uuid: "fixture-b")
    static let window = DisplayWindow(
        id: 11, pid: 42, bundle: "fixture.one", name: "One",
        frame: CGRect(x: -620, y: 20, width: 150, height: 100))
    static let other = DisplayWindow(
        id: 12, pid: 44, bundle: "fixture.two", name: "Two",
        frame: CGRect(x: 15, y: 10, width: 550, height: 430))
    static let catalog = DisplayCatalog(screens: [first, second], windows: [window, other])

    static func sample() throws -> RawView {
        let layout = try DisplayLayout(screens: [second])
        let canvas = try XCTUnwrap(
            CGContext(
                data: nil, width: layout.width, height: layout.height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(CGColor(gray: 1, alpha: 1))
        canvas.fill(CGRect(x: 0, y: 0, width: layout.width, height: layout.height))
        for (text, y) in [("ORBIT PUBLIC", 720), ("HIDDEN MARKER", 245)] {
            let row = NSAttributedString(
                string: text,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(
                        "Helvetica-Bold" as CFString, 68, nil),
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(
                        gray: 0, alpha: 1),
                ])
            canvas.textPosition = CGPoint(x: 52, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(row), canvas)
        }
        return try DisplayCapture.observation(
            XCTUnwrap(canvas.makeImage()), layout: layout, target: "display:14", shareImage: true)
    }
}

final class DisplayTests: XCTestCase {
    func testGlobalCoordinatesAndMirroredDisplays() throws {
        let layout = try DisplayLayout(screens: [DisplayFixture.first, DisplayFixture.second])
        XCTAssertEqual(layout.logical, CGRect(x: -700, y: -100, width: 1460, height: 680))
        let left = layout.destination(DisplayFixture.first.frame)
        let right = layout.destination(DisplayFixture.second.frame)
        XCTAssertEqual(left.minX, 0)
        XCTAssertEqual(left.maxX, right.minX)
        XCTAssertEqual(left.maxY, CGFloat(layout.height))
        XCTAssertEqual(right.minY, 0)
        let mirror = DisplayScreen(id: 99, frame: DisplayFixture.first.frame, uuid: "mirror")
        XCTAssertThrowsError(try DisplayLayout(screens: [DisplayFixture.first, mirror]))
    }

    func testInclusionOnlyAndChangedWindow() throws {
        let catalog = DisplayFixture.catalog
        let grant = try catalog.select(
            "display:all", applications: ["fixture.one"], preferences: Preferences())
        XCTAssertEqual(grant.windows, [DisplayFixture.window])
        XCTAssertTrue(catalog.matches(grant))
        let changed = DisplayCatalog(screens: grant.screens, windows: [DisplayFixture.other])
        XCTAssertFalse(changed.matches(grant))
        XCTAssertThrowsError(
            try catalog.select("display:14", applications: ["fixture.one"], preferences: Preferences()))
        XCTAssertThrowsError(
            try catalog.select("display:all", applications: [], preferences: Preferences()))
        for app in [
            "com.google.Chrome", "com.apple.Safari", "custom.registered", "org.orbit.local",
            "com.apple.finder",
        ] {
            XCTAssertFalse(DisplaySafety.permitted(app, registered: ["custom.registered"]))
        }
    }

    func testMasksAreBoundToLayoutAndNarrowerScopesStayProtected() throws {
        let catalog = DisplayFixture.catalog
        let grant = try catalog.select(
            "display:all", applications: ["fixture.one"], preferences: Preferences())
        var prefs = Preferences()
        var mask = MaskSet()
        mask.rectangles = [.init(x: 0, y: 0, width: 120, height: 120)]
        mask.displayLayout = grant.layout
        prefs.masks = [grant.target: mask]
        try grant.validate(prefs)
        XCTAssertThrowsError(
            try catalog.select(grant.target, applications: ["fixture.two"], preferences: prefs))
        for scope in ["native:fixture.one", "display:12", "https://fixture.test"] {
            prefs.masks = [scope: mask]
            XCTAssertThrowsError(try grant.validate(prefs))
        }
        prefs.masks = [:]
        prefs.excludedApps.insert("fixture.one")
        XCTAssertThrowsError(try grant.validate(prefs))
    }

    func testActualVisionOCRUsesVolatileCoordinates() throws {
        let view = try DisplayFixture.sample()
        XCTAssertTrue(view.ocrComplete)
        XCTAssertEqual(view.elements, view.ocr)
        XCTAssertEqual(view.source, "display")
        XCTAssertTrue(
            view.elements.allSatisfy { $0.id.hasPrefix("volatile_") && $0.bounds?.valid == true })
        XCTAssertTrue(view.elements.contains(where: { $0.text.contains("PUBLIC") }))
        XCTAssertTrue(view.elements.contains(where: { $0.text.contains("HIDDEN") }))
        XCTAssertNotNil(view.image)
    }
}
