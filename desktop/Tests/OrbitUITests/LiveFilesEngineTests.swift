#if DEBUG && ORBIT_ENGINE_TEST
    import AppKit
    import OrbitAudio
    import OrbitCore
    import OrbitIPC
    import SwiftUI
    import XCTest

    @testable import OrbitUI

    @MainActor private final class SyntheticFileSpeech: SpeechRecognizer {
        typealias Callback = @MainActor @Sendable (VoiceEvent) -> Void
        var callback: Callback?
        func start(_ mode: VoiceMode, configuration: VoiceConfiguration, receive: @escaping Callback) {
            XCTAssertEqual(mode, .continuous)
            XCTAssertFalse(configuration.appleNetwork)
            callback = receive
        }
        func finish() { XCTFail("No real recording") }
        func cancel() { callback = nil }
    }

    /// Real Live routing, command scope, authenticated child
    /// process, disk operations and journal. Supply the test folder instead
    /// of displaying a system picker. Never read the actual front window.
    @MainActor final class LiveFilesEngineTests: XCTestCase {
        private func withFixture(
            patterns: String = "", _ work: @MainActor (Studio, URL) async throws -> Void
        ) async throws {
            let root = try DocumentFixtures.root()
            defer { try? FileManager.default.removeItem(at: root) }
            let engine = root.appending(path: "Engine", directoryHint: .isDirectory)
            let folder = root.appending(path: "Workbook", directoryHint: .isDirectory)
            for url in [engine, folder] {
                try FileManager.default.createDirectory(
                    at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            let studio = Studio(testDirectory: engine)
            studio.preferences.onboarded = true
            studio.preferences.startMode = .background
            studio.customPatterns = patterns
            studio.environment.foreground = {
                XCTFail("File requests must not inspect other windows.")
                throw DocumentFolder.stale
            }
            await studio.connect()
            do {
                guard studio.connection == .online else { throw UserIssue("Engine unavailable") }
                studio.newAgent()
                studio.live.start(studio, listen: false, window: false, lookup: false)
                XCTAssertTrue(studio.live.active)
                try await work(studio, folder)
                XCTAssertTrue(studio.snapshot.tasks.isEmpty)
                XCTAssertNil(studio.pendingRemote)
                XCTAssertNil(studio.inquiry)
            } catch {
                await studio.shutdown()
                throw error
            }
            await studio.shutdown()
        }

        private func send(_ text: String, _ studio: Studio) async throws {
            studio.draft = text
            studio.submit()
            for _ in 0..<500 where studio.launching { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(studio.launching)
            if let issue = studio.problem { throw UserIssue(issue) }
            XCTAssertTrue(studio.liveFiles.needsReview)
        }

        private func apply(_ studio: Studio, undo: Bool = false) async throws {
            let files = studio.liveFiles
            let offer = try XCTUnwrap(files.offer)
            XCTAssertEqual(offer.undo, undo)
            try await files.confirm(offer.id, studio: studio)
            XCTAssertFalse(files.needsReview)
            XCTAssertNil(files.offer)
            XCTAssertEqual(files.status, undo ? "Undo verified." : "File change verified.")
        }

        private func refuses(_ body: @MainActor () async throws -> Void) async {
            do {
                try await body()
                XCTFail("The unexpected file change was accepted.")
            } catch {}
        }

        func testLiveLockClearsOnlyThePendingFileDraftAndRetiresTheOffer() async throws {
            try await withFixture { studio, folder in
                let request = "Create Plan.txt with text Offsite itinerary"
                try await send(request, studio)
                try await studio.liveFiles.selectFolder(folder, reuse: true, studio: studio)
                let offer = try XCTUnwrap(studio.liveFiles.offer)
                XCTAssertEqual(offer.content, "Offsite itinerary")
                studio.lockCredentials()
                XCTAssertFalse(studio.live.active)
                XCTAssertTrue(studio.draft.isEmpty)
                XCTAssertFalse(studio.liveFiles.visible)

                let mic = SyntheticFileSpeech()
                studio.live.start(studio, listen: true, window: false, lookup: false, using: mic)
                XCTAssertTrue(studio.microphoneActive)
                await self.refuses { try await studio.liveFiles.confirm(offer.id, studio: studio) }
                mic.callback?(.final(request, confident: true, latencyMs: 4))
                for _ in 0..<500 where studio.launching { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertTrue(studio.liveFiles.needsReview)
                studio.draft = "Unrelated new instruction"
                studio.live.stop(studio)
                XCTAssertEqual(studio.draft, "Unrelated new instruction")
                XCTAssertFalse(
                    FileManager.default.fileExists(atPath: folder.appending(path: "Plan.txt").path))
            }
        }

        func testReviewEveryOperationAndJournalUndo() async throws {
            try await withFixture { studio, folder in
                let fm = FileManager.default
                let files = studio.liveFiles
                let original = folder.appending(path: "Map.txt")
                let renamed = folder.appending(path: "Travel notes.txt")
                let archive = folder.appending(path: "Archive", directoryHint: .isDirectory)
                let moved = archive.appending(path: "Travel notes.txt")
                try fm.createDirectory(at: archive, withIntermediateDirectories: false)
                try await send("Create a file named Map.txt with text Head north.", studio)
                XCTAssertNil(files.offer)
                try await files.selectFolder(folder, reuse: true, studio: studio)
                let create = try XCTUnwrap(files.offer)
                XCTAssertTrue(create.description.contains(folder.path))
                XCTAssertTrue(create.description.contains("Map.txt"))
                XCTAssertEqual(create.content, "Head north.")
                XCTAssertFalse(fm.fileExists(atPath: original.path))
                try await apply(studio)
                XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "Head north.")
                try await send(#"Rename Map.txt to "Travel notes.txt""#, studio)
                await refuses { try await files.confirm(create.id, studio: studio) }
                XCTAssertTrue(fm.fileExists(atPath: original.path))
                try await apply(studio)
                XCTAssertFalse(fm.fileExists(atPath: original.path))
                XCTAssertTrue(fm.fileExists(atPath: renamed.path))
                try await send(#"Move "Travel notes.txt" into Archive"#, studio)
                XCTAssertFalse(fm.fileExists(atPath: moved.path))
                try await apply(studio)
                XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "Head north.")
                try await send("Edit Archive/Travel notes.txt with text Turn east.", studio)
                XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "Head north.")
                XCTAssertEqual(files.offer?.content, "Turn east.")
                try await apply(studio)
                XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "Turn east.")
                try await files.reviewUndo(studio)
                XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "Turn east.")
                try await apply(studio, undo: true)
                XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "Head north.")
                try await send("Trash Archive/Travel notes.txt", studio)
                XCTAssertTrue(files.offer?.description.contains("Orbit Trash") == true)
                XCTAssertTrue(fm.fileExists(atPath: moved.path))
                try await apply(studio)
                XCTAssertFalse(fm.fileExists(atPath: moved.path))
                try await send("Undo my last file change", studio)
                XCTAssertFalse(fm.fileExists(atPath: moved.path))
                try await apply(studio, undo: true)
                XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "Head north.")
                let journal = try await studio.client.call(
                    "files_list", FolderRequest(folder: folder.path), as: Groups.self)
                XCTAssertEqual(journal.tasks.count, 3)
                XCTAssertTrue(journal.tasks.allSatisfy { $0.count == 1 })
                files.dismiss(studio)
                XCTAssertFalse(files.visible)
            }
        }

        func testOneTimeSelectionAndLiveStopRetireTheReview() async throws {
            try await withFixture { studio, folder in
                let files = studio.liveFiles
                try await send("Create an empty file list.txt", studio)
                try await files.selectFolder(folder, reuse: false, studio: studio)
                XCTAssertEqual(files.offer?.content, "")
                try await apply(studio)
                let path = folder.appending(path: "list.txt")
                XCTAssertEqual(try Data(contentsOf: path), Data())
                try await send("Trash list.txt", studio)
                XCTAssertNil(files.offer)
                XCTAssertNil(files.folder)
                try await files.selectFolder(folder, reuse: true, studio: studio)
                let old = try XCTUnwrap(files.offer)
                studio.live.stop(studio)
                XCTAssertFalse(files.visible)
                studio.live.start(studio, listen: false, window: false, lookup: false)
                await refuses { try await files.confirm(old.id, studio: studio) }
                XCTAssertEqual(try Data(contentsOf: path), Data())
            }
        }

        func testLaterEditsInvalidateReviewAndUndo() async throws {
            try await withFixture { studio, folder in
                let path = folder.appending(path: "Draft.txt")
                let files = studio.liveFiles
                try await send("Create Draft.txt with text Initial", studio)
                try await files.selectFolder(folder, reuse: true, studio: studio)
                try await apply(studio)
                try await files.reviewUndo(studio)
                let undo = try XCTUnwrap(files.offer)
                try Data("Revised".utf8).write(to: path)
                await refuses { try await files.confirm(undo.id, studio: studio) }
                XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "Revised")
                try await send("Rename Draft.txt to Revised.txt", studio)
                try await files.selectFolder(folder, reuse: false, studio: studio)
                let move = try XCTUnwrap(files.offer)
                try Data("Newer revision".utf8).write(to: path)
                await refuses { try await files.confirm(move.id, studio: studio) }
                XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "Newer revision")
            }
        }

        func testDraftAndFolderReplacementCannotRedirectApproval() async throws {
            try await withFixture { studio, folder in
                let files = studio.liveFiles
                let path = folder.appending(path: "Map.txt")
                try await send("Create Map.txt with text Hello", studio)
                try await files.selectFolder(folder, reuse: true, studio: studio)
                let offer = try XCTUnwrap(files.offer)
                studio.draft = "Create Map.txt with text Something else"
                await refuses { try await files.confirm(offer.id, studio: studio) }
                XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
                try await send("Create Map.txt with text Hello", studio)
                try await files.selectFolder(folder, reuse: true, studio: studio)
                let fresh = try XCTUnwrap(files.offer)
                let old = folder.deletingLastPathComponent().appending(path: "Previous")
                try FileManager.default.moveItem(at: folder, to: old)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                await refuses { try await files.confirm(fresh.id, studio: studio) }
                XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
                XCTAssertFalse(
                    FileManager.default.fileExists(atPath: old.appending(path: "Map.txt").path))
            }
        }

        func testRestrictedOrUnclearCommandsStayLocal() async throws {
            try await withFixture(patterns: "Withheld") { studio, folder in
                for request in [
                    "Create Withheld.txt with text Hello",
                    "Replace Memo.txt with text Withheld",
                    "Move Memo.txt to Somewhere",
                    "Create Memo.txt with text visitor@fixture.invalid",
                    "Trash ../Memo.txt",
                ] {
                    await refuses { try await self.send(request, studio) }
                    XCTAssertFalse(studio.liveFiles.needsReview)
                    XCTAssertFalse(studio.problem?.contains("Withheld") == true)
                }
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
            }
        }

        func testSyntheticFinalSpeechCanProposeButCannotApprove() async throws {
            try await withFixture { studio, folder in
                let speech = SyntheticFileSpeech()
                studio.live.unmute(studio, using: speech)
                let deliver = try XCTUnwrap(speech.callback)
                let command = "Please create a file called Places.txt with text Green bridge"
                deliver(.partial(command))
                XCTAssertFalse(studio.liveFiles.visible)
                XCTAssertTrue(studio.draft.isEmpty)
                deliver(.final(command, confident: true, latencyMs: 11))
                for _ in 0..<300 where studio.launching { try await Task.sleep(for: .milliseconds(10)) }
                let files = studio.liveFiles
                XCTAssertTrue(files.needsReview, studio.problem ?? "Missing local review")
                let picker = NSHostingView(
                    rootView: LiveFilesPane().environment(studio).frame(width: 480))
                XCTAssertTrue((65...215).contains(picker.fittingSize.height))
                try await files.selectFolder(folder, reuse: false, studio: studio)
                let first = try XCTUnwrap(files.offer)
                XCTAssertEqual(first.content, "Green bridge")
                for scheme: ColorScheme in [.light, .dark] {
                    let view = NSHostingView(
                        rootView: LiveFilesPane().environment(studio)
                            .environment(\.colorScheme, scheme).frame(width: 480))
                    XCTAssertTrue((135...250).contains(view.fittingSize.height))
                }
                deliver(.final("Apply change", confident: true, latencyMs: 2))
                XCTAssertFalse(studio.listening.capturing)
                XCTAssertEqual(files.offer?.id, first.id)
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
                files.dismiss(studio)
                await refuses { try await files.confirm(first.id, studio: studio) }
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
            }
        }

        func testPermissionChangesRevokeReviewsAndPreventNewOnes() async throws {
            try await withFixture { studio, folder in
                try await send("Create List.txt with text West hall", studio)
                let files = studio.liveFiles
                try await files.selectFolder(folder, reuse: true, studio: studio)
                let old = try XCTUnwrap(files.offer)
                studio.preferences.readOnly = true
                XCTAssertFalse(files.visible)
                await refuses { try await files.confirm(old.id, studio: studio) }
                studio.live.start(studio, listen: false, window: false, lookup: false)
                await refuses { try await self.send("Create List.txt with text Northern trail", studio) }
                XCTAssertFalse(files.visible)
                studio.preferences.readOnly = false
                var mask = MaskSet()
                mask.hidden = ["hidden-file"]
                studio.preferences.masks["files"] = mask
                studio.live.start(studio, listen: false, window: false, lookup: false)
                await refuses { try await self.send("Create List.txt with text River bend", studio) }
                XCTAssertFalse(files.visible)
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
            }
        }
    }
#endif
