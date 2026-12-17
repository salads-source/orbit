import AppKit
import PDFKit

/// A literal UTF-16 match with runs of whitespace folded to one space. Keep a
/// map back to the exact indices PDFKit needs, even across synthetic line breaks.
struct PDFQuote {
    let original: String
    let range: NSRange

    init(text: String, phrase: String) throws {
        guard phrase.utf16.count <= 256 else { throw PDFSourceError.phrase }
        let query = Self.fold(phrase).string
        guard !query.isEmpty else { throw PDFSourceError.phrase }
        let folded = Self.fold(text)
        let haystack = folded.string as NSString
        let hit = haystack.range(of: query, options: .literal)
        guard hit.location != NSNotFound else { throw PDFSourceError.missing }
        // Start one unit later, not at the end, so overlapping matches count.
        let tail = NSRange(location: hit.location + 1, length: haystack.length - hit.location - 1)
        guard haystack.range(of: query, options: .literal, range: tail).location == NSNotFound
        else { throw PDFSourceError.ambiguous }
        let start = folded.offsets[hit.location]
        let end = folded.offsets[NSMaxRange(hit) - 1] + 1
        range = NSRange(location: start, length: end - start)
        guard let indices = Range(range, in: text) else { throw PDFSourceError.missing }
        original = String(text[indices])
    }

    private static func fold(_ text: String) -> (string: String, offsets: [Int]) {
        var string = ""
        var offsets = [Int]()
        var position = 0
        var whitespace: Int?
        for character in text {
            let next = position + character.utf16.count
            if character.isWhitespace {
                if !string.isEmpty, whitespace == nil { whitespace = position }
            } else {
                if let index = whitespace {
                    string.append(" ")
                    offsets.append(index)
                    whitespace = nil
                }
                string.append(character)
                offsets.append(contentsOf: position..<next)
            }
            position = next
        }
        return (string, offsets)
    }
}

struct PDFPageRecord {
    let text: String
    let media, crop: CGRect
    let rotation: Int
    let marks: [[CGRect]]
    private let layout: [CGRect]

    init(_ page: PDFPage, original: CGPDFPage) throws {
        media = page.bounds(for: .mediaBox)
        crop = page.bounds(for: .cropBox)
        rotation = page.rotation
        guard rotation == original.rotationAngle, media == original.getBoxRect(.mediaBox),
            crop == original.getBoxRect(.cropBox), media.contains(crop),
            let dict = original.dictionary
        else { throw PDFSourceError.invalid }
        var notes: CGPDFArrayRef?
        CGPDFDictionaryGetArray(dict, "Annots", &notes)
        guard page.annotations.count == (notes.map(CGPDFArrayGetCount) ?? 0) else {
            throw PDFSourceError.unsupported
        }
        let visibleArea = crop
        marks = try page.annotations.map { try PDFMarkup.rectangles(of: $0, crop: visibleArea) }
        guard page.numberOfCharacters <= 32_768 else { throw PDFSourceError.limit }
        text = page.string ?? ""
        guard text.utf16.count == page.numberOfCharacters,
            !text.unicodeScalars.contains(where: {
                $0 == "\u{fffd}" || $0.properties.generalCategory == .format
                    || ($0.properties.generalCategory == .control && !$0.properties.isWhitespace)
            })
        else { throw PDFSourceError.invisible }
        if text.isEmpty {
            layout = []
        } else {
            guard
                let selection = page.selection(
                    for: NSRange(location: 0, length: page.numberOfCharacters))
            else { throw PDFSourceError.invisible }
            layout = selection.selectionsByLine().map { $0.bounds(for: page) }
            guard !layout.isEmpty else { throw PDFSourceError.invisible }
            try verifyInk(on: page, original: original)
        }
    }

    func matches(_ copy: Self, adding extra: [CGRect]?) -> Bool {
        let expected = marks + (extra.map { [$0] } ?? [])
        guard text.utf8.elementsEqual(copy.text.utf8), rotation == copy.rotation,
            media.near(copy.media), crop.near(copy.crop), expected.count == copy.marks.count,
            layout.count == copy.layout.count,
            zip(layout, copy.layout).allSatisfy({ $0.near($1) })
        else { return false }
        return zip(expected, copy.marks).allSatisfy { first, second in
            first.count == second.count && zip(first, second).allSatisfy { $0.near($1) }
        }
    }

