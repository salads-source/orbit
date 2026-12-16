import CoreGraphics
import CoreText
import Foundation
import OrbitCore
import OrbitPrivacy
import XCTest

@testable import OrbitCapture

@MainActor final class VisionTests: XCTestCase {
    func testRealLocalVisionAgainstSyntheticPNG() async throws {
        let context = try XCTUnwrap(
            CGContext(
                data: nil, width: 960, height: 210, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 960, height: 210))
        let sample = NSAttributedString(
            string: "ORBIT TEST 1234",
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String):
                    CTFontCreateWithName("Helvetica-Bold" as CFString, 55, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(
                    gray: 0, alpha: 1),
            ])
        context.textPosition = CGPoint(x: 45, y: 78)
        CTLineDraw(CTLineCreateWithAttributedString(sample), context)
        let frame = try XCTUnwrap(context.makeImage())
        let bytes = try XCTUnwrap(WindowCapture.encode(frame)).base64EncodedString()
        let worker = LocalOCR()
        let reply = await worker.recognize(encoded: bytes, width: 480, height: 105)
        XCTAssertTrue(reply.ocrComplete)
        let item = try XCTUnwrap(reply.ocr.first { $0.text.uppercased().contains("ORBIT") })
        let region = try XCTUnwrap(item.bounds)
        XCTAssertTrue(region.cg.contains(CGPoint(x: 64, y: 58)))
        let mismatch = await worker.recognize(encoded: bytes, width: 200, height: 100)
        XCTAssertFalse(mismatch.ocrComplete)
        let invalid = await worker.recognize(encoded: "broken", width: 100, height: 100)
        XCTAssertFalse(invalid.ocrComplete)
    }
}
