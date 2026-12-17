import AppKit
import CoreText
import PDFKit
import XCTest

@testable import OrbitUI

/// All PDFs are synthetic and generated entirely in memory. No UI, file grants
/// or network are involved, including in the malformed document tests.
@MainActor final class PDFSourceTests: XCTestCase {
    private static let lines =
        "BT /F1 14 Tf 40 250 Td (Northern arch) Tj 0 -24 Td (second line) Tj ET"

    /// A minimal cross-reference table lets the tests exercise real indirect
    /// actions, hidden text operators, crop boxes and rotations without a viewer.
    private func sample(
        _ body: String = lines, rotation: Int = 0, catalog: String = "", page: String = "",
        extraObject: String = "<< >>"
    ) -> Data {
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R \(catalog) >>",
            "<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 400 300] /Rotate \(rotation)
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R \(page) >>
            """,
            "<< /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            extraObject,
        ]
        var buffer = "%PDF-1.4\n"
        var references = ""
        for (index, entry) in objects.enumerated() {
            references += String(format: "%010d 00000 n \n", buffer.utf8.count)
            buffer += "\(index + 1) 0 obj\n\(entry)\nendobj\n"
        }
        let offset = buffer.utf8.count
        buffer += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n" + references
        buffer += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(offset)\n%%EOF\n"
        return Data(buffer.utf8)
    }

    private func quartz(_ strings: [String], access: String? = nil) throws -> Data {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let options: CFDictionary? = access.map { password in
            [kCGPDFContextOwnerPassword: "fixture-owner", kCGPDFContextUserPassword: password]
                as CFDictionary
        }
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, options))
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.black,
        ]
        for string in strings {
            context.beginPDFPage(nil)
            context.setFillColor(gray: 0.94, alpha: 1)
            context.fill(CGRect(x: 20, y: 670, width: 540, height: 70))
            context.textPosition = CGPoint(x: 45, y: 700)
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: string, attributes: attributes))
            CTLineDraw(line, context)
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    private func rejects(
        _ operation: @MainActor () async throws -> Void, file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await operation()
            XCTFail("Unsafe or ambiguous request succeeded.", file: file, line: line)
        } catch {
            XCTAssertTrue(error is PDFSourceError, file: file, line: line)
        }
    }

    func testMultilineSelectionRotationsAndGeometry() async throws {
        for angle in [0, 90, 180, 270] {
            let bytes = sample(rotation: angle)
            let source = try await PDFSource.open(data: bytes)
            XCTAssertEqual(source.pageCount, 1)
            let quote = try await source.quotedText(page: 1, phrase: "\t arch   second \n")
            XCTAssertEqual(quote, "arch\nsecond")
            let copy = try await source.highlight("arch\tsecond", page: 1)
            let page = try XCTUnwrap(PDFDocument(data: copy)?.page(at: 0))
            XCTAssertEqual(page.rotation, angle)
            XCTAssertEqual(page.annotations.count, 1)
            let note = try XCTUnwrap(page.annotations.first)
            XCTAssertEqual(note.type, "Highlight")
            XCTAssertNil(note.userName)
            XCTAssertNil(note.contents)
            XCTAssertNil(note.action)
            let points = try XCTUnwrap(note.quadrilateralPoints)
            XCTAssertEqual(points.count, 8)
            let text = try XCTUnwrap(page.string) as NSString
            for (index, word) in ["arch", "second"].enumerated() {
                let selection = try XCTUnwrap(page.selection(for: text.range(of: word)))
                let bounds = selection.bounds(for: page)
                let start = points[4 * index].pointValue
                let end = points[4 * index + 3].pointValue
                XCTAssertEqual(note.bounds.minX + start.x, bounds.minX, accuracy: 0.15)
                XCTAssertEqual(note.bounds.minY + start.y, bounds.maxY, accuracy: 0.15)
                XCTAssertEqual(note.bounds.minX + end.x, bounds.maxX, accuracy: 0.15)
                XCTAssertEqual(note.bounds.minY + end.y, bounds.minY, accuracy: 0.15)
            }
        }
    }

    func testImmutableOriginalAndContinuedEditingOfReopenedCopy() async throws {
        let original = sample()
        let source = try PDFSource(data: original)
        let first = try await source.highlight("Northern", page: 1)
        let second = try await source.highlight("line", page: 1)
        let resumed = try PDFSource(data: first)
        let third = try await resumed.highlight("line", page: 1)
        let text = try await source.text(page: 1)
        for (data, count) in [(original, 0), (first, 1), (second, 1), (third, 2)] {
            let document = try XCTUnwrap(PDFDocument(data: data))
            let page = try XCTUnwrap(document.page(at: 0))
            XCTAssertEqual(page.annotations.count, count)
            XCTAssertTrue(page.annotations.allSatisfy { $0.userName == nil && $0.contents == nil })
            XCTAssertEqual(page.string, text)
        }
        await rejects { _ = try await resumed.highlight("Northern", page: 1) }
        await rejects { _ = try await resumed.highlight("North", page: 1) }
        // A genuine annotation whose original appearance or author data has
        // been altered is no longer a plain highlight.
        let edited = try XCTUnwrap(PDFDocument(data: first))
        let note = try XCTUnwrap(edited.page(at: 0)?.annotations.first)
        note.userName = "Synthetic reviewer"
        let withAuthor = try XCTUnwrap(edited.dataRepresentation())
        XCTAssertThrowsError(try PDFSource(data: withAuthor))
    }

    func testOffsetCropAndInertPageSettings() async throws {
        let data = sample(rotation: 90, page: "/CropBox [15 20 350 278] /Trans << >>")
        let source = try PDFSource(data: data)
        let output = try await source.highlight("arch second", page: 1)
        let copy = try PDFSource(data: output)
        let quote = try await copy.quotedText(page: 1, phrase: "arch   second")
        XCTAssertEqual(quote, "arch\nsecond")
        XCTAssertThrowsError(try PDFSource(data: sample(page: "/Trans << /S /Dissolve >>")))
    }

    func testLiteralQueriesAndPhysicalPageScope() async throws {
        let bytes = try quartz(["Café in autumn", "Café in autumn", ""])
        let source = try PDFSource(data: bytes)
        XCTAssertEqual(source.pageCount, 3)
        let quote = try await source.quotedText(page: 2, phrase: "Café")
        XCTAssertEqual(quote, "Café")
        let copy = try await source.highlight("autumn", page: 2)
        let doc = try XCTUnwrap(PDFDocument(data: copy))
        XCTAssertEqual((0..<3).map { doc.page(at: $0)?.annotations.count }, [0, 1, 0])
        for page in [0, 3, 4, Int.min, Int.max] {
            await rejects { _ = try await source.text(page: page) }
            await rejects { _ = try await source.highlight("Café", page: page) }
        }
        for invalid in ["", "\t \n", "café", "Cafe", "autumn.", String(repeating: "x", count: 257)] {
            await rejects { _ = try await source.highlight(invalid, page: 1) }
        }
    }

    func testRepeatedAndOverlappingMatchesFail() async throws {
        let source = try PDFSource(
            data: sample("BT /F1 14 Tf 40 250 Td (to   be) Tj 0 -24 Td (to be aaa) Tj ET"))
        for phrase in ["to be", "to\nbe", "aa"] {
            await rejects { _ = try await source.quotedText(page: 1, phrase: phrase) }
            await rejects { _ = try await source.highlight(phrase, page: 1) }
        }
    }

    func testResolvedActionsScriptsFormsAndAttachmentsAreRejected() {
        for field in [
            "/OpenAction 6 0 R", "/Open#41ction 6 0 R", "/AcroForm << /Fields [] >>",
            "/Names << /Java#53cript << /Names [(Start) 6 0 R] >> >>",
            "/Names << /EmbeddedFiles << /Names [(Appendix) 6 0 R] >> >>",
            "/Perms << /DocMDP 6 0 R >>", "/OCProperties << /OCGs [6 0 R] >>",
        ] {
            XCTAssertThrowsError(
                try PDFSource(
                    data: sample(catalog: field, extraObject: "<< /S /JavaScript /JS (noop) >>")))
        }
        for note in [
            "/Subtype /Link /A << /S /URI /URI (https://example.invalid/) >>",
            "/Subtype /Link /Dest [3 0 R /Fit]",
            "/Subtype /Widget /FT /Tx /AA << /F << /S /SubmitForm /F (file) >> >>",
            "/Subtype /FileAttachment /FS << /Type /Filespec /F (file) >>",
            "/Subtype /Highlight /A << /S /Launch /F (test) >>", "/Subtype /Redact",
            "/Subtype /Text /Contents (invisible)", "/Subtype /Highlight",
        ] {
            let extra = "<< /Type /Annot /Rect [40 240 140 265] \(note) >>"
            XCTAssertThrowsError(
                try PDFSource(data: sample(page: "/Annots [6 0 R]", extraObject: extra)))
        }
        XCTAssertThrowsError(try PDFSource(data: sample(page: "/AA << /O 6 0 R >>")))
        XCTAssertThrowsError(
            try PDFSource(data: sample(catalog: "/Aux 6 0 R", extraObject: "<< /S /Java#53cript >>")))
    }

    func testUnverifiableTextFailsClosed() throws {
        for command in [
            "", "0 0 20 20 re f", "3 Tr ", "1 g ", "0.98 g ", "0 0 20 20 re W n ",
            "1 0 0 1 900 0 cm ", "/Span << /ActualText (other) >> BDC ",
        ] {
            let program: String
            if command.isEmpty || command.hasSuffix("f") {
                program = command
            } else {
                program = command + Self.lines + (command.contains("BDC") ? " EMC" : "")
            }
            XCTAssertThrowsError(try PDFSource(data: sample(program)))
        }
        XCTAssertThrowsError(try PDFSource(data: sample(Self.lines + " 1 g 0 0 400 300 re f")))
        XCTAssertThrowsError(try PDFSource(data: sample(page: "/CropBox [0 0 200 100]")))
        XCTAssertThrowsError(try PDFSource(data: quartz([""])))
    }

    func testRasterScanWithOrWithoutUntrustedTextLayerIsUnsupported() throws {
        let bitmap = try XCTUnwrap(
            CGContext(
                data: nil, width: 64, height: 32, bitsPerComponent: 8,
                bytesPerRow: 64, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue))
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(CGRect(x: 4, y: 4, width: 56, height: 9))
        let image = try XCTUnwrap(bitmap.makeImage())
        for includeText in [false, true] {
            let data = NSMutableData()
            let sink = try XCTUnwrap(CGDataConsumer(data: data))
            var area = CGRect(x: 0, y: 0, width: 320, height: 160)
            let context = try XCTUnwrap(CGContext(consumer: sink, mediaBox: &area, nil))
            context.beginPDFPage(nil)
            context.draw(image, in: area)
            if includeText {
                let string = NSAttributedString(
                    string: "Separate layer", attributes: [.font: NSFont.systemFont(ofSize: 11)])
                context.textPosition = CGPoint(x: 40, y: 30)
                CTLineDraw(CTLineCreateWithAttributedString(string), context)
            }
            context.endPDFPage()
            context.closePDF()
            XCTAssertThrowsError(try PDFSource(data: data as Data))
        }
    }

    func testCancelledRequestReturnsNoCopy() async throws {
        let source = try PDFSource(data: sample())
        let task = Task { @MainActor in try await source.highlight("Northern", page: 1) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled markup produced a copy.")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let result = try await source.text(page: 1)
        XCTAssertEqual(result, "Northern arch\nsecond line")
    }

    func testEncryptionBoundsAndCorruption() throws {
        for password in ["fixture-user", ""] {
            let locked = try quartz(["Encrypted"], access: password)
            XCTAssertTrue(try XCTUnwrap(PDFDocument(data: locked)).isEncrypted)
            XCTAssertThrowsError(try PDFSource(data: locked))
        }
        XCTAssertThrowsError(try PDFSource(data: sample() + Data("trailing".utf8)))
        XCTAssertThrowsError(try PDFSource(data: sample().dropLast(5)))
        XCTAssertThrowsError(try PDFSource(data: Data(repeating: 0, count: PDFSource.maxBytes + 1)))
        XCTAssertThrowsError(try PDFSource(data: quartz(Array(repeating: "Line", count: 129))))
        XCTAssertThrowsError(try PDFSource(data: sample(page: "/UserUnit 1.5")))
        let oversized = String(repeating: "x", count: 131_073)
        XCTAssertThrowsError(
            try PDFSource(data: sample("BT /F1 14 Tf 40 250 Td (\(oversized)) Tj ET")))
    }
}
