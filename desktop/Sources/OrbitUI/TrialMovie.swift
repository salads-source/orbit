import AVFoundation
import AppKit
import SwiftUI

// Keep the caller's erased NSView API, but reject a window frame or arbitrary container.
private protocol TrialHostingSurface {}
extension NSHostingView: TrialHostingSurface {}

/// Records only the opt-in trial's owned SwiftUI subtree. No window, display
/// or audio source is queried. Each appended frame is a fresh AppKit render.
@MainActor final class TrialMovie {
    enum Failure: Error { case destination, surface, encoder, closed }
    private let output: URL
    private var staging: URL?
    private let size: CGSize
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let buffers: AVAssetWriterInputPixelBufferAdaptor
    private weak var source: NSView?
    private var start: CMTime?
    private var latest = CMTime.invalid
    private enum State { case recording, finishing, closed }
    private var state = State.recording

    init(url: URL, size: CGSize) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == "mp4",
            !FileManager.default.fileExists(atPath: url.path)
        else { throw Failure.destination }
        guard let w = Int(exactly: size.width), let h = Int(exactly: size.height),
            (16...2048).contains(w), (16...2048).contains(h)
        else { throw Failure.surface }
        self.size = size
        output = url
        let directory = url.deletingLastPathComponent().appending(path: ".trial-\(UUID())")
        staging = directory
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            writer = try AVAssetWriter(outputURL: directory.appending(path: "clip.mp4"), fileType: .mp4)
            input = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: w * 2, AVVideoHeightKey: h * 2,
                    AVVideoCompressionPropertiesKey: [
                        AVVideoExpectedSourceFrameRateKey: 8, AVVideoMaxKeyFrameIntervalKey: 16,
                        AVVideoAverageBitRateKey: 4_000_000, AVVideoAllowFrameReorderingKey: false,
                    ],
                ])
            input.expectsMediaDataInRealTime = true
            input.mediaTimeScale = 60_000
            buffers = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: w * 2, kCVPixelBufferHeightKey as String: h * 2,
                    kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
                ])
            guard writer.canAdd(input) else { throw Failure.encoder }
            writer.add(input)
            guard writer.startWriting() else { throw Failure.encoder }
            writer.startSession(atSourceTime: .zero)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private var now: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    deinit {
        // No staged media should survive a caller abandoning the trial.
        if let staging { try? FileManager.default.removeItem(at: staging) }
    }

    private func cleanUp() {
        guard let staging else { return }
        try? FileManager.default.removeItem(at: staging)
        self.staging = nil
    }

    func sample(_ view: NSView) throws {
        guard state == .recording else { throw Failure.closed }
        do {
            try Task.checkCancellation()
            guard view is TrialHostingSurface, start == nil || source === view,
                view.bounds == CGRect(origin: .zero, size: size)
            else { throw Failure.surface }
            guard writer.status == .writing else { throw Failure.encoder }
            // Drop a sample rather than stall the main actor or invent a frame later.
            guard input.isReadyForMoreMediaData else { return }
            let clock = now
            let time = CMTimeSubtract(clock, start ?? clock)
            guard !latest.isValid || time > latest else { return }
            try autoreleasepool {
                view.layoutSubtreeIfNeeded()
                guard view.bounds.size == size, let pool = buffers.pixelBufferPool,
                    let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
                else { throw Failure.surface }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                guard let image = bitmap.cgImage else { throw Failure.surface }
                var box: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &box) == kCVReturnSuccess,
                    let pixel = box
                else { throw Failure.encoder }
                try draw(image, into: pixel)
                guard buffers.append(pixel, withPresentationTime: time) else { throw Failure.encoder }
            }
            if start == nil {
                source = view
                start = clock
            }
            latest = time
        } catch {
            cancel()
            throw error
        }
    }

    private func draw(_ image: CGImage, into pixel: CVPixelBuffer) throws {
        guard CVPixelBufferLockBaseAddress(pixel, []) == kCVReturnSuccess else { throw Failure.encoder }
        defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
        let width = CVPixelBufferGetWidth(pixel)
        let height = CVPixelBufferGetHeight(pixel)
        guard let address = CVPixelBufferGetBaseAddress(pixel),
            let context = CGContext(
                data: address, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixel), space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                    | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { throw Failure.encoder }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(rect)
        context.draw(image, in: rect)
    }

    func finish() async throws {
        guard state == .recording else { throw Failure.closed }
        guard let start, writer.status == .writing else {
            cancel()
            throw Failure.encoder
        }
        state = .finishing
        defer {
            state = .closed
            cleanUp()
        }
        writer.endSession(atSourceTime: CMTimeSubtract(now, start))
        input.markAsFinished()
        await withCheckedContinuation { done in
            writer.finishWriting { done.resume() }
        }
        try Task.checkCancellation()
        guard state == .finishing, writer.status == .completed else { throw Failure.encoder }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: writer.outputURL.path)
        // Publish without replacing a file created after recording began.
        try FileManager.default.linkItem(at: writer.outputURL, to: output)
    }

    func cancel() {
        guard state != .closed else { return }
        let writing = state == .recording
        state = .closed
        if writing {
            if writer.status == .writing { writer.cancelWriting() }
            cleanUp()
        }
    }
}
