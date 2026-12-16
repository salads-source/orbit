import XCTest

@testable import OrbitWhisper

private struct CancellableDownload: ModelTransport {
    func fetch(_ model: SpeechModel, progress: @escaping @Sendable (Int64) -> Void) async throws -> URL {
        progress(1)
        try await Task.sleep(for: .seconds(20))
        throw WhisperError.download
    }
}

private struct ResetDuringDownload: ModelTransport {
    let workspace: TemporaryWorkspace

    func fetch(_ model: SpeechModel, progress: @escaping @Sendable (Int64) -> Void) async throws -> URL {
        try workspace.files.removeAll()
        return try await workspace.syntheticDownload().fetch(model, progress: progress)
    }
}

final class ModelTests: XCTestCase, @unchecked Sendable {
    func testResetCancelsPendingInstallsAndPreservesOtherFiles() async throws {
        let workspace = try TemporaryWorkspace()
        defer { workspace.clean() }
        let files = workspace.files
        try files.removeAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.directory.path))
        let model = workspace.model
        let catalog = try SpeechModel.lookup("tiny.en")
        try await files.install(model, using: workspace.syntheticDownload()) { _ in }
        try workspace.data.write(to: files.location(catalog))
        try files.removeAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.location(catalog).path))
        XCTAssertEqual(try Data(contentsOf: files.location(model)), workspace.data)
        try files.remove(model)
        do {
            try await files.install(model, using: ResetDuringDownload(workspace: workspace)) { _ in }
            XCTFail("Installed weights after a reset")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.location(model).path))
    }

    func testDownloadsRequireAnExistingPrivateApplicationRoot() async throws {
        let workspace = try TemporaryWorkspace()
        defer { workspace.clean() }
        let missing = workspace.root.appending(path: "NoRoot")
        let indirect = ModelFiles(directory: missing.appending(path: "Models"))
        do {
            try await indirect.install(workspace.model, using: workspace.syntheticDownload()) { _ in }
            XCTFail("Created a missing application data root")
        } catch WhisperError.storage {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: workspace.root.path)
        do {
            try await workspace.files.install(workspace.model, using: workspace.syntheticDownload()) {
                _ in
            }
            XCTFail("Accepted a non-private application data root")
        } catch WhisperError.storage {}
        do {
            try await Whisper.preflight(model: "../../model")
            XCTFail("Accepted an unknown model path")
        } catch WhisperError.unknownModel {}
    }

    func testModelDownloadProgressVerificationAndRemoval() async throws {
        let workspace = try TemporaryWorkspace()
        defer { workspace.clean() }
        let files = workspace.files
        let model = workspace.model
        let download = workspace.syntheticDownload()
        let updates = Samples()
        let original = await files.status(model)
        XCTAssertEqual(original, .missing)
        try await files.install(model, using: download) { updates.add($0) }
        XCTAssertEqual(updates.values, [model.bytes / 2, model.bytes])
        let location = try await files.verified(model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: download.url.path))
        XCTAssertEqual(try Data(contentsOf: location), workspace.data)
        let attributes = try FileManager.default.attributesOfItem(atPath: location.path)
        XCTAssertEqual(attributes[.posixPermissions] as? UInt16, 0o600)
        let ready = await files.status(model)
        XCTAssertEqual(ready, .installed)
        try files.remove(model)
        let after = await files.status(model)
        XCTAssertEqual(after, .missing)
    }

    func testRejectsCorruptWeightsAndRefusesToReplaceSubsequentChanges() async throws {
        let workspace = try TemporaryWorkspace()
        defer { workspace.clean() }
        let files = workspace.files
        let model = workspace.model
        for data in [
            Data(), Data(repeating: 0, count: workspace.data.count), workspace.data + Data([7]),
        ] {
            let download = workspace.syntheticDownload(data)
            do {
                try await files.install(model, using: download) { _ in }
                XCTFail("Installed invalid weights")
            } catch WhisperError.invalidModel {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: download.url.path))
        }
        try await files.install(model, using: workspace.syntheticDownload()) { _ in }
        let changed = Data("Changed after the download".utf8)
        try changed.write(to: files.location(model))
        let state = await files.status(model)
        XCTAssertEqual(state, .damaged)
        do {
            try await files.install(model, using: workspace.syntheticDownload()) { _ in }
            XCTFail("Overwrote an existing model")
        } catch WhisperError.storage {}
        XCTAssertEqual(try Data(contentsOf: files.location(model)), changed)
    }

    func testFilesSymlinksAndDestinationDirectories() async throws {
        let workspace = try TemporaryWorkspace()
        defer { workspace.clean() }
        let original = workspace.root.appending(path: "original")
        let files = workspace.files
        let model = workspace.model
        try workspace.data.write(to: original)
        let manager = FileManager.default
        try manager.createDirectory(
            at: files.directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try manager.createSymbolicLink(at: files.location(model), withDestinationURL: original)
        let linked = await files.status(model)
        XCTAssertEqual(linked, .damaged)
        XCTAssertThrowsError(try files.remove(model))
        XCTAssertEqual(try Data(contentsOf: original), workspace.data)
        let indirect = ModelFiles(directory: workspace.root.appending(path: "linked-folder"))
        try manager.createSymbolicLink(at: indirect.directory, withDestinationURL: workspace.root)
        do {
            try await indirect.install(model, using: workspace.syntheticDownload()) { _ in }
            XCTFail("Followed a symlink to a different folder")
        } catch {}
        XCTAssertFalse(manager.fileExists(atPath: indirect.location(model).path))
    }

    func testAllowedWeightRedirects() {
        for location in [
            "https://huggingface.co", "https://xet.hf.co/member", "https://cdn.huggingface.co:443",
        ] {
            XCTAssertTrue(WeightDownload.permitted(URL(string: location)))
        }
        for location in [
            "https://evilhuggingface.co", "http://huggingface.co/model", "file:///tmp/example",
            "https://user@huggingface.co", "https://huggingface.co.evil.invalid", "https://hf.co:8488",
        ] {
            XCTAssertFalse(WeightDownload.permitted(URL(string: location)))
        }
    }

    @MainActor func testCancelledSelectionCannotCommitProgress() async throws {
        let workspace = try TemporaryWorkspace()
        defer { workspace.clean() }
        let controller = ModelControl(files: workspace.files)
        let model = workspace.model
        controller.download(model, using: CancellableDownload())
        for _ in 0..<100 where controller.received == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(controller.received, 1)
        controller.inspect(model)
        for _ in 0..<100 where controller.state == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(controller.downloading)
        XCTAssertEqual(controller.state, .missing)
        XCTAssertNil(controller.error)
        controller.download(model, using: workspace.syntheticDownload())
        for _ in 0..<100 where controller.downloading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(controller.state, .installed)
        XCTAssertNil(controller.error)
        controller.remove(model)
        XCTAssertEqual(controller.state, .missing)
    }
}
