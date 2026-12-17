import AppKit
import OrbitCore
import PDFKit

/// The window is a local viewer. Only the approved text review can leave
/// this process. There is no link handler, pasteboard path or screen capture.
@MainActor final class PDFReaderWindow: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private let testing: Bool
    let view: PDFView
    var onDismiss: (() -> Void)?
    var onStep: ((Int) -> Void)?
    private var lastScroll = ContinuousClock.now

    init(testing: Bool) {
        self.testing = testing
        let rect = NSRect(x: 0, y: 0, width: 496, height: 596)
        view = ReadingPage(frame: rect)
        panel = NSPanel(
            contentRect: rect,
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
            backing: .buffered, defer: true)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.hidesOnDeactivate = false
        panel.sharingType = .none
        panel.delegate = self
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.contentMinSize = CGSize(width: 280, height: 310)
        panel.contentView = view
        view.displayMode = .singlePage
        view.displayBox = .cropBox
        view.displaysPageBreaks = false
        view.autoScales = true
        view.backgroundColor = .windowBackgroundColor
        (view as? ReadingPage)?.step = { [weak self] delta in
            guard let self, lastScroll.duration(to: .now) > .milliseconds(280) else { return }
            lastScroll = .now
            onStep?(delta)
        }
    }

    func present() {
        guard !testing, !panel.isVisible else { return }
        if let screen = NSApp.windows.first(where: { $0.isVisible && $0.isFloatingPanelWindow })?.screen
            ?? NSScreen.main
        {
            let frame = screen.visibleFrame
            let width = min(frame.width * 0.42, 532)
            let height = min(frame.height - 52, width * 1.26)
            panel.setFrame(
                NSRect(x: frame.minX + 18, y: frame.midY - height / 2, width: width, height: height),
                display: true)
        }
        panel.orderFront(nil)
    }

    func render(_ data: Data?, page: Int, pages: Int, marked: Bool) throws {
        if let data {
            guard let document = PDFDocument(data: data), document.pageCount == pages else {
                throw PDFSourceError.verification
            }
            view.document = document
        }
        guard let item = view.document?.page(at: page - 1) else { throw PDFSourceError.page }
        view.go(to: item)
        view.layoutSubtreeIfNeeded()
        guard view.currentPage === item else { throw PDFSourceError.verification }
        let state = marked ? "Highlighted copy" : "Local PDF"
        panel.title = "\(state)  ·  \(page) of \(pages)"
        view.setAccessibilityLabel(panel.title)
    }

    func displays(page: Int) -> Bool {
        guard let document = view.document, let item = view.currentPage else { return false }
        return document.index(for: item) + 1 == page
    }

    func hide() { panel.orderOut(nil) }

    private var closing = false
    func windowWillClose(_ notification: Notification) {
        closing = true
        defer { closing = false }
        onDismiss?()
    }

    func releaseDocument() {
        panel.delegate = nil
        panel.orderOut(nil)
        view.document = nil
        if !closing { panel.close() }
    }
}

private extension NSWindow {
    var isFloatingPanelWindow: Bool { (self as? NSPanel)?.isFloatingPanel == true }
}

private final class ReadingPage: PDFView {
    var step: ((Int) -> Void)?
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, bounds.contains(convert(point, from: superview)) else { return nil }
        return self
    }
    override func scrollWheel(with event: NSEvent) {
        guard event.momentumPhase.isEmpty, event.scrollingDeltaY != 0 else { return }
        step?(event.scrollingDeltaY < 0 ? 1 : -1)
    }
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override var acceptsFirstResponder: Bool { false }
}
