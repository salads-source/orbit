import Foundation
import OrbitCore
import XCTest

@testable import OrbitAudio

/// Installed on this ephemeral session only. Intercepts every URL including a
/// redirect sink. Fixtures and the request builder use synthetic values.
private final class VoiceProtocol: URLProtocol, @unchecked Sendable {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Int] = [:]
        func add(_ name: String) { lock.withLock { values[name, default: 0] += 1 } }
        func count(_ name: String) -> Int { lock.withLock { values[name, default: 0] } }
    }
    static let calls = Counter()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.absoluteString == OpenAITranscription.endpoint else {
            Self.calls.add("unexpected destination")
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let scenario = request.value(forHTTPHeaderField: "Authorization") ?? ""
        Self.calls.add(scenario)
        var status = 200
        var body = Data(#"{"text":"  Synthetic phrase  ","usage":{}}"#.utf8)
        var headers = ["Content-Type": "application/json; charset=utf-8"]
        switch scenario {
        case "Bearer synthetic-block": return
        case "Bearer synthetic-redirect":
            status = 307
            headers["Location"] = "https://forbidden.invalid/audio"
        case "Bearer synthetic-malformed": body = Data(#"{"partial":"PRIVATE-SYNTHETIC"}"#.utf8)
        case "Bearer synthetic-oversize": body = Data(repeating: 0, count: 70_000)
        case "Bearer synthetic-long":
            body = Data(("{\"text\":\"" + String(repeating: "z", count: 4097) + "\"}").utf8)
        case "Bearer synthetic-scalars":
            body = Data(("{\"text\":\"" + String(repeating: "e\u{301}", count: 2049) + "\"}").utf8)
        case "Bearer synthetic-private":
            status = 401
            body = Data(#"{"error":{"message":"PRIVATE-SYNTHETIC"}}"#.utf8)
        case "Bearer synthetic-mime": headers["Content-Type"] = "text/event-stream"
        case "Bearer synthetic-ok": break
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        guard
            let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
        else { return }
        if status == 307, let location = headers["Location"], let target = URL(string: location) {
            var redirected = request
            redirected.url = target
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            // A rejecting delegate still needs the original response body.
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        if request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-block" {
            Self.calls.add("cancelled")
        }
    }
}

@MainActor final class OpenAITranscriptionTests: XCTestCase {
    private let audio = (0..<4_000).map { Int16(($0 % 32 - 16) * 80) }
    private let client = OpenAITranscription(transport: VoiceProtocol.self)

    func testMultipartContainsOnlyModelFormatAndBoundedPCM() throws {
        let request = try OpenAITranscription.request(
            samples: audio, model: "future-transcriber.2", key: "synthetic-test")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/audio/transcriptions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-test")
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        let body = try XCTUnwrap(request.httpBody)
        let riff = try XCTUnwrap(body.range(of: Data("RIFF".utf8))).lowerBound
        let fields = String(decoding: body[..<riff], as: UTF8.self)
        XCTAssertEqual(fields.components(separatedBy: "Content-Disposition:").count, 4)
        XCTAssertTrue(fields.contains("name=\"model\"\r\n\r\nfuture-transcriber.2\r\n"))
        XCTAssertTrue(fields.contains("name=\"response_format\"\r\n\r\njson\r\n"))
        XCTAssertTrue(
            fields.contains("name=\"file\"; filename=\"phrase.wav\"\r\nContent-Type: audio/wav"))
        XCTAssertFalse(fields.contains("synthetic-test"))
        XCTAssertEqual(Array(body[(riff + 22)..<(riff + 28)]), [1, 0, 128, 62, 0, 0])
        XCTAssertEqual(Array(body[(riff + 34)..<(riff + 36)]), [16, 0])
        XCTAssertEqual(
            body[(riff + 44)..<(riff + 44 + audio.count * 2)], audio.withUnsafeBytes { Data($0) })
    }

    func testCaptureAndSubmissionBoundsAndHeaderValidation() throws {
        var signal = PCM16(limit: OpenAITranscription.sampleLimit)
        for _ in 0..<(OpenAITranscription.sampleLimit + 200) { signal.append(0.5, at: 16_000) }
        XCTAssertEqual(signal.output.count, 16_000 * 20)
        for samples in [[], [42], [Int16](repeating: 0, count: 2000), signal.output + [200]] {
            XCTAssertThrowsError(
                try OpenAITranscription.request(
                    samples: samples, model: "transcribe", key: "synthetic"))
        }
        for model in [
            "", "sk-not-a-model", "anything\r\nbody", "a/b", String(repeating: "a", count: 97),
        ] {
            XCTAssertThrowsError(
                try OpenAITranscription.request(
                    samples: audio, model: model, key: "synthetic"))
        }
        XCTAssertThrowsError(
            try OpenAITranscription.request(
                samples: audio, model: "gpt-transcribe", key: "x\r\nbad-header"))
        let controller = VoiceController()
        var rejected = false
        controller.recordClip(.continuous) { reply in
            if case .failure = reply { rejected = true }
        }
        XCTAssertTrue(rejected)
        XCTAssertFalse(controller.active)
    }

    func testOnlyFinalJSONTranscriptsSucceed() async throws {
        let text = try await client.transcribe(
            samples: audio, model: "gpt-transcribe", key: "synthetic-ok")
        XCTAssertEqual(text, "Synthetic phrase")
        for test in ["malformed", "oversize", "long", "scalars", "private", "mime", "redirect"] {
            do {
                _ = try await client.transcribe(
                    samples: audio, model: "gpt-transcribe", key: "synthetic-" + test)
                XCTFail("Expected refusal")
            } catch let failure as UserIssue {
                XCTAssertFalse(failure.message.contains("PRIVATE-SYNTHETIC"))
                XCTAssertFalse(failure.message.contains("synthetic-"))
                if test == "redirect" { XCTAssertTrue(failure.message.contains("redirect")) }
            }
            XCTAssertEqual(VoiceProtocol.calls.count("Bearer synthetic-" + test), 1)
        }
        XCTAssertEqual(VoiceProtocol.calls.count("unexpected destination"), 0)
    }

    func testCancellationInterruptsPendingRequest() async throws {
        let job = Task {
            try await client.transcribe(samples: audio, model: "gpt-transcribe", key: "synthetic-block")
        }
        for _ in 0..<100 where VoiceProtocol.calls.count("Bearer synthetic-block") == 0 {
            try await Task.sleep(for: .milliseconds(8))
        }
        job.cancel()
        do {
            _ = try await job.value
            XCTFail("A cancelled upload returned a transcript")
        } catch is CancellationError {}
        for _ in 0..<100 where VoiceProtocol.calls.count("cancelled") == 0 {
            try await Task.sleep(for: .milliseconds(8))
        }
        XCTAssertEqual(VoiceProtocol.calls.count("cancelled"), 1)
    }
}
