import CoreGraphics
import Foundation
import PDFKit

enum PDFSourceError: LocalizedError {
    case invalid, limit, locked, unsupported, page, text, invisible, phrase, missing, ambiguous
    case overlap, verification

    var errorDescription: String? {
        switch self {
        case .invalid: "Choose a complete, readable PDF."
        case .limit: "This PDF exceeds the local size or complexity limit."
        case .locked: "Encrypted or restricted PDFs aren’t supported."
        case .unsupported:
            "Choose a plain text PDF without actions, forms, attachments or unsupported annotations."
        case .page: "Choose a page number in this PDF."
        case .text: "This page has no selectable text. Scans aren’t supported."
        case .invisible: "The selectable text couldn’t be verified against the visible page."
        case .phrase: "Choose a nonempty phrase of up to 256 characters."
        case .missing:
            "That exact phrase wasn’t found in the selected text. Check the spelling and case."
        case .ambiguous: "That phrase occurs more than once in the selected text. Select more words."
        case .overlap: "This phrase overlaps an existing highlight."
        case .verification: "The highlighted copy couldn’t be verified. The original is unchanged."
        }
    }
}

/// A local, immutable snapshot. Page numbers are one-based physical positions.
/// PDFKit objects and temporary renderings never cross the isolation boundary.
public actor PDFSource {
    public static let maxBytes = 8 * 1024 * 1024
    public nonisolated let pageCount: Int
    private let bytes: Data
    private let pages: [PDFPageRecord]

    public init(data: Data) throws {
        guard data.count <= Self.maxBytes else { throw PDFSourceError.limit }
        // Freeze the bytes even when supplied by a mapped/mutable data provider.
        let snapshot = data.withUnsafeBytes { Data($0) }
        let records = try Self.validate(snapshot)
        bytes = snapshot
        pages = records
        pageCount = records.count
    }

    /// Use this entry point from the UI to keep parsing off the main actor.
    public static func open(data: Data) async throws -> PDFSource {
        try PDFSource(data: data)
    }

    public func text(page: Int) throws -> String {
        try Task.checkCancellation()
        guard (1...pageCount).contains(page) else { throw PDFSourceError.page }
        let text = pages[page - 1].text
        guard text.contains(where: { !$0.isWhitespace }) else { throw PDFSourceError.text }
        return text
    }

    /// Return the original spelling and whitespace, including any line breaks.
    public func quotedText(page: Int, phrase: String) throws -> String {
        try PDFQuote(text: text(page: page), phrase: phrase).original
    }

    /// Return the entire requested range or fail. Never silently truncate a
    /// page or skip a page that cannot be verified.
    func evidence(in range: ClosedRange<Int>) throws -> String {
        var result = ""
        for number in range {
            let part = try text(page: number)
            if !result.isEmpty { result += "\n\n" }
            guard result.unicodeScalars.count + part.unicodeScalars.count <= 4096 else {
                throw PDFSourceError.limit
            }
            result += part
        }
        return result
    }

    /// Require one whole contiguous match on one physical page. A passage
    /// assembled from the end and start of different pages is invalid.
    func locate(_ phrase: String, in range: ClosedRange<Int>) throws -> Int {
        var found: Int?
        for number in range {
            do {
                _ = try quotedText(page: number, phrase: phrase)
                guard found == nil else { throw PDFSourceError.ambiguous }
                found = number
            } catch PDFSourceError.missing { continue }
        }
        guard let found else { throw PDFSourceError.missing }
        return found
    }

    /// Always modify a fresh in-memory copy. Re-open the returned bytes to
    /// continue working with them. No partially changed document is published.
    public func highlight(_ phrase: String, page: Int) throws -> Data {
        let quote = try PDFQuote(text: text(page: page), phrase: phrase)
        let (result, mark) = try PDFMarkup.add(quote, to: bytes, page: page, record: pages[page - 1])
        let checked = try Self.validate(result)
        guard checked.count == pageCount else { throw PDFSourceError.verification }
        for index in pages.indices {
            let extra = index == page - 1 ? mark : nil
            guard pages[index].matches(checked[index], adding: extra) else {
                throw PDFSourceError.verification
            }
        }
        try Task.checkCancellation()
        return result
    }

    private static func validate(_ data: Data) throws -> [PDFPageRecord] {
        try Task.checkCancellation()
        guard data.count <= maxBytes else { throw PDFSourceError.limit }
        guard data.starts(with: "%PDF-".utf8),
            data.reversed().drop(while: { [9, 10, 13, 32].contains($0) }).starts(with: "FOE%%".utf8),
            let provider = CGDataProvider(data: data as CFData),
            let source = CGPDFDocument(provider)
        else { throw PDFSourceError.invalid }
        guard !source.isEncrypted, source.isUnlocked, source.allowsCopying else {
            throw PDFSourceError.locked
        }
        guard (1...128).contains(source.numberOfPages) else { throw PDFSourceError.limit }
        try PDFStructure().check(source)
        guard let document = PDFDocument(data: data), !document.isEncrypted, !document.isLocked,
            document.allowsCopying, document.pageCount == source.numberOfPages
        else { throw PDFSourceError.invalid }
        var records = [PDFPageRecord]()
        var remainingCharacters = 256 * 1024
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            let record = try autoreleasepool {
                guard let page = document.page(at: index), let original = source.page(at: index + 1)
                else { throw PDFSourceError.invalid }
                return try PDFPageRecord(page, original: original)
            }
            remainingCharacters -= record.text.utf16.count
            guard remainingCharacters >= 0 else { throw PDFSourceError.limit }
            records.append(record)
        }
        guard records.contains(where: { $0.text.contains(where: { !$0.isWhitespace }) }) else {
            throw PDFSourceError.text
        }
        return records
    }
}

