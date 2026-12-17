#if ORBIT_WHISPER_COMPARISON
    import CryptoKit
    import Foundation
    import SpeechFixtureSupport
    import XCTest

    @testable import OrbitWhisper

    /// Opt-in benchmark. Downloads two public, pinned weights and writes only
    /// a synthetic result table. No captured audio or recognized command runs.
    final class VoiceComparisonTests: XCTestCase, @unchecked Sendable {
        private let commands = [
            "Open Calendar and show my meetings for tomorrow.",
            "Scroll down three times.",
            "Open Safari and find the weather in Singapore.",
            "Switch to the previous tab.",
            "In Finder, look for the latest project proposal.",
            "Read the subject of the first unread message.",
            "Open example dot org and summarize the page.",
            "In Calculator, multiply twenty seven by fourteen.",
            "Pause all tasks.",
            "Hey Orbit, stop listening.",
        ]

        private struct Run: Encodable {
            let model: String
            let transcript: String
            let failure: String?
            let wordErrors: Int
            let elapsedMs: Double
        }

        private struct Trial: Encodable {
            let command: String
            let referenceWords: Int
            let audioSamples: Int
            let pcmSha256: String
            let runs: [Run]
        }

        private struct Summary: Encodable {
            let model: String
            let bytes: Int64
            let sha256: String
            let exactCommands: Int
            let failures: Int
            let wordErrors: Int
            let wordErrorRate: Double
            let medianMs: Double
            let meanMs: Double
            let totalMs: Double
        }

        private struct Report: Encodable {
            let measuredAt: Date
            let system: String
            let helperSha256: String
            let modelRevision: String
            let synthesis = "macOS say, Samantha, 16 kHz mono signed PCM16"
            let timing =
                "Whisper.recognize including model verification and helper startup. Downloads and audio generation excluded."
            let scoring =
                "Word Levenshtein distance on lowercased alphanumeric runs. Corpus errors divided by reference words."
            let referenceWords: Int
            let audioSeconds: Double
            let summaries: [Summary]
            let trials: [Trial]
        }

        private func words(_ text: String) -> [String] {
            text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }

        private func errors(_ expected: [String], _ heard: [String]) -> Int {
            var previous = Array(0...heard.count)
            for (i, word) in expected.enumerated() {
                var next = [i + 1]
                for (j, candidate) in heard.enumerated() {
                    let replace = previous[j] + (word == candidate ? 0 : 1)
                    next.append(min(replace, previous[j + 1] + 1, next[j] + 1))
                }
                previous = next
            }
            return previous[heard.count]
        }

        private func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        private func elapsed(since start: ContinuousClock.Instant) -> Double {
            let dt = start.duration(to: .now).components
            return Double(dt.seconds) * 1000 + Double(dt.attoseconds) / 1e15
        }

        private func summarize(_ model: SpeechModel, trials: [Trial], count: Int) -> Summary {
            let runs = trials.flatMap(\.runs).filter { $0.model == model.id }
            let times = runs.map(\.elapsedMs).sorted()
            let total = times.reduce(0, +)
            let middle = (times[(times.count - 1) / 2] + times[times.count / 2]) / 2
            let errors = runs.map(\.wordErrors).reduce(0, +)
            return Summary(
                model: model.id, bytes: model.bytes, sha256: model.digest,
                exactCommands: runs.filter { $0.wordErrors == 0 }.count,
                failures: runs.filter { $0.failure != nil }.count, wordErrors: errors,
                wordErrorRate: Double(errors) / Double(count),
                medianMs: middle, meanMs: total / Double(runs.count), totalMs: total)
        }

        func testWordScoring() {
            let reference = words("Hey Orbit, stop listening.")
            XCTAssertEqual(errors(reference, words("hey, ORBIT! Stop LISTENING")), 0)
            XCTAssertEqual(errors(reference, words("hey orbit, please stop listening")), 1)
            XCTAssertEqual(errors(reference, words("hey stop listening")), 1)
            XCTAssertEqual(errors(reference, words("hey orbit start listening")), 1)
            XCTAssertEqual(errors(reference, []), 4)
            XCTAssertEqual(errors(words("twenty seven"), words("27")), 2)
        }

        func testCompareTwoEnglishModelsOnTheSameAudio() async throws {
            let repo = URL(filePath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let helper = repo.appending(path: "build/whisper/whisper-cli")
            guard FileManager.default.isExecutableFile(atPath: helper.path) else {
                return XCTFail("Build whisper-cli first with make whisper")
            }
            let workspace = try TemporaryWorkspace()
            defer {
                workspace.clean()
                XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.root.path))
            }
            let models = try ["tiny.en", "base.en"].map(SpeechModel.lookup)
            for model in models {
                try await workspace.files.install(model) { _ in }
                _ = try await workspace.files.verified(model)
            }
            let started = Date()
            var trials = [Trial]()
            for (index, command) in commands.enumerated() {
                let wav = workspace.root.appending(path: "command-\(index).wav")
                let samples = try SyntheticVoice.samples(command, at: wav)
                try FileManager.default.removeItem(at: wav)
                let reference = words(command)
                var runs = [Run]()
                // Alternate which model goes first. Time the exact Orbit path
                // once per model and retain mistakes, empty results and errors.
                for model in index.isMultiple(of: 2) ? models : Array(models.reversed()) {
                    let start = ContinuousClock.now
                    let text: String
                    let failure: String?
                    do {
                        text = try await Whisper.recognize(
                            samples: samples, model: model, files: workspace.files, executable: helper)
                        failure = nil
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        text = ""
                        failure = "Transcription failed"
                    }
                    let elapsedMs = elapsed(since: start)
                    runs.append(
                        Run(
                            model: model.id, transcript: text, failure: failure,
                            wordErrors: errors(reference, words(text)), elapsedMs: elapsedMs))
                }
                trials.append(
                    Trial(
                        command: command, referenceWords: reference.count, audioSamples: samples.count,
                        pcmSha256: samples.withUnsafeBytes { digest(Data($0)) }, runs: runs))
            }
            let count = trials.map(\.referenceWords).reduce(0, +)
            let summaries = models.map { summarize($0, trials: trials, count: count) }
            let report = Report(
                measuredAt: started, system: ProcessInfo.processInfo.operatingSystemVersionString,
                helperSha256: digest(try Data(contentsOf: helper)), modelRevision: SpeechModel.revision,
                referenceWords: count,
                audioSeconds: Double(trials.map(\.audioSamples).reduce(0, +)) / 16_000,
                summaries: summaries, trials: trials)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.keyEncodingStrategy = .convertToSnakeCase
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            var data = try encoder.encode(report)
            data.append(10)
            try data.write(
                to: repo.appending(path: "benchmarks/results/voice-local.json"), options: .atomic)
            XCTAssertEqual(trials.count, commands.count)
            XCTAssertTrue(summaries.allSatisfy { $0.failures == 0 })
        }
    }
#endif
