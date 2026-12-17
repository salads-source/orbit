import Foundation
import OrbitCore
import OrbitWhisper

/// An explicit, one-shot request. No planner client, transcript streaming,
/// shared cookie jar, background transfer, redirect or retry path.
public struct OpenAITranscription: Sendable {
    public static let endpoint = "https://api.openai.com/v1/audio/transcriptions"
    public static let maxSeconds = 20
    static let sampleLimit = maxSeconds * 16_000
    private static let responseLimit = 65_536
    private let transport: URLProtocol.Type?

    public init() { transport = nil }
    init(transport: URLProtocol.Type) { self.transport = transport }

    public static func validModel(_ model: String) -> Bool {
        let lower = model.lowercased()
        return !lower.hasPrefix("sk-") && !lower.hasPrefix("sess-")
            && model.utf8.count <= 96
            && model.wholeMatch(of: /[a-zA-Z][a-zA-Z0-9_.-]*/) != nil
    }

    static func request(samples: [Int16], model: String, key: String) throws -> URLRequest {
        guard let url = URL(string: endpoint), validModel(model) else {
            throw UserIssue("Choose a valid transcription model in Voice settings.")
        }
        guard (1...8192).contains(key.utf8.count), key.utf8.allSatisfy({ (33...126).contains($0) })
        else {
            throw UserIssue("Save a valid OpenAI voice key in Voice settings.")
        }
        guard samples.count <= sampleLimit, let wav = try? Whisper.wav(samples) else {
            throw UserIssue("Record a short, audible phrase and try again.")
        }
        let boundary = UUID().uuidString
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(
                contentsOf:
                    "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
                    .utf8)
        }
        field("model", model)
        field("response_format", "json")
        body.append(
            contentsOf:
                "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"phrase.wav\"\r\nContent-Type: audio/wav\r\n\r\n"
                .utf8)
        body.append(wav)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
        var request = URLRequest(
            url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.httpBody = body
        return request
    }

    public func transcribe(samples: [Int16], model: String, key: String) async throws -> String {
        try Task.checkCancellation()
        let request = try Self.request(samples: samples, model: model, key: key)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForResource = 30
        if let transport { configuration.protocolClasses = [transport] }
        let session = URLSession(
            configuration: configuration, delegate: VoiceDestination(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse, http.url == request.url else {
                    throw UserIssue("OpenAI returned an unexpected voice response.")
                }
                switch http.statusCode {
                case 200: break
                case 300...399: throw UserIssue("Orbit blocked a redirect of your voice request.")
                case 401, 403:
                    throw UserIssue("OpenAI denied access. Check the separate key in Voice settings.")
                case 400, 404: throw UserIssue("Check the OpenAI transcription model in Voice settings.")
                case 429: throw UserIssue("OpenAI voice quota or usage limit reached.")
                default: throw UserIssue("OpenAI could not transcribe this phrase.")
                }
                guard http.mimeType == "application/json",
                    http.expectedContentLength <= Self.responseLimit
                else { throw UserIssue("Unexpected OpenAI transcription response.") }
                var data = Data()
                for try await byte in bytes {
                    guard data.count < Self.responseLimit else {
                        throw UserIssue("The transcription response was too large.")
                    }
                    data.append(byte)
                }
                try Task.checkCancellation()
                return try Self.finalText(data)
            } onCancel: {
                session.invalidateAndCancel()
            }
        } catch {
            try Task.checkCancellation()
            throw (error as? UserIssue) ?? UserIssue("The voice request failed. No automatic retry.")
        }
    }

    private static func finalText(_ data: Data) throws -> String {
        struct Response: Decodable { let text: String }
        guard
            let text = try? JSONDecoder().decode(Response.self, from: data).text
                .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
            text.unicodeScalars.count <= 4096,
            text.unicodeScalars.allSatisfy({
                !CharacterSet.controlCharacters.contains($0)
                    || CharacterSet.whitespacesAndNewlines.contains($0)
            })
        else { throw UserIssue("No usable final transcript was returned.") }
        // Preserve the words as one editable phrase.
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

final class VoiceDestination: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler:
            @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let tls = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        completionHandler(tls ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