/// Inspect resolved PDF objects, including indirect and escaped names, before
/// passing the document to PDFKit. Text-only content streams form a deliberately
/// narrow subset. In particular, a link is an action even if never followed.
private final class PDFStructure {
    private static let forbiddenKeys: Set<String> = [
        "A", "AA", "OpenAction", "JS", "JavaScript", "AcroForm", "XFA", "URI", "Launch",
        "EmbeddedFiles", "EF", "AF", "FS", "RichMediaContent", "Collection", "Perms", "ByteRange",
        "Encrypt", "OC", "OCProperties", "ActualText", "Alt", "Mask", "SMask", "XObject",
        "UserUnit", "NeedsRendering", "PresSteps", "Sound", "Movie",
    ]
    private static let forbiddenNames: Set<String> = [
        "Action", "JavaScript", "Launch", "GoToR", "GoToE", "URI", "SubmitForm", "ImportData",
        "Filespec", "EmbeddedFile", "FileAttachment", "Widget", "Sig", "RichMedia", "OCG",
        "OCMD", "Redact", "Type3", "Image",
    ]
    private var dictionaries = Set<CGPDFDictionaryRef>()
    private var arrays = Set<CGPDFArrayRef>()
    private var remaining = 100_000

    func check(_ document: CGPDFDocument) throws {
        guard let root = document.catalog, visit(root, depth: 0) else {
            throw PDFSourceError.unsupported
        }
        var remainingArea: CGFloat = 80_000_000
        for index in 1...document.numberOfPages {
            try Task.checkCancellation()
            guard let page = document.page(at: index), let dict = page.dictionary,
                visit(dict, depth: 0), [0, 90, 180, 270].contains(page.rotationAngle)
            else { throw PDFSourceError.unsupported }
            for box in [CGPDFBox.mediaBox, .cropBox] {
                let rect = page.getBoxRect(box)
                guard (1...4096).contains(rect.width), (1...4096).contains(rect.height),
                    abs(rect.minX) <= 4096, abs(rect.minY) <= 4096,
                    rect.width * rect.height <= 3_000_000
                else { throw PDFSourceError.limit }
            }
            let crop = page.getBoxRect(.cropBox)
            remainingArea -= crop.width * crop.height
            guard remainingArea >= 0 else { throw PDFSourceError.limit }
            try checkPage(page, dict)
        }
    }

    private func visit(_ dictionary: CGPDFDictionaryRef, depth: Int) -> Bool {
        guard depth <= 48 else { return false }
        guard dictionaries.insert(dictionary).inserted else { return true }
        var accepted = true
        CGPDFDictionaryApplyBlock(
            dictionary,
            { key, value, _ in
                let name = String(cString: key)
                // Some ordinary PDF producers include an empty /Trans by
                // default. Never accept an actual transition or its settings.
                if name == "Trans" {
                    var properties: CGPDFDictionaryRef?
                    accepted =
                        CGPDFObjectGetValue(value, .dictionary, &properties)
                        && properties.map(CGPDFDictionaryGetCount) == 0
                    return accepted
                }
                accepted =
                    !Self.forbiddenKeys.contains(name)
                    && (name != "F" || CGPDFObjectGetType(value) == .integer)
                    && self.visitObject(value, depth: depth + 1)
                return accepted
            }, nil)
        return accepted
    }

    private func visitObject(_ object: CGPDFObjectRef, depth: Int) -> Bool {
        remaining -= 1
        guard remaining >= 0, depth <= 48 else { return false }
        switch CGPDFObjectGetType(object) {
        case .dictionary:
            var item: CGPDFDictionaryRef?
            guard CGPDFObjectGetValue(object, .dictionary, &item), let item else { return false }
            return visit(item, depth: depth)
        case .stream:
            var item: CGPDFStreamRef?
            guard CGPDFObjectGetValue(object, .stream, &item), let item,
                let info = CGPDFStreamGetDictionary(item)
            else { return false }
            return visit(info, depth: depth)
        case .array:
            var array: CGPDFArrayRef?
            guard CGPDFObjectGetValue(object, .array, &array), let array else { return false }
            guard arrays.insert(array).inserted else { return true }
            for index in 0..<CGPDFArrayGetCount(array) {
                var value: CGPDFObjectRef?
                guard CGPDFArrayGetObject(array, index, &value), let value,
                    visitObject(value, depth: depth + 1)
                else { return false }
            }
            return true
        case .name:
            var value: UnsafePointer<CChar>?
            guard CGPDFObjectGetValue(object, .name, &value), let value else { return false }
            return !Self.forbiddenNames.contains(String(cString: value))
        case .null, .integer, .real, .boolean, .string: return true
        @unknown default: return false
        }
    }

