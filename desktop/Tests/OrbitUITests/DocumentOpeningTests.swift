import AppKit
import ApplicationServices
import Darwin
import ImageIO
import OrbitCore
import UniformTypeIdentifiers
import XCTest

@testable import OrbitUI

enum DocumentFixtures {
    static func root() throws -> URL {
        // Numeric UUID fragments occasionally resemble a phone number. Keep
        // the random path alphabetic while exercising real privacy filtering.
        let alphabet = Array("abcdefghijklmnop")
        let token = String(UUID().uuidString.compactMap { $0.hexDigitValue.map { alphabet[$0] } })
        let folder = URL(filePath: "/private/tmp/orbit-doc-\(token)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return folder
    }

    static func pdf(_ url: URL) throws {
        var box = CGRect(x: 0, y: 0, width: 220, height: 140)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 0.15, green: 0.48, blue: 0.48, alpha: 1))
        context.fillEllipse(in: box.insetBy(dx: 68, dy: 28))
        context.endPDFPage()
        context.closePDF()
    }

    static func image(_ url: URL, type: UTType = .png) throws {
        let context = try XCTUnwrap(
            CGContext(
                data: nil, width: 20, height: 20, bitsPerComponent: 8, bytesPerRow: 80,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        )
        context.fill(CGRect(x: 3, y: 3, width: 14, height: 14))
        let image = try XCTUnwrap(context.makeImage())
        let target = try XCTUnwrap(
            CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(target))
    }

    static func match(_ url: URL, relative: String? = nil) throws -> FileMatch {
        var info = stat()
        guard fstatat(AT_FDCWD, url.path, &info, 0) == 0 else { throw DocumentFolder.stale }
        return FileMatch(
            relative: relative ?? url.lastPathComponent, size: info.st_size,
            modified: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9,
            stamp: String(repeating: "1", count: 64))
    }
}

final class DocumentOpeningTests: XCTestCase {
    func testExplicitNamesPreviewPhrasingAndChoice() throws {
        for (text, name) in [
            ("Open report.pdf in Preview", "report.pdf"),
            ("open the document Cabin.pdf in Preview", "Cabin.pdf"),
            ("Find my PDF called Aurora and open it in Preview", "Aurora"),
            ("Find the document Cabin.pdf and open it with Preview", "Cabin.pdf"),
            ("Find Cabin.pdf and then open it in Preview", "Cabin.pdf"),
            ("Open Document Checklist.pdf in Preview", "Document Checklist.pdf"),
            ("Hey Orbit, could you please open Preview and open report.pdf?", "report.pdf"),
            ("In Preview, open the PDF called June Sales", "June Sales"),
            ("Open the PDF called “June Sales” with Preview.", "June Sales"),
            ("Open Preview, then open June Sales dot PDF", "June Sales.PDF"),
            ("Open a document in Preview", ""),
            ("open the file named 'invoice.png' in Apple Preview", "invoice.png"),
            ("open IMG_0123.JPG", "IMG_0123.JPG"),
            ("open a TIFF named Hall", "Hall"),
        ] {
            let request = try XCTUnwrap(DocumentOpeningRequest.parse(text), text)
            XCTAssertEqual(request.application, .preview, text)
            XCTAssertEqual(request.search.words, name, text)
        }
        let exact = try XCTUnwrap(
            DocumentOpeningRequest.parse("Open the PDF called June Sales with Preview"))
        XCTAssertTrue(exact.matchesExactly("Inside/JUNE SALES.PDF"))
        XCTAssertFalse(exact.matchesExactly("June Sales Overview.pdf"))
        XCTAssertFalse(exact.matchesExactly("June Sales.png"))
        XCTAssertFalse(exact.matchesExactly("Last June Sales.pdf"))
        let generic = try XCTUnwrap(DocumentOpeningRequest.parse("Open an image in Preview"))
        XCTAssertTrue(generic.search.extensions.contains("jpeg"))
        XCTAssertFalse(generic.search.extensions.contains("pdf"))
        XCTAssertFalse(generic.matchesExactly("Invoice.jpg"))
    }

