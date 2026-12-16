import CoreGraphics
import Foundation
import ImageIO
import OrbitCore
import OrbitPrivacy
import ScreenCaptureKit
import UniformTypeIdentifiers

public struct WindowIdentity: Sendable {
    public let pid: pid_t
    public let frame: CGRect
    public let title: String
    public init(pid: pid_t, frame: CGRect, title: String) {
        self.pid = pid
        self.frame = frame
        self.title = title
    }
}

public struct ImageObservation: Sendable {
    public let encoded: String
    public let scale: Double
    public let recognition: OCRResult
}

public actor WindowCapture {
    private var pinnedWindow: CGWindowID?
    public init() {}

    public func capture(_ identity: WindowIdentity) async throws -> ImageObservation? {
        guard CGPreflightScreenCaptureAccess() else {
            throw UserIssue("Screen recording is unavailable. Reauthorize it or disable images.")
        }
        let content = try await SCShareableContent.excludingDesktopWindows(
            true, onScreenWindowsOnly: false)
        let matches = content.windows.filter {
            $0.owningApplication?.processID == identity.pid && Self.matches($0.frame, identity.frame)
                && ($0.title ?? "") == identity.title
                && (pinnedWindow == nil || $0.windowID == pinnedWindow)
        }
        guard matches.count == 1, let selected = matches.first, !Task.isCancelled else {
            throw UserIssue("The assigned window could not be identified unambiguously.")
        }
        pinnedWindow = selected.windowID
        let filter = SCContentFilter(desktopIndependentWindow: selected)
        let configuration = SCStreamConfiguration()
        let width = Int(identity.frame.width.rounded())
        let height = Int(identity.frame.height.rounded())
        guard (1...65536).contains(width), (1...65536).contains(height) else {
            throw UserIssue("Window geometry is invalid.")
        }
        let scale = min(1800 / Double(max(width, height)), Double(filter.pointPixelScale))
        configuration.width = max(1, Int((Double(width) * scale).rounded()))
        configuration.height = max(1, Int((Double(height) * scale).rounded()))
        configuration.showsCursor = false
        configuration.capturesAudio = false
        configuration.ignoreShadowsSingleWindow = true
        let frame = try await SCScreenshotManager.captureImage(
            contentFilter: filter, configuration: configuration)
        guard !Task.isCancelled, CGPreflightScreenCaptureAccess() else { throw CancellationError() }
        let recognition = LocalOCR.recognize(frame, width: width, height: height)
        guard recognition.ocrComplete, let bytes = Self.encode(frame), !Task.isCancelled else {
            return nil
        }
        return ImageObservation(
            encoded: bytes.base64EncodedString(), scale: Double(frame.width) / Double(width),
            recognition: recognition)
    }

    static func matches(_ current: CGRect, _ expected: CGRect) -> Bool {
        [
            current.minX - expected.minX, current.minY - expected.minY,
            current.width - expected.width, current.height - expected.height,
        ].allSatisfy { abs($0) < 1 }
    }

    static func encode(_ image: CGImage) -> Data? {
        let bytes = NSMutableData()
        guard
            let writer = CGImageDestinationCreateWithData(
                bytes, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer), bytes.length < 2_100_000 else { return nil }
        return bytes as Data
    }
}
