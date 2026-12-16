import AppKit
import CryptoKit
import OrbitCore
import OrbitPrivacy
import ScreenCaptureKit

/// A separate observation backend with no input or Accessibility handles.
/// Empty display regions remain black. Never construct an exclusion filter.
public actor DisplayCapture {
    public nonisolated let grant: DisplaySelection
    public init(_ grant: DisplaySelection) { self.grant = grant }

    private static func content() async throws -> SCShareableContent {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() else {
            throw UserIssue("Allow Screen Recording in Permissions, then choose your displays again.")
        }
        return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    }

    private static func catalog(_ content: SCShareableContent, registered: Set<String>) throws
        -> DisplayCatalog
    {
        let screens = try content.displays.map { display -> DisplayScreen in
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(display.displayID)?.takeRetainedValue(),
                Rect(display.frame).valid
            else {
                throw UserIssue("The display identity is unavailable.")
            }
            return DisplayScreen(
                id: display.displayID, frame: display.frame,
                uuid: CFUUIDCreateString(nil, uuid) as String)
        }
        let windows = content.windows.compactMap { window -> DisplayWindow? in
            guard window.isOnScreen, window.windowLayer == 0, Rect(window.frame).valid,
                let owner = window.owningApplication, owner.processID != getpid(),
                DisplaySafety.permitted(owner.bundleIdentifier, registered: registered),
                let process = NSRunningApplication(processIdentifier: owner.processID),
                !process.isTerminated, process.activationPolicy == .regular,
                process.bundleIdentifier == owner.bundleIdentifier
            else { return nil }
            return DisplayWindow(
                id: window.windowID, pid: owner.processID,
                bundle: owner.bundleIdentifier, name: owner.applicationName, frame: window.frame)
        }
        return DisplayCatalog(screens: screens, windows: windows)
    }

    public static func available() async throws -> DisplayCatalog {
        let handlers = await DisplaySafety.webHandlers
        let current = try await content()
        return try catalog(current, registered: handlers)
    }

    /// Validate the assignment before and after capture. The number of displays
    /// and the size of the combined raster are bounded before allocation.
    public func observe(shareImage: Bool) async throws -> RawView {
        let handlers = await DisplaySafety.webHandlers
        let before = try await Self.content()
        guard try Self.catalog(before, registered: handlers).matches(grant) else {
            throw UserIssue("A selected window or display changed. Choose displays again.")
        }
        let layout = try DisplayLayout(screens: grant.screens)
        guard
            let canvas = CGContext(
                data: nil, width: layout.width, height: layout.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else {
            throw UserIssue("A local display image could not be allocated.")
        }
        canvas.setFillColor(CGColor(gray: 0, alpha: 1))
        canvas.fill(CGRect(x: 0, y: 0, width: layout.width, height: layout.height))
        for screen in grant.screens {
            try Task.checkCancellation()
            let authorized = grant.windows.filter { $0.frame.intersects(screen.frame) }
            if authorized.isEmpty { continue }
            let windows = before.windows.filter { candidate in
                authorized.contains { selection in
                    selection.id == candidate.windowID
                        && selection.pid == candidate.owningApplication?.processID
                        && selection.bundle == candidate.owningApplication?.bundleIdentifier
                }
            }
            let rect = layout.destination(screen.frame)
            guard let display = before.displays.first(where: { $0.displayID == screen.id }),
                !windows.isEmpty, windows.count == authorized.count, Rect(rect).valid,
                CGPreflightScreenCaptureAccess()
            else {
                throw UserIssue("An included window is no longer available.")
            }
            let filter = SCContentFilter(display: display, including: windows)
            if #available(macOS 14.2, *) { filter.includeMenuBar = false }
            let config = SCStreamConfiguration()
            config.capturesAudio = false
            config.showsCursor = false
            config.ignoreShadowsDisplay = true
            config.width = Int(rect.width)
            config.height = Int(rect.height)
            let pixels = try await SCScreenshotManager.captureImage(
                contentFilter: filter, configuration: config)
            guard Double(pixels.width) == rect.width, Double(pixels.height) == rect.height else {
                throw UserIssue("Screen scaling changed during capture.")
            }
            canvas.draw(pixels, in: rect)
        }
        let after = try await Self.content()
        guard try Self.catalog(after, registered: handlers).matches(grant),
            let frame = canvas.makeImage()
        else {
            throw UserIssue("The display changed during capture. Review the selection again.")
        }
        try Task.checkCancellation()
        let observation = try Self.observation(
            frame, layout: layout, target: grant.target, shareImage: shareImage)
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() else { throw CancellationError() }
        return observation
    }

    static func observation(_ image: CGImage, layout: DisplayLayout, target: String, shareImage: Bool)
        throws -> RawView
    {
        let width = Int(layout.logical.width), height = Int(layout.logical.height)
        let ocr = LocalOCR.recognize(image, width: width, height: height)
        guard ocr.ocrComplete else { throw UserIssue("Display text could not be checked locally.") }
        let visible = ocr.ocr.enumerated().map { index, element in
            Element(
                id: "volatile_line_" + String(index), role: "ocr", text: element.text,
                bounds: element.bounds, sensitive: element.sensitive)
        }
        let data = try Wire.encode(visible)
        guard data.count <= 410_000 else { throw UserIssue("Too much text. Select fewer windows.") }
        let fingerprint = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let encoded = shareImage ? WindowCapture.encode(image)?.base64EncodedString() : nil
        return RawView(
            target: target, generation: 1, fingerprint: fingerprint, width: width, height: height,
            scale: Double(image.width) / Double(width), origin: "", elements: visible,
            image: encoded, source: "display", recognition: .init(ocrComplete: true, ocr: visible))
    }
}
