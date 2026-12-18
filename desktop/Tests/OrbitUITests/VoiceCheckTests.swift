import ApplicationServices
import XCTest

@testable import OrbitUI

@MainActor final class VoiceCheckTests: XCTestCase {
    private let files = FileManager.default

    private func create(_ url: URL, data: Data) throws {
        guard files.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
    }

    private func makeDirectory(_ url: URL) throws {
        try files.createDirectory(
            at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    /// The synthetic bundle and tiny weights marker are never executed or decoded.
    private func trial(
        sample: Data = Data("Test input".utf8),
        _ exercise: (VoiceCheckLocation, URL) async throws -> Void
    ) async throws {
        let root = files.temporaryDirectory.appending(
            path: "orbit-qa-\(UUID())", directoryHint: .isDirectory)
        try makeDirectory(root)
        defer { try? files.removeItem(at: root) }
        let build = root.appending(path: "build", directoryHint: .isDirectory)
        let app = build.appending(path: "Example.app", directoryHint: .isDirectory)
        try makeDirectory(build)
        try makeDirectory(app)
        let location = try XCTUnwrap(VoiceCheckLocation(bundle: app, id: UUID().uuidString))
        try makeDirectory(location.folder)
        defer { try? files.removeItem(at: location.folder) }
        let weights = location.folder.appending(path: "weights", directoryHint: .isDirectory)
        try makeDirectory(weights)
        try create(weights.appending(path: "ggml-base.en.bin"), data: Data([1]))
        try create(location.folder.appending(path: "sample.txt"), data: sample)
        try await exercise(location, root)
    }

    private func reject(_ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Unsafe trial input was accepted.")
        } catch {}
    }

    func testCanonicalUserTempAndOneShotClaim() async throws {
        try await trial { location, _ in
            let parent = location.folder.deletingLastPathComponent().path
            let temporary = files.temporaryDirectory.path
            XCTAssertEqual(parent, temporary.hasPrefix("/var/") ? "/private" + temporary : temporary)
            XCTAssertTrue(location.folder.lastPathComponent.hasPrefix("voice-check-"))
            let check = try await location.claim()
            check.mark("setup")
            let text = try await check.readSample()
            XCTAssertEqual(text, "Test input")
            check.mark("done")
            let phase = location.folder.appending(path: "phase")
            XCTAssertEqual(try String(contentsOf: phase, encoding: .utf8), "done\n")
            await reject { _ = try await location.claim() }
            XCTAssertEqual(try String(contentsOf: phase, encoding: .utf8), "done\n")
        }
    }

    func testOnlyCanonicalIDsAndDirectBuildProducts() throws {
        let id = "54BA5B1B-74EE-420D-9C67-35C4B368D89A"
        let bundle = URL(filePath: "/var/folders/qa/build/Example.app", directoryHint: .isDirectory)
        XCTAssertEqual(VoiceCheckLocation(bundle: bundle, id: id)?.bundle.path, "/private" + bundle.path)
        for token in ["", "../" + id, id.lowercased(), id + "/sample.txt", id + " "] {
            XCTAssertNil(VoiceCheckLocation(bundle: bundle, id: token))
        }
        for path in [
            "/Applications/Test.app", "/build/x/Test.app", "/build/Test", "/build-old/Test.app",
        ] {
            XCTAssertNil(
                VoiceCheckLocation(bundle: URL(filePath: path, directoryHint: .isDirectory), id: id))
        }
    }

    func testRefuseSymlinksHardLinksAndOldOutputBeforeOpening() async throws {
        for leaf in ["sample.txt", "weights", "weights/ggml-base.en.bin", "", "app", "build"] {
            try await trial { location, root in
                let path =
                    switch leaf {
                    case "app": location.bundle
                    case "build": location.bundle.deletingLastPathComponent()
                    case "": location.folder
                    default: location.folder.appending(path: leaf)
                    }
                let target = root.appending(path: "other")
                try files.moveItem(at: path, to: target)
                try files.createSymbolicLink(at: path, withDestinationURL: target)
                await reject { _ = try await location.claim() }
            }
        }
        for name in ["phase", "result.mp4"] {
            try await trial { location, root in
                let path = location.folder.appending(path: name)
                try files.createSymbolicLink(
                    at: path, withDestinationURL: root.appending(path: "missing"))
                await reject { _ = try await location.claim() }
                XCTAssertFalse(files.fileExists(atPath: root.appending(path: "missing").path))
            }
        }
        try await trial { location, root in
            try files.linkItem(
                at: location.folder.appending(path: "sample.txt"), to: root.appending(path: "other"))
            await reject { _ = try await location.claim() }
        }
    }

    func testRejectIncompleteInputAndMovedOrReplacedResources() async throws {
        for data in [Data(), Data(repeating: 65, count: 161), Data([0xFF, 0xFE])] {
            try await trial(sample: data) { location, _ in
                await reject { _ = try await location.claim().readSample() }
            }
        }
        for leaf in ["sample.txt", "weights/ggml-base.en.bin", "phase", ""] {
            try await trial { location, root in
                let folder = location.folder
                let check = try await location.claim()
                let path = leaf.isEmpty ? folder : folder.appending(path: leaf)
                let moved = root.appending(path: "moved")
                try files.moveItem(at: path, to: moved)
                try files.copyItem(at: moved, to: path)
                await reject { _ = try await check.readSample() }
                await reject { try await check.validate() }
            }
        }
    }

    func testCancelledReadDiscardsInput() async throws {
        try await trial { location, _ in
            let check = try await location.claim()
            let task = Task { try await check.readSample() }
            task.cancel()
            do {
                _ = try await task.value
                XCTFail("A cancelled voice check returned an instruction.")
            } catch is CancellationError {}
        }
    }

    func testCancellationReturnsWhileSyntheticOpenIsBlocked() async throws {
        let gate = DispatchSemaphore(value: 0)
        let exited = DispatchSemaphore(value: 0)
        let (entered, signal) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            try await voiceCheckIO {
                signal.yield(Thread.isMainThread)
                signal.finish()
                _ = gate.wait(timeout: .now() + 3)
                exited.signal()
                return "late synthetic input"
            }
        }
        defer { gate.signal() }
        var events = entered.makeAsyncIterator()
        let onMainThread = await events.next()
        XCTAssertEqual(onMainThread, false)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Late input was accepted.")
        } catch is CancellationError {}
        XCTAssertEqual(exited.wait(timeout: .now()), .timedOut, "The UI waited for the blocked open.")
    }

    func testOnlyOneNamedRecordingCanReachReview() async throws {
        for (title, artist) in [("North Wind", "Amber Sky"), ("Lagoon", "Blue Amber")] {
            let prompt = "Open Spotify and play \(title) by \(artist)"
            let expected = try VoiceCheck.validate(prompt)
            XCTAssertEqual(expected.title, title)
            XCTAssertEqual(expected.artist, artist)
            let entry = try VoiceCheck.validate(prompt.lowercased() + ".", against: expected)
            XCTAssertEqual(entry.service, .spotify)
            for other in [
                "Launch Notes", "Open Spotify", "Play \(title) on Spotify",
                "Play \(title) by another artist on Spotify", "Play a cover by \(artist) on Spotify",
                "Open Music and play \(title) by \(artist)", "\(prompt) then do something else",
                "\(prompt)\n", "\(prompt); open mail",
            ] {
                XCTAssertThrowsError(try VoiceCheck.validate(other, against: expected))
            }
        }
    }

    func testPartialTreeIsNeverAResult() async {
        XCTAssertTrue(SpotifySurface.transient(.cannotComplete))
        XCTAssertTrue(SpotifySurface.transient(.invalidUIElement))
        XCTAssertFalse(SpotifySurface.transient(.success))
        XCTAssertFalse(SpotifySurface.transient(.apiDisabled))
        XCTAssertFalse(SpotifySurface.transient(.actionUnsupported))
        XCTAssertFalse(SpotifySurface.transient(.attributeUnsupported))
    }
}
