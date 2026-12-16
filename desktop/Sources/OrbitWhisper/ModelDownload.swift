import Darwin
import Foundation
import os

/// The returned temporary file belongs to the caller and is always removed or moved.
protocol ModelTransport: Sendable {
    func fetch(_ model: SpeechModel, progress: @escaping @Sendable (Int64) -> Void) async throws -> URL
}

struct WeightDownload: ModelTransport {
    static func permitted(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", let host = url.host?.lowercased(),
            url.user == nil, url.password == nil, url.port == nil || url.port == 443
        else { return false }
        return host == "huggingface.co" || host.hasSuffix(".huggingface.co") || host.hasSuffix(".hf.co")
    }

    func fetch(_ model: SpeechModel, progress: @escaping @Sendable (Int64) -> Void) async throws -> URL {
        try Task.checkCancellation()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 45
        configuration.timeoutIntervalForResource = 900
        let request = URLRequest(url: model.remote, cachePolicy: .reloadIgnoringLocalCacheData)
        let active = OSAllocatedUnfairLock<URLSessionDownloadTask?>(initialState: nil)
        let temp = try await withTaskCancellationHandler {
            do {
                return try await withCheckedThrowingContinuation { continuation in
                    let delegate = Transfer(model, update: progress, completion: continuation)
                    let session = URLSession(
                        configuration: configuration, delegate: delegate, delegateQueue: nil)
                    let task = session.downloadTask(with: request)
                    active.withLock { $0 = task }
                    if Task.isCancelled { task.cancel() } else { task.resume() }
                }
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            let task = active.withLock { $0 }
            task?.cancel()
        }
        if Task.isCancelled {
            _ = unlink(temp.path)
            throw CancellationError()
        }
        return temp
    }
}

/// A delegate-only task receives incremental progress and enforces redirects before following them.
/// The session serialises callbacks. Completion arrives exactly once, including after cancellation.
private final class Transfer: NSObject, URLSessionDownloadDelegate {
    let limit: Int64
    let update: @Sendable (Int64) -> Void
    let completion: CheckedContinuation<URL, any Error>
    private let outcome = OSAllocatedUnfairLock<Result<URL, WhisperError>>(
        initialState: .failure(.download))

    init(
        _ model: SpeechModel, update: @escaping @Sendable (Int64) -> Void,
        completion: CheckedContinuation<URL, any Error>
    ) {
        limit = model.bytes
        self.update = update
        self.completion = completion
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(WeightDownload.permitted(request.url) ? request : nil)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > limit || totalBytesExpectedToWrite > limit {
            outcome.withLock { $0 = .failure(.untrustedDownload) }
            downloadTask.cancel()
            return
        }
        // At most 200 updates, regardless of the number of TCP fragments.
        let stride = max(1, limit / 200)
        if totalBytesWritten / stride > (totalBytesWritten - bytesWritten) / stride {
            update(min(totalBytesWritten, limit - 1))
        }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let http = downloadTask.response as? HTTPURLResponse, http.statusCode == 200,
            WeightDownload.permitted(http.url),
            http.expectedContentLength < 0 || http.expectedContentLength == limit
        else {
            outcome.withLock { $0 = .failure(.untrustedDownload) }
            return
        }
        // Foundation deletes its download file on return from this callback.
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        do {
            try FileManager.default.moveItem(at: location, to: file)
            outcome.withLock { $0 = .success(file) }
        } catch {
            outcome.withLock { $0 = .failure(.storage) }
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
    ) {
        defer { session.finishTasksAndInvalidate() }
        switch outcome.withLock({ $0 }) {
        case .success(let file):
            if error == nil {
                completion.resume(returning: file)
            } else {
                _ = unlink(file.path)
                completion.resume(throwing: WhisperError.download)
            }
        case .failure(let failure):
            completion.resume(throwing: failure)
        }
    }
}