    func testTextEditPhrasesAreRestrictedToPlainText() throws {
        for (text, name) in [
            ("Open my Record.txt in TextEdit", "Record.txt"),
            ("Open up my Record.txt in TextEdit", "Record.txt"),
            ("Open the document Record.txt in TextEdit", "Record.txt"),
            (
                "Find the file named 'Meeting Minutes.text' and open it in Text Edit",
                "Meeting Minutes.text"
            ),
            ("Open TextEdit and open the plain text document titled Labour", "Labour"),
            ("Open my text file named “Café” in TextEdit", "Café"),
            ("Hey Orbit, open Notes dot txt with TextEdit", "Notes.txt"),
            ("Open a text document in TextEdit", ""),
            ("Open a plain text file", ""),
            ("Open Notes.TXT", "Notes.TXT"),
        ] {
            let request = try XCTUnwrap(DocumentOpeningRequest.parse(text), text)
            XCTAssertEqual(request.application, .textEdit, text)
            XCTAssertEqual(request.search.words, name, text)
            XCTAssertTrue(Set(request.search.extensions).isSubset(of: ["txt", "text"]))
            XCTAssertFalse(request.matchesExactly("Notes.pdf"))
        }
    }

    func testOtherCommandsAreUntouchedAndSuspiciousDocumentRequestsFailClosed() throws {
        for command in [
            "Open Preview", "Launch Preview", "Open TextEdit", "Open Mail", "Open example.org",
            "Find the document Record.txt", "Locate a PDF", "Open Spotify and play a song",
            "Open https://sample.org/report.pdf", "summarise this document", "Play music",
        ] {
            XCTAssertNil(try DocumentOpeningRequest.parse(command), command)
        }
        for bad in [
            "Open ../report.pdf in Preview", "Open https://sample.org/file.pdf in Preview",
            "Open report.pdf and email it in Preview", "Open the PDF called ../../Invoices",
            "Open report.pdf in Safari", "Open Preview and open Run.command",
            "Open Run.app in Preview", "Open file.svg in Preview", "Open report.pdf; open Mail",
            "Open report.pdf and then open Mail", "Open .hidden.pdf", "Open something.app.pdf",
            "Open 1.pdf\nOpen 2.pdf", "Open the PDF called record.png in Preview",
            "Open report.pdf in TextEdit", "Open report.txt in Preview",
            "Open TextEdit and open Report.pdf in Preview", "Open run.sh in TextEdit",
            "Open my App.app/Contents/Info.txt in TextEdit", "Open ../Record.txt",
            "Open script.command.txt in TextEdit", "Open script.scpt with TextEdit",
            "Open Memo.rtf in TextEdit", "Open secrets.txt with Mail",
            "Find report.pdf and open it in Preview and email it to me",
            "Open my document Draft.rtf", "Open a file called Record",
            "Open file:///tmp/Private.rtf", "Open ./Details.md", "Open run.command",
            "Open my draft in TextEdit and email it", "Find my document and open it in Mail",
        ] {
            XCTAssertThrowsError(try DocumentOpeningRequest.parse(bad), bad)
        }
    }