    /// PDFKit can report selectable strings under later opaque drawing
    /// operations or outside a clip. Require contrast at each selected glyph,
    /// including after drawing highlights. No local raster escapes this call.
    private func verifyInk(on page: PDFPage, original: CGPDFPage) throws {
        let scale: CGFloat = 2
        let width = Int(ceil(crop.width * scale))
        let height = Int(ceil(crop.height * scale))
        var rectangles = [CGRect]()
        var pixelBudget = 24_000_000
        var index = 0
        for character in text {
            let range = NSRange(location: index, length: character.utf16.count)
            index = NSMaxRange(range)
            if character.isWhitespace { continue }
            if rectangles.count.isMultiple(of: 128) { try Task.checkCancellation() }
            // characterBounds(at:) and page.string disagree about synthetic
            // line breaks. A one-character selection checks the actual range.
            let bounds = try autoreleasepool {
                guard let selection = page.selection(for: range),
                    selection.string?.utf8.elementsEqual(character.utf8) == true
                else { throw PDFSourceError.invisible }
                return selection.bounds(for: page)
            }
            guard crop.contains(bounds), bounds.height >= 3, bounds.width >= 0.5 else {
                throw PDFSourceError.invisible
            }
            let rect = bounds.offsetBy(dx: -crop.minX, dy: -crop.minY)
                .applying(CGAffineTransform(scaleX: scale, y: scale)).integral
            guard rect.minX >= 0, rect.maxX <= CGFloat(width), rect.minY >= 0,
                rect.maxY <= CGFloat(height)
            else { throw PDFSourceError.invisible }
            pixelBudget -= Int(rect.width * rect.height)
            guard pixelBudget >= 0 else { throw PDFSourceError.limit }
            rectangles.append(rect)
        }
        var raster = [UInt8](repeating: 255, count: width * height)
        try raster.withUnsafeMutableBufferPointer { pixels in
            guard
                let context = CGContext(
                    data: pixels.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { throw PDFSourceError.invisible }
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -crop.minX, y: -crop.minY)
            context.drawPDFPage(original)
            for drawNotes in marks.isEmpty ? [false] : [false, true] {
                if drawNotes {
                    for note in page.annotations { note.draw(with: .cropBox, in: context) }
                }
                context.flush()
                for rect in rectangles {
                    var low = UInt8.max
                    var high = UInt8.min
                    for y in Int(rect.minY)..<Int(rect.maxY) {
                        let row = (height - 1 - y) * width
                        for x in Int(rect.minX)..<Int(rect.maxX) {
                            low = min(low, pixels[row + x])
                            high = max(high, pixels[row + x])
                        }
                        if Int(high) - Int(low) >= 48 { break }
                    }
                    guard Int(high) - Int(low) >= 48 else { throw PDFSourceError.invisible }
                }
            }
        }
    }
}

enum PDFMarkup {
    static func add(_ quote: PDFQuote, to bytes: Data, page number: Int, record: PDFPageRecord)
        throws -> (Data, [CGRect])
    {
        guard let document = PDFDocument(data: bytes), let page = document.page(at: number - 1),
            let selection = page.selection(for: quote.range),
            selection.string?.utf8.elementsEqual(quote.original.utf8) == true
        else { throw PDFSourceError.verification }
        let lines = selection.selectionsByLine().map { $0.bounds(for: page) }
        guard (1...64).contains(lines.count), record.marks.count < 64,
            lines.allSatisfy({ !$0.isEmpty && record.crop.contains($0) })
        else { throw PDFSourceError.verification }
        for line in lines {
            guard !record.marks.joined().contains(where: { $0.intersects(line) }) else {
                throw PDFSourceError.overlap
            }
        }
        let bounds = lines.reduce(CGRect.null) { $0.union($1) }
        let note = PDFAnnotation(bounds: bounds, forType: .highlight, withProperties: nil)
        note.color = NSColor(srgbRed: 1, green: 0.85, blue: 0.22, alpha: 0.45)
        note.shouldDisplay = true
        note.shouldPrint = true
        note.quadrilateralPoints = lines.flatMap { rect in
            let box = rect.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
            return points(box).map { NSValue(point: $0) }
        }
        // PDFKit normally initializes /T from the macOS account name.
        note.userName = nil
        note.contents = nil
        page.addAnnotation(note)
        note.removeValue(forAnnotationKey: .textLabel)
        try Task.checkCancellation()
        guard let result = document.dataRepresentation() else { throw PDFSourceError.verification }
        return (result, lines)
    }

    static func rectangles(of note: PDFAnnotation, crop: CGRect) throws -> [CGRect] {
        guard note.type == "Highlight", note.shouldDisplay, note.shouldPrint, note.action == nil,
            note.userName == nil, note.contents == nil, crop.contains(note.bounds),
            let color = note.color.usingColorSpace(.sRGB),
            abs(color.redComponent - 1) < 0.005, abs(color.greenComponent - 0.85) < 0.005,
            abs(color.blueComponent - 0.22) < 0.005,
            let quads = note.quadrilateralPoints, (4...256).contains(quads.count),
            quads.count.isMultiple(of: 4)
        else { throw PDFSourceError.unsupported }
        var lines = [CGRect]()
        for offset in stride(from: 0, to: quads.count, by: 4) {
            let group = quads[offset..<(offset + 4)].map(\.pointValue)
            let box = CGRect(
                x: group[0].x, y: group[2].y, width: group[1].x - group[0].x,
                height: group[0].y - group[2].y)
            let line = box.offsetBy(dx: note.bounds.minX, dy: note.bounds.minY)
            guard !box.isEmpty, crop.contains(line),
                zip(group, points(box)).allSatisfy({
                    abs($0.x - $1.x) < 0.001 && abs($0.y - $1.y) < 0.001
                })
            else { throw PDFSourceError.unsupported }
            lines.append(line)
        }
        guard note.bounds.near(lines.reduce(.null) { $0.union($1) }) else {
            throw PDFSourceError.unsupported
        }
        return lines
    }

    /// PDF page space remains unrotated. PDFKit applies the page rotation to
    /// both the text and the annotation when displaying the result.
    private static func points(_ box: CGRect) -> [CGPoint] {
        [
            CGPoint(x: box.minX, y: box.maxY), CGPoint(x: box.maxX, y: box.maxY),
            CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY),
        ]
    }
}

extension CGRect {
    fileprivate func near(_ other: CGRect) -> Bool {
        abs(minX - other.minX) < 0.01 && abs(minY - other.minY) < 0.01
            && abs(maxX - other.maxX) < 0.01 && abs(maxY - other.maxY) < 0.01
    }
}
