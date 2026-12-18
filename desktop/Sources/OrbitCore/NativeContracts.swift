import CoreGraphics
import Foundation

/// Coordinates are logical points, from the top-left of a single captured viewport.
public struct Rect: Codable, Equatable, Sendable, Hashable {
    public var x, y, width, height: Double
    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
    public init(_ r: CGRect) { self.init(x: r.minX, y: r.minY, width: r.width, height: r.height) }
    public var cg: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    public var valid: Bool {
        [x, y, width, height].allSatisfy(\.isFinite) && width > 0 && height > 0
    }
}

public struct Element: Codable, Sendable, Equatable {
    public let id: String
    public let role: String
    public let text: String
    public let bounds: Rect?
    public let sensitive: Bool
    /// Absent means the target didn't report the state. A false value is evidence.
    public let enabled, selected, expanded, focused: Bool?
    public init(
        id: String, role: String, text: String, bounds: Rect? = nil, sensitive: Bool = false,
        enabled: Bool? = nil, selected: Bool? = nil, expanded: Bool? = nil, focused: Bool? = nil
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.bounds = bounds
        self.sensitive = sensitive
        self.enabled = sensitive ? nil : enabled
        self.selected = sensitive ? nil : selected
        self.expanded = sensitive ? nil : expanded
        self.focused = sensitive ? nil : focused
    }

    public var stateDescription: String {
        describeControl(enabled: enabled, selected: selected, expanded: expanded, focused: focused)
    }
}

/// Format only the four platform flags, identically in the local prompt and inspector.
func describeControl(enabled: Bool?, selected: Bool?, expanded: Bool?, focused: Bool?) -> String {
    [
        enabled.map { $0 ? "Enabled" : "Disabled" },
        selected.map { $0 ? "Selected" : "Not selected" },
        expanded.map { $0 ? "Expanded" : "Collapsed" },
        focused.map { $0 ? "Focused" : "Not focused" },
    ].compactMap { $0 }.joined(separator: " · ")
}

public struct OCRResult: Codable, Sendable {
    public let ocrComplete: Bool
    public let ocr: [Element]
    public init(ocrComplete: Bool, ocr: [Element]) {
        self.ocrComplete = ocrComplete
        self.ocr = ocr
    }
    public static let unavailable = OCRResult(ocrComplete: false, ocr: [])
}

public struct RawView: Encodable, Sendable {
    public let target: String
    public let generation: Int
    public let fingerprint: String
    public let width: Int
    public let height: Int
    public let scale: Double
    public let origin: String
    public let elements: [Element]
    public let image: String?
    public let source: String
    public let ocrComplete: Bool
    public let ocr: [Element]
    public init(
        target: String, generation: Int, fingerprint: String, width: Int, height: Int,
        scale: Double, origin: String, elements: [Element], image: String? = nil,
        source: String, recognition: OCRResult = .unavailable
    ) {
        self.target = target
        self.generation = generation
        self.fingerprint = fingerprint
        self.width = width
        self.height = height
        self.scale = scale
        self.origin = origin
        self.elements = elements
        self.image = image
        self.source = source
        self.ocrComplete = recognition.ocrComplete
        self.ocr = recognition.ocr
    }
}

public struct Action: Codable, Sendable {
    public enum Verb: String, Codable, Sendable {
        case click, doubleClick = "double_click", type, press, scroll, drag, select, navigate
        case openApplication = "open_application", focusWindow = "focus_window"
        case wait, read, extract, highlight, askUser = "ask_user", finish
        public var mutates: Bool {
            switch self {
            case .wait, .read, .extract, .highlight, .askUser, .finish: false
            default: true
            }
        }
    }
    public struct Target: Codable, Sendable {
        public enum Kind: String, Codable, Sendable { case element, point, application }
        public let type: Kind
        public let id: String?
        public let x: Double?
        public let y: Double?
    }
    public let action: Verb
    public let observationId: String
    public let target: Target?
    public let value: String?
    public let expectedResult: String
}

public struct Receipt: Encodable, Sendable {
    public enum Verification: String, Encodable, Sendable {
        case verified = "VERIFIED", failed = "FAILED", inconclusive = "INCONCLUSIVE"
    }
    public let verified: Verification
    public let detail: String
    public init(_ verified: Verification, _ detail: String) {
        self.verified = verified
        self.detail = detail
    }
}

public struct NativeRequest: Codable, Sendable {
    public enum Operation: String, Codable, Sendable { case observe, execute, close, ocr, infer }
    public let localInput: LocalInput?
    public let requestId: String
    public let taskId: String
    public let target: String
    public let operation: Operation
    public let mode: Mode?
    public let action: Action?
    public let generation: Int?
    public let fingerprint: String?
    public let approvalNonce: String?
    public let shareImage: Bool?
    public let image: String?
    public let width: Int?
    public let height: Int?
}
