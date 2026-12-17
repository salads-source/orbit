#if DEBUG && ORBIT_OFFICE_TRIAL && ORBIT_PUBLIC_DAY
    import CryptoKit
    import Foundation
    import PDFKit
    import OrbitCore
    @testable import OrbitUI

    /// One Live session in a clean profile. Commands and reviewed grants
    /// come from the test. Two responses are evaluated, a venue and a passage.
    /// No harness action adapts to the model response or retries a failure.
    @MainActor public final class PaperTrial {
        public struct Result {
            public let calls, tokens, events: Int
            public let cost: Double
            public let seconds: Double
        }

        private struct Sample {
            let title, digest, venue, sentence: String
            // Receipt allowlist guards the paid path. These are grading data,
            // never passed into a planning prompt or used to choose a highlight.
            static let fixtures = [
                Sample(
                    title: "Cobalt",
                    digest: "a1ca88a92c47407ea223a0f9fa8f5d7d1f85b965f2921ac573a89dd53037e5cf",
                    venue: "Blue Hall",
                    sentence: "Bring the recording kits to Blue Hall by 4 pm on Wednesday."),
                Sample(
                    title: "Daylight",
                    digest: "9a9061a26728f1f24cfa530e59ada1d363bf56d18fbdcf35da99a0d5e7efa54b",
                    venue: "Elm Gallery",
                    sentence: "Bring the display panels to Elm Gallery by 2 pm on Monday."),
                Sample(
                    title: "Seabird",
                    digest: "40df2c9177cf3a4a11dd00e7551837d8744ecfe41bf09920f4ffd1aa019c973e",
                    venue: "Amber Studio",
                    sentence: "Bring the sound equipment to Amber Studio by 3 pm on Thursday."),
            ]
        }

        private let session: OfficeTrial.Session
        private let sample: Sample
        private var studio: Studio { session.studio }
        private var folder: URL { session.file.deletingLastPathComponent() }
        private var camera: PaperTrialCamera?
        private var liveID: UUID?
        private var calls = 0, tokens = 0, actions = 0
        // Counts independently checked results, not merely approved or billed calls.
        private var verifiedReplies = 0
        private var cost = 0.0
        private var approvals = 0
        private let failure = UserIssue("A native checkpoint did not match the fixture.")
        private let ask =
            "On this page, which venue will receive the delivery? Give only the venue name."
        private let selection =
            "the complete sentence stating what has to be delivered, where and by when"

        public static func rehearse() async throws -> Result {
            let runner = PaperTrial(simulated: true, validate: {})
            return try await runner.run { OfficeTrial.simulatedProfile() }
        }

        public static func live(
            provider: @MainActor () async throws -> Provider,
            validate: @escaping @MainActor () throws -> Void
        ) async throws -> Result {
            let runner = PaperTrial(simulated: false, validate: validate)
            return try await runner.run(provider)
        }

        private init(simulated: Bool, validate: @escaping @MainActor () throws -> Void) {
            session = OfficeTrial.Session(live: true, simulated: simulated) { origin in
                guard origin.isEmpty else { throw CancellationError() }
                try validate()
            }
            sample = Sample.fixtures.randomElement() ?? Sample.fixtures[0]
        }

        private func run(_ provider: @MainActor () async throws -> Provider) async throws -> Result {
            do {
                try session.createDirectories()
                try await session.launch(privateDesktop: true) { _ in try await provider() }
                liveID = studio.live.id
                try check()
                camera = try PaperTrialCamera(session)
                try await camera?.frame()
                try await document()
                try await audio()
                try await fileRecovery()
                try check()
                guard calls == 2, approvals == 2, verifiedReplies == 2,
                    tokens > 0, cost > 0, cost <= 0.01024
                else {
                    throw failure
                }
                if session.simulated {
                    let receipt = try String(
                        contentsOf: session.engine.appending(path: "mock-wire"), encoding: .ascii)
                    guard receipt == "answer\npassage\n" else { throw failure }
                }
                session.stage = "stop"
                studio.draft = "End Live"
                try await camera?.frame()
                studio.submit()
                guard !studio.live.active, !studio.reader.visible, !studio.localAudio.showing,
                    !studio.liveFiles.visible, studio.pendingRemote == nil
                else { throw failure }
                try await event("stop", "Live permissions ended")
                try camera?.finish(true, verifiedReplies: verifiedReplies)
                let elapsed = session.started.duration(to: .now).components
                let result = Result(
                    calls: calls, tokens: session.simulated ? 0 : tokens, events: actions,
                    cost: session.simulated ? 0 : cost,
                    seconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) * 1e-18)
                await session.close()
                return result
            } catch {
                if session.simulated {
                    print("Synthetic desktop trial error during \(session.stage): \(error)")
                }
                trace("failed_stage=\(session.stage) \(usage) approvals=\(approvals)")
                try? camera?.finish(false, verifiedReplies: verifiedReplies)
                await session.close()
                throw failure
            }
        }

        private func check() throws {
            try Task.checkCancellation()
            try session.validate("")
            guard studio.isTesting, studio.connection == .online, !studio.emergency,
                !studio.snapshot.stopped, studio.live.active, studio.live.id == liveID,
                studio.target == "automatic", studio.mode == .background,
                studio.preferences.provider == .openai, !studio.preferences.shareImage,
                studio.preferences.sites.isEmpty, studio.preferences.decision == nil,
                !studio.live.windowEnabled, !studio.microphoneActive, studio.mailBlock != nil,
                studio.snapshot.bindings.isEmpty, !studio.snapshot.browserConnected,
                studio.snapshot.tasks.allSatisfy({ $0.target == "files" }),
                !studio.confirmRemote, studio.pendingRemote == nil, !studio.live.lookupAllowed
            else { throw failure }
            if let message = studio.problem { throw UserIssue(message) }
        }

        private func submit(_ text: String, _ stage: String) async throws {
            session.stage = stage
            try check()
            guard studio.draft.isEmpty, studio.canDispatch, !studio.liveToolReview else { throw failure }
            studio.draft = text
            try await camera?.frame()
            studio.submit()
            for _ in 0..<500 where studio.launching { try await Task.sleep(for: .milliseconds(10)) }
            try check()
            guard !studio.launching else { throw failure }
        }

        private func event(_ verb: String, _ name: String) async throws {
            actions += 1
            trace("verified=\(actions) stage=\(session.stage) event=\(verb)")
            try await camera?.frame(verb, name, hold: 1110)
        }

        private func trace(_ line: String) {
            FileHandle.standardError.write(Data(("ORBIT_PAPER " + line + "\n").utf8))
        }

        private var usage: String {
            session.simulated
                ? "synthetic_replies=\(calls) remote_calls=0 cost=0"
                : "known_calls=\(calls) tokens=\(tokens) cost=\(cost)"
        }

        private func document() async throws {
            let file = sample.title + ".pdf"
            let url = folder.appending(path: file)
            let input = try Data(
                contentsOf: session.project.appending(path: "fixtures/desktop/reader/" + file))
            guard SHA256.hash(data: input).map({ String(format: "%02x", $0) }).joined() == sample.digest
            else {
                throw failure
            }
            try input.write(to: url, options: .withoutOverwriting)
            let expected = try await PDFSource.open(data: input)
            let permitted = try await expected.text(page: 2)
            try await submit("Can we open \(file)?", "open")
            guard studio.documents.needsReview, studio.documents.application == .reader,
                studio.documents.folder == nil, !studio.reader.visible
            else { throw failure }
            try await camera?.frame()
            try await studio.documents.selectFolder(folder, reuse: false, studio: studio)
            guard let matches = studio.documents.matches, matches.count == 1,
                let match = matches.first, match.relative == file
            else { throw failure }
            try await camera?.frame()
            try await studio.documents.openReviewed(match, studio: studio)
            let reader = studio.reader
            guard reader.pinned, reader.pageCount == 3, reader.page == 1,
                reader.grant?.window.displays(page: 1) == true, studio.documents.folder == nil
            else { throw failure }
            try await event("open", "PDFKit · page 1 of 3")
            try await submit("Scroll down one page.", "scroll")
            guard reader.page == 2, reader.grant?.window.displays(page: 2) == true else { throw failure }
            try await event("scroll", "Revised handover")
            try await submit(ask, "answer")
            try await approve(.answer, query: String(ask.dropLast()), evidence: permitted)
            guard let reply = reader.response,
                reply.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                    .caseInsensitiveCompare(sample.venue) == .orderedSame
            else { throw failure }
            let responder = session.simulated ? "Mock" : "Luna"
            try await event("read", "\(responder) · venue answer checked")
            verifiedReplies += 1
            try await submit("Highlight \(selection).", "passage")
            try await approve(.passage, query: selection, evidence: permitted)
            guard let marked = reader.marked, reader.unsaved, reader.markCount == 1,
                let copy = PDFDocument(data: marked), copy.pageCount == 3,
                let second = copy.page(at: 1), second.annotations.count == 1,
                copy.page(at: 0)?.annotations.isEmpty == true,
                copy.page(at: 2)?.annotations.isEmpty == true,
                let annotation = second.annotations.first, annotation.type == "Highlight",
                let found = second.selection(for: annotation.bounds)?.string,
                Self.spaces(found).contains(sample.sentence),
                try Data(contentsOf: url) == input
            else { throw failure }
            try await event("highlight", "\(responder) · deadline quote checked")
            verifiedReplies += 1
            try await submit("Save a highlighted copy", "copy")
            let output = folder.appending(path: "Review.pdf")
            guard reader.canSave(studio), !FileManager.default.fileExists(atPath: output.path) else {
                throw failure
            }
            try await reader.export(to: output, studio: studio)
            guard try Data(contentsOf: output) == marked, try Data(contentsOf: url) == input,
                !reader.unsaved, PDFDocument(url: output)?.page(at: 1)?.annotations.count == 1
            else { throw failure }
            try await event("export", "New file · source intact")
            try await submit("Close the PDF", "close")
            guard !reader.visible, reader.grant == nil else { throw failure }
            try await event("close", "Document access released")
        }

        private static func spaces(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        private func approve(_ kind: PDFReaderPlan.Operation, query: String, evidence: String)
            async throws
        {
            let reader = studio.reader
            guard let review = reader.pending, review.operation == kind,
                review.page == 2, review.evidence == evidence, Self.spaces(review.instruction) == query,
                review.provider == .openai, review.profile.model == "gpt-6-luna",
                review.destination == "https://api.openai.com/v1", !review.profile.vision,
                review.profile == studio.preferences.profiles[.openai],
                !evidence.contains("/private/"), !evidence.contains("@"), !evidence.contains(".pdf"),
                calls == approvals, approvals == (kind == .answer ? 0 : 1), approvals < 2
            else { throw failure }
            try await camera?.frame(hold: 1280)
            try check()
            approvals += 1
            trace("approval=\(approvals) operation=\(kind.rawValue) text_only=true")
            try await reader.approve(review.id, studio: studio)
            guard reader.spentCalls == approvals, reader.spentUSD <= Double(approvals) * 0.00512,
                reader.spentTokens > tokens, reader.spentUSD > cost, reader.pending == nil
            else { throw failure }
            calls = reader.spentCalls
            tokens = reader.spentTokens
            cost = reader.spentUSD
            trace("\(usage) screenshots=0")
        }

        private func audio() async throws {
            let url = folder.appending(path: "Interlude.wav")
            try Self.silence().write(to: url, options: .withoutOverwriting)
            let audio = studio.localAudio
            try await submit("Play Interlude.wav", "audio")
            guard audio.needsReview && !audio.isPlaying else { throw failure }
            try await camera?.frame()
            try await audio.selectFile(url, studio: studio)
            try await advanced(from: 0)
            try await event("play", "Muted playback advancing")
            try await submit("Pause audio", "pause")
            let position = audio.currentSeconds
            try await Task.sleep(for: .milliseconds(400))
            guard audio.isPaused, !audio.isPlaying, audio.isMuted,
                abs(position - audio.currentSeconds) < 0.05
            else {
                throw failure
            }
            try await event("pause", "Position held")
            try await submit("Resume audio", "resume")
            try await advanced(from: position)
            try await event("resume", "Playback advanced again")
            try await submit("Stop playback", "silence")
            guard !audio.isPlaying, !audio.isPaused, !audio.showing else { throw failure }
            try await event("stop", "Media grant released")
        }

        private func advanced(from start: Double) async throws {
            let audio = studio.localAudio
            for _ in 0..<80 where audio.currentSeconds < start + 0.3 {
                try await Task.sleep(for: .milliseconds(50))
            }
            guard audio.isPlaying, !audio.isPaused, audio.isMuted, audio.currentSeconds >= start + 0.3
            else { throw failure }
        }

        private static func silence() -> Data {
            let length = UInt32(30 * 32_000)
            var bytes = Data("RIFF".utf8)
            func append<T: FixedWidthInteger>(_ value: T) {
                withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
            }
            append(36 + length)
            bytes.append(Data("WAVEfmt ".utf8))
            append(UInt32(16)); append(UInt16(1)); append(UInt16(1)); append(UInt32(16_000))
            append(UInt32(32_000)); append(UInt16(2)); append(UInt16(16))
            bytes.append(Data("data".utf8)); append(length)
            bytes.append(Data(count: Int(length)))
            return bytes
        }

        private func fileRecovery() async throws {
            let files = FileManager.default
            let archive = folder.appending(path: "Archive")
            try files.createDirectory(at: archive, withIntermediateDirectories: false)
            let name = "Agenda.txt"
            let content = Data("Bring a paper copy of the revised handover.".utf8)
            let input = folder.appending(path: name)
            let output = archive.appending(path: name)
            try content.write(to: input, options: .withoutOverwriting)
            try await submit("Move \(name) into Archive", "move")
            let tool = studio.liveFiles
            guard tool.needsReview, tool.folder == nil else { throw failure }
            try await camera?.frame()
            try await tool.selectFolder(folder, reuse: false, studio: studio)
            guard let offer = tool.offer, !offer.undo, offer.description.contains(name),
                offer.description.contains("Archive"), try Data(contentsOf: input) == content,
                !files.fileExists(atPath: output.path)
            else { throw failure }
            try await camera?.frame()
            try await tool.confirm(offer.id, studio: studio)
            guard !files.fileExists(atPath: input.path), try Data(contentsOf: output) == content,
                tool.canUndo
            else { throw failure }
            try await event("move", "Agenda filed in Archive")
            try await submit("Undo the last file move", "undo")
            guard let undo = tool.offer, undo.undo, undo.id != offer.id,
                try Data(contentsOf: output) == content
            else {
                throw failure
            }
            try await camera?.frame()
            try await tool.confirm(undo.id, studio: studio)
            guard !files.fileExists(atPath: output.path), try Data(contentsOf: input) == content,
                !tool.canUndo, tool.folder == nil
            else { throw failure }
            try await event("undo", "Original location restored")
        }
    }
#endif