    private func checkPage(_ page: CGPDFPage, _ dictionary: CGPDFDictionaryRef) throws {
        let stream = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(stream) }
        try scan(stream, appearance: false)
        var entry: CGPDFObjectRef?
        guard CGPDFDictionaryGetObject(dictionary, "Annots", &entry) else { return }
        var annotations: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dictionary, "Annots", &annotations), let annotations,
            CGPDFArrayGetCount(annotations) <= 64
        else { throw PDFSourceError.unsupported }
        for index in 0..<CGPDFArrayGetCount(annotations) {
            var note, appearance, resources: CGPDFDictionaryRef?
            var normal: CGPDFStreamRef?
            var subtype, drawingType: UnsafePointer<CChar>?
            var flags: CGPDFInteger = 0
            guard CGPDFArrayGetDictionary(annotations, index, &note), let note,
                CGPDFDictionaryGetName(note, "Subtype", &subtype), let subtype,
                String(cString: subtype) == "Highlight",
                CGPDFDictionaryGetInteger(note, "F", &flags), flags == 4,
                CGPDFDictionaryGetDictionary(note, "AP", &appearance), let appearance,
                CGPDFDictionaryGetCount(appearance) == 1,
                CGPDFDictionaryGetStream(appearance, "N", &normal), let normal,
                let info = CGPDFStreamGetDictionary(normal),
                CGPDFDictionaryGetName(info, "Subtype", &drawingType), let drawingType,
                String(cString: drawingType) == "Form",
                CGPDFDictionaryGetDictionary(info, "Resources", &resources), let resources
            else { throw PDFSourceError.unsupported }
            let drawing = CGPDFContentStreamCreateWithStream(normal, resources, stream)
            defer { CGPDFContentStreamRelease(drawing) }
            try scan(drawing, appearance: true)
        }
    }

    /// The parser decodes compressed streams. Unknown graphics states, invisible
    /// text, marked substitutions, inline images and nested drawing programs
    /// must not supply a second, unverified interpretation of the page.
    private func scan(_ stream: CGPDFContentStreamRef, appearance: Bool) throws {
        guard let table = CGPDFOperatorTableCreate() else { throw PDFSourceError.invalid }
        defer { CGPDFOperatorTableRelease(table) }
        let denied =
            ["Do", "BI", "BDC", "DP", "sh"]
            + (appearance ? ["BT", "Tj", "TJ", "'", "\""] : ["gs"])
        // Bound decoded text operands before PDFKit lays out a potentially
        // highly compressed text stream. The extracted text has its own limit.
        var remaining = 4 * 32_768
        if !appearance {
            for operation in ["Tj", "'", "\""] {
                CGPDFOperatorTableSetCallback(table, operation) { scanner, state in
                    guard let budget = state?.assumingMemoryBound(to: Int.self), budget.pointee >= 0
                    else { return }
                    var text: CGPDFStringRef?
                    guard CGPDFScannerPopString(scanner, &text), let text else {
                        budget.pointee = -1
                        return
                    }
                    budget.pointee -= CGPDFStringGetLength(text)
                }
            }
            CGPDFOperatorTableSetCallback(table, "TJ") { scanner, state in
                guard let budget = state?.assumingMemoryBound(to: Int.self), budget.pointee >= 0
                else { return }
                var items: CGPDFArrayRef?
                guard CGPDFScannerPopArray(scanner, &items), let items,
                    CGPDFArrayGetCount(items) <= 65_536
                else {
                    budget.pointee = -1
                    return
                }
                for index in 0..<CGPDFArrayGetCount(items) {
                    var text: CGPDFStringRef?
                    if CGPDFArrayGetString(items, index, &text), let text {
                        budget.pointee -= CGPDFStringGetLength(text)
                        if budget.pointee < 0 { return }
                    }
                }
            }
        }
        for operation in denied {
            CGPDFOperatorTableSetCallback(table, operation) { _, state in
                state?.assumingMemoryBound(to: Int.self).pointee = -1
            }
        }
        CGPDFOperatorTableSetCallback(table, "Tr") { scanner, state in
            var mode: CGPDFInteger = 0
            if !CGPDFScannerPopInteger(scanner, &mode) || mode != 0 {
                state?.assumingMemoryBound(to: Int.self).pointee = -1
            }
        }
        let scanned = withUnsafeMutablePointer(to: &remaining) { status in
            let scanner = CGPDFScannerCreate(stream, table, status)
            defer { CGPDFScannerRelease(scanner) }
            return CGPDFScannerScan(scanner)
        }
        guard scanned, remaining >= 0 else { throw PDFSourceError.unsupported }
    }
}