    func testTextEditRejectsRichBinaryOversizedExecutableAndChangedDocuments() throws {
        let fm = FileManager.default
        let root = try DocumentFixtures.root()
        defer { try? fm.removeItem(at: root) }
        let folder = try DocumentFolder(root)
        let url = root.appending(path: "Document.txt")
        func checked() throws -> DocumentOpeningFile {
            try DocumentOpeningFile(
                folder: folder, match: DocumentFixtures.match(url), application: .textEdit)
        }
        try Data("Plain text in UTF-8.\nCafé\t資料".utf8).write(to: url)
        let safe = try checked()
        XCTAssertEqual(safe.application, .textEdit)
        try safe.validate()
        XCTAssertThrowsError(try DocumentOpeningFile(folder: folder, match: DocumentFixtures.match(url)))
        try Data("Replacement text".utf8).write(to: url, options: .atomic)
        XCTAssertThrowsError(try safe.validate())
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        XCTAssertThrowsError(try checked())
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        for bytes in [
            Data(), Data([0xFF, 0xFF]), Data([0x00, 0x01]), Data("#!/bin/sh\nexit".utf8),
            Data(#"{\rtf1 text}"#.utf8), Data(" <html>not plain</html>".utf8),
            Data("tell application \"Finder\"".utf8), Data(repeating: 65, count: 16_385),
        ] {
            try bytes.write(to: url)
            XCTAssertThrowsError(try checked())
        }
        try Data(repeating: 65, count: 16_384).write(to: url)
        try checked().validate()
    }

    func testFileReferenceRequiresSignatureTypeAndCurrentIdentity() throws {
        let fm = FileManager.default
        let folder = try DocumentFixtures.root()
        defer { try? fm.removeItem(at: folder) }
        let grant = try DocumentFolder(folder)
        let file = folder.appending(path: "Report.pdf")
        try DocumentFixtures.pdf(file)
        let match = try DocumentFixtures.match(file)
        let opened = try DocumentOpeningFile(folder: grant, match: match)
        try opened.validate()
        try fm.moveItem(at: file, to: folder.appending(path: "Archived.pdf"))
        try DocumentFixtures.pdf(file)
        XCTAssertThrowsError(try opened.validate())
        try Data("not a real PDF".utf8).write(to: file)
        XCTAssertThrowsError(try DocumentOpeningFile(folder: grant, match: DocumentFixtures.match(file)))
        for (name, type) in [
            ("North.png", UTType.png), ("South.JPG", .jpeg), ("Map.tiff", .tiff), ("Sky.gif", .gif),
        ] {
            let image = folder.appending(path: name)
            try DocumentFixtures.image(image, type: type)
            try DocumentOpeningFile(folder: grant, match: DocumentFixtures.match(image)).validate()
        }
    }

    func testNoSymlinkTraversalExecutableOrDuplicateInodes() throws {
        let fm = FileManager.default
        let folder = try DocumentFixtures.root()
        defer { try? fm.removeItem(at: folder) }
        let grant = try DocumentFolder(folder)
        let file = folder.appending(path: "Shapes.pdf")
        try DocumentFixtures.pdf(file)
        for bad in [
            "/Shapes.pdf", "../Shapes.pdf", "xx/../Shapes.pdf", ".hidden/Shapes.pdf", "run.app.pdf",
            "Editor.app/Contents/Shapes.pdf",
        ] {
            XCTAssertThrowsError(try grant.file(DocumentFixtures.match(file, relative: bad)))
        }
        let alias = folder.appending(path: "Alias.pdf")
        try fm.createSymbolicLink(at: alias, withDestinationURL: file)
        XCTAssertThrowsError(
            try DocumentOpeningFile(folder: grant, match: DocumentFixtures.match(alias)))
        let directory = folder.appending(path: "Indirect")
        try fm.createSymbolicLink(at: directory, withDestinationURL: folder)
        XCTAssertThrowsError(try DocumentFolder(directory))
        let package = folder.appending(path: "Program.app/Contents")
        try fm.createDirectory(at: package, withIntermediateDirectories: true)
        XCTAssertThrowsError(try DocumentFolder(package))
        XCTAssertThrowsError(
            try DocumentOpeningFile(
                folder: grant, match: DocumentFixtures.match(file, relative: "Indirect/Shapes.pdf")))
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        XCTAssertThrowsError(try DocumentOpeningFile(folder: grant, match: DocumentFixtures.match(file)))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try fm.linkItem(at: file, to: folder.appending(path: "Other.pdf"))
        XCTAssertThrowsError(try DocumentOpeningFile(folder: grant, match: DocumentFixtures.match(file)))
    }

    #if DEBUG
        @MainActor func testIsolatedPreviewOptIn() async throws {
            guard ProcessInfo.processInfo.environment["ORBIT_PREVIEW_TEST"] == "isolated" else {
                throw XCTSkip("Explicit isolated Preview launch only.")
            }
            guard AXIsProcessTrusted() else {
                throw XCTSkip("No existing Accessibility permission for verification. No launch.")
            }
            let bundle = DocumentOpeningPreview.bundle
            guard NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty else {
                throw XCTSkip("Preview was already running. No launch.")
            }
            let app = try CommandEnvironment.app(at: DocumentOpeningPreview.url)
            guard app.pid == nil else { throw XCTSkip("Preview started elsewhere. No launch.") }
            let folder = try DocumentFixtures.root()
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appending(path: "OrbitShapes.pdf")
            try DocumentFixtures.pdf(url)
            let file = try DocumentOpeningFile(
                folder: DocumentFolder(folder), match: DocumentFixtures.match(url))
            let start = Date()
            let pid = try await DocumentOpeningPreview.send(file, app: app, isolatedTest: true)
            let process = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
            guard process.bundleIdentifier == bundle, process.bundleURL?.path == app.url.path,
                let launched = process.launchDate, launched >= start.addingTimeInterval(-1)
            else {
                XCTFail("Unable to prove process ownership. Left Preview untouched.")
                return
            }
            for _ in 0..<24 {
                if DocumentOpeningPreview.confirms(pid: pid, file: file) { break }
                try await Task.sleep(for: .milliseconds(125))
            }
            var count = 0
            let application = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(application, 0.25)
            guard !process.isTerminated, !process.isActive,
                AXUIElementGetAttributeValueCount(application, kAXWindowsAttribute as CFString, &count)
                    == .success,
                count == 1, DocumentOpeningPreview.confirms(pid: pid, file: file)
            else {
                XCTFail("Could not confirm a single inactive fixture window. Left Preview running.")
                return
            }
            XCTAssertTrue(process.terminate())
            for _ in 0..<20 where !process.isTerminated { try await Task.sleep(for: .milliseconds(100)) }
            XCTAssertTrue(process.isTerminated)
        }
    #endif
}
