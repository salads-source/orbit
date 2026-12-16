import CoreGraphics
import Foundation
import OrbitCore

/// Pure pointer/viewport geometry shared by the mask inspector and its tests.
public struct MaskGeometry: Sendable {
    public let size: CGSize
    public let scale: CGFloat
    public init(size: CGSize, scale: CGFloat) {
        self.size = size
        self.scale = max(0.001, scale)
    }

    public enum Gesture: Equatable, Sendable {
        case draw
        case move(Int)
        case resize(Int)
    }

    public func operation(at point: CGPoint, masks: [Rect]) -> Gesture {
        for i in masks.indices.reversed() {
            let rect = masks[i].cg
            let handle = CGRect(
                x: rect.maxX - 8 / scale, y: rect.maxY - 8 / scale,
                width: 16 / scale, height: 16 / scale)
            if handle.contains(point) { return .resize(i) }
            if rect.contains(point) { return .move(i) }
        }
        return .draw
    }

    public func modify(_ operation: Gesture, from: CGPoint, to: CGPoint, original: [Rect]) -> [Rect] {
        let canvas = CGRect(origin: .zero, size: size)
        guard size.width >= 4, size.height >= 4,
            [from.x, from.y, to.x, to.y].allSatisfy(\.isFinite)
        else { return original }
        var copy = original
        switch operation {
        case .draw:
            guard original.count < 128 else { return original }
            let box = CGRect(
                x: min(from.x, to.x), y: min(from.y, to.y),
                width: abs(from.x - to.x), height: abs(from.y - to.y)
            ).intersection(canvas)
            if box.width >= 4, box.height >= 4 { copy.append(Rect(box.integral)) }
        case .move(let index):
            guard original.indices.contains(index) else { return original }
            let old = original[index]
            let left = max(0, min(old.x + to.x - from.x, size.width - old.width))
            let top = max(0, min(old.y + to.y - from.y, size.height - old.height))
            copy[index] = Rect(x: left.rounded(), y: top.rounded(), width: old.width, height: old.height)
        case .resize(let index):
            guard original.indices.contains(index) else { return original }
            let r = original[index]
            let width = min(max(4, to.x - r.x), size.width - r.x)
            let height = min(max(4, to.y - r.y), size.height - r.y)
            guard width > 0, height > 0 else { return original }
            copy[index] = Rect(x: r.x, y: r.y, width: ceil(width), height: ceil(height))
        }
        return copy
    }

    /// Preserve the original coordinates and scaled area after a resize.
    public func suggested(_ saved: MaskSet) -> MaskSet {
        var proposed = saved
        if let w = saved.referenceWidth, let h = saved.referenceHeight, w > 0, h > 0 {
            proposed.rectangles = saved.rectangles.map { r in
                let scaled = CGRect(
                    x: r.x * size.width / w, y: r.y * size.height / h,
                    width: r.width * size.width / w, height: r.height * size.height / h)
                return Rect(r.cg.union(scaled).integral.intersection(CGRect(origin: .zero, size: size)))
            }
        }
        proposed.referenceWidth = size.width
        proposed.referenceHeight = size.height
        return proposed
    }
}
