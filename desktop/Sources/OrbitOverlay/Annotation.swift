import AppKit
import OrbitCore
import SwiftUI

/// A transparent, click-through annotation. It never moves the system pointer.
@MainActor public final class Annotation {
    private var panel: NSPanel?
    private var dismissal: Task<Void, Never>?
    private var owner: String?

    public init() {}

    public func mark(_ box: CGRect, label: String, owner: String) {
        hide()
        guard box.width > 0, box.height > 0, let primary = NSScreen.screens.first else { return }
        let native = Self.convert(box, primaryHeight: primary.frame.height).insetBy(dx: -10, dy: -10)
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(native) }) else { return }
        let bounds = native.intersection(screen.frame)
        let canvas = bounds.insetBy(dx: -66, dy: -42).intersection(screen.frame)
        let view = Highlight(
            bounds: CGRect(
                x: bounds.minX - canvas.minX,
                y: canvas.maxY - bounds.maxY,
                width: bounds.width, height: bounds.height),
            label: label)
        let window = NSPanel(
            contentRect: canvas, styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.level = .floating
        window.hasShadow = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hidesOnDeactivate = false
        window.sharingType = .none
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.contentView = NSHostingView(rootView: view)
        window.orderFrontRegardless()
        panel = window
        self.owner = owner
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1.4)) } catch { return }
            self?.hide()
        }
    }

    public func hide(owner: String? = nil) {
        guard owner == nil || owner == self.owner else { return }
        dismissal?.cancel()
        dismissal = nil
        panel?.orderOut(nil)
        panel = nil
        self.owner = nil
    }

    public nonisolated static func convert(_ box: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: box.minX, y: primaryHeight - box.maxY, width: box.width, height: box.height)
    }
}

private struct Highlight: View {
    let bounds: CGRect
    let label: String
    @State private var visible = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let color = Color(red: 0.03, green: 0.57, blue: 0.53)
    var body: some View {
        GeometryReader { proxy in
            ZStack {
                RoundedRectangle(cornerRadius: 9)
                    .stroke(color, lineWidth: 2.5)
                    .frame(width: bounds.width, height: bounds.height)
                    .position(x: bounds.midX, y: bounds.midY)
                Image(systemName: "location.north.fill")
                    .rotationEffect(.degrees(-28)).font(.system(size: 19, weight: .bold))
                    .foregroundStyle(.white).padding(6).background(color, in: Circle())
                    .position(x: bounds.maxX - 6, y: bounds.maxY - 6)
                Text(label).font(.callout.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(color, in: Capsule())
                    .position(
                        x: max(52, min(proxy.size.width - 52, bounds.midX)),
                        y: bounds.minY > 29 ? bounds.minY - 17 : bounds.maxY + 17)
            }
            .opacity(visible ? 1 : 0)
            .scaleEffect(visible || reduceMotion ? 1 : 0.97)
            .onAppear { withAnimation(.easeOut(duration: reduceMotion ? 0 : 0.12)) { visible = true } }
        }
    }
}
