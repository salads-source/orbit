import AppKit
import ApplicationServices
import Foundation
import OrbitCore

/// The reference is opaque outside this module. Selection never follows the newly active window.
public struct WindowChoice: Identifiable, @unchecked Sendable {
    public let id: UUID
    public let title: String
    let owner: pid_t
    let window: AXUIElement
    // Bind the first read after a launch or an automatic window selection. No
    // document name or URL crosses the module boundary for this check.
    var identityDigest: String?

    package var boundToDocument: Bool { identityDigest != nil }

    package func belongs(to pid: pid_t) -> Bool { owner == pid }

    package func matchesLaunch(owner: pid_t, document: String, title: String, identifier: String)
        -> Bool
    {
        guard let identityDigest, owner == self.owner else { return false }
        return identityDigest == Self.digest(document: document, title: title, identifier: identifier)
    }

    static func digest(document: String, title: String, identifier: String) -> String? {
        guard !document.isEmpty || !title.isEmpty || !identifier.isEmpty else { return nil }
        return try? NativeIdentity.fingerprint([document, title, identifier])
    }

    /// Called off the main actor. Store a digest of the identified window
    /// only. No descendants, pixels or control values are requested.
    func bound() throws -> Self {
        func sample() throws -> String? {
            let value = try WindowMetadata.read(window)
            return Self.digest(
                document: value.document, title: value.title, identifier: value.identifier)
        }
        guard AXIsProcessTrusted(), window.pid == owner, window.role == kAXWindowRole,
            !window.bool(kAXMinimizedAttribute), !window.bool(kAXModalAttribute),
            let digest = try sample(), try sample() == digest, window.pid == owner
        else {
            throw UserIssue(
                "I couldn’t confirm the same document. Check the target or choose a window from the target menu."
            )
        }
        var copy = self
        copy.identityDigest = digest
        return copy
    }

    package func bindingDocument() async throws -> Self {
        try await Task.detached { try self.bound() }.value
    }

    /// Lookups have fresh UI identifiers. Compare the underlying pin without
    /// exposing AX handles, titles or geometry outside this module.
    package func matches(_ other: WindowChoice) -> Bool {
        owner == other.owner && CFEqual(window, other.window)
    }

    /// Tabs in a native editor can replace the document in the same AX window.
    /// A pair of unknown document identities is never a match.
    package func matchesDocument(_ other: WindowChoice) -> Bool {
        guard let identityDigest else { return false }
        return matches(other) && identityDigest == other.identityDigest
    }
}

public struct NativeTarget: Sendable {
    public let bundle: String
    public let application: URL
    public let requireStopped: Bool
    public var window: WindowChoice?
    public init(
        bundle: String, application: URL, window: WindowChoice? = nil,
        requireStopped: Bool = false
    ) {
        self.bundle = bundle
        self.application = application.standardizedFileURL.resolvingSymlinksInPath()
        self.window = window
        self.requireStopped = requireStopped
    }

    func process() throws -> NSRunningApplication? {
        guard !bundle.isEmpty, bundle != Bundle.main.bundleIdentifier,
            application.pathExtension == "app", Bundle(url: application)?.bundleIdentifier == bundle
        else {
            throw UserIssue("The selected application identity changed.")
        }
        let matches = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
            .filter {
                $0.bundleURL?.standardizedFileURL.resolvingSymlinksInPath() == application
                    && !$0.isTerminated
            }
        guard matches.count <= 1 else { throw UserIssue("Several copies of this app are running.") }
        return matches.first
    }

    /// Resolve one opaque AX handle. Automatic commands don't enumerate
    /// window titles, read controls or activate the target to make a selection.
    public func focusedWindow(pid expected: pid_t, allowSingleInactive: Bool = false)
        async throws -> WindowChoice
    {
        try await Task.detached {
            guard AXIsProcessTrusted() else {
                throw UserIssue(
                    "Check Accessibility for this copy of \(Brand.name) in Settings → Permissions.")
            }
            guard let running = try process(), running.processIdentifier == expected else {
                throw UserIssue("The app closed or restarted. Check its window and try again.")
            }
            let root = AXUIElementCreateApplication(expected)
            AXUIElementSetMessagingTimeout(root, 0.35)
            let selection = WindowResolution.stable(
                focus: { () -> (AXError, AXUIElement?) in
                    var value: CFTypeRef?
                    let status = AXUIElementCopyAttributeValue(
                        root, kAXFocusedWindowAttribute as CFString, &value)
                    guard status == .success, let value,
                        CFGetTypeID(value) == AXUIElementGetTypeID()
                    else { return (status, nil) }
                    return (status, (value as! AXUIElement))
                },
                inactive: { allowSingleInactive && !running.isActive && !running.isHidden },
                windows: { root.descendants(kAXWindowsAttribute, limit: 2) },
                usable: { window, single in
                    guard window.pid == expected, window.role == kAXWindowRole,
                        let frame = window.frame, !frame.isEmpty,
                        !window.bool(kAXMinimizedAttribute), !window.bool(kAXModalAttribute)
                    else { return false }
                    if !single { return true }
                    return window.text(kAXSubroleAttribute) == kAXStandardWindowSubrole
                        && (window.attribute(kAXMinimizedAttribute) as? Bool) == false
                }, same: { CFEqual($0, $1) })
            guard let window = selection, !running.isTerminated, AXIsProcessTrusted()
            else {
                throw UserIssue(
                    "Orbit couldn’t identify one stable window. Choose the app and window in the target menu."
                )
            }
            return WindowChoice(id: UUID(), title: "Current window", owner: expected, window: window)
        }.value
    }

    public func choices() async throws -> [WindowChoice] {
        try await Task.detached {
            guard AXIsProcessTrusted(), let process = try process() else { return [] }
            let pid = process.processIdentifier
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.35)
            return app.descendants(kAXWindowsAttribute, limit: 48).enumerated().compactMap {
                index, window in
                guard window.role == kAXWindowRole, window.frame != nil,
                    !window.bool(kAXMinimizedAttribute)
                else { return nil }
                let title = String(window.text(kAXTitleAttribute).prefix(150))
                return WindowChoice(
                    id: UUID(), title: title.isEmpty ? "Window \(index + 1)" : title,
                    owner: pid, window: window)
            }
        }.value
    }
}

/// Some apps expose linked controls only through a whole-attribute read.
/// Never accept a partial list or try another request after a messaging failure.
enum NativeLinks {
    static func read<Handle>(
        limit: Int, slice: (Int) -> (AXError, [Handle]?),
        count: () -> (AXError, Int), all: () -> (AXError, [Handle]?)
    ) -> [Handle] {
        guard (1...8).contains(limit) else { return [] }
        let (status, items) = slice(limit + 1)
        switch status {
        case .success:
            guard let items, items.count <= limit else { return [] }
            return items
        case .attributeUnsupported, .illegalArgument, .notImplemented:
            let (countStatus, expected) = count()
            guard countStatus == .success, (1...limit).contains(expected) else { return [] }
            let (allStatus, values) = all()
            guard allStatus == .success, let values, values.count == expected else { return [] }
            return values
        default: return []
        }
    }
}

extension AXUIElement {
    func attribute(_ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, key as CFString, &value) == .success else {
            return nil
        }
        return value
    }

    func element(_ key: String) -> AXUIElement? {
        guard let value = attribute(key), CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    func descendants(_ key: String, limit: Int) -> [AXUIElement] {
        guard limit > 0 else { return [] }
        var values: CFArray?
        guard AXUIElementCopyAttributeValues(self, key as CFString, 0, limit, &values) == .success,
            let children = values as? [AXUIElement]
        else { return [] }
        return children
    }

    /// Duplicate stable IDs are demoted to volatile references in the tree.
    /// They must never be mistaken for a truly anonymous output.
    var hasNoIdentifier: Bool {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(self, kAXIdentifierAttribute as CFString, &value) {
        case .attributeUnsupported, .noValue: return true
        case .success: return value as? String == ""
        default: return false
        }
    }

    func relatedControls(limit: Int) -> [AXUIElement] {
        let key = kAXLinkedUIElementsAttribute as CFString
        let links: [AXUIElement] = NativeLinks.read(
            limit: limit,
            slice: { size in
                var values: CFArray?
                let status = AXUIElementCopyAttributeValues(self, key, 0, size, &values)
                return (status, values as? [AXUIElement])
            },
            count: {
                var size = 0
                let status = AXUIElementGetAttributeValueCount(self, key, &size)
                return (status, size)
            },
            all: {
                var values: CFTypeRef?
                let status = AXUIElementCopyAttributeValue(self, key, &values)
                return (status, values as? [AXUIElement])
            })
        var unique: [AXUIElement] = []
        for link in links where !unique.contains(where: { CFEqual($0, link) }) {
            unique.append(link)
        }
        return unique
    }

    var role: String { text(kAXRoleAttribute) }
    var pid: pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(self, &pid) == .success ? pid : nil
    }
    func text(_ key: String) -> String { attribute(key) as? String ?? "" }
    func bool(_ key: String) -> Bool { (attribute(key) as? Bool) == true }
    func number(_ key: String) -> Double? { (attribute(key) as? NSNumber)?.doubleValue }

    private func read<T>(_ key: String, _ type: AXValueType, into value: inout T) -> Bool {
        guard let raw = attribute(key), CFGetTypeID(raw) == AXValueGetTypeID() else { return false }
        let boxed = raw as! AXValue
        guard AXValueGetType(boxed) == type else { return false }
        return withUnsafeMutablePointer(to: &value) { AXValueGetValue(boxed, type, $0) }
    }

    var frame: CGRect? {
        var point = CGPoint.zero
        var size = CGSize.zero
        guard read(kAXPositionAttribute, .cgPoint, into: &point),
            read(kAXSizeAttribute, .cgSize, into: &size),
            point.x.isFinite, point.y.isFinite, size.width > 0, size.height > 0,
            size.width <= 65536, size.height <= 65536
        else { return nil }
        return CGRect(origin: point, size: size)
    }

    var protected: Bool {
        let hint = (text(kAXSubroleAttribute) + " " + text(kAXDescriptionAttribute)).lowercased()
        return hint.contains("secure") || hint.contains("password") || bool("AXProtectedContent")
    }

    func set(_ key: String, _ value: CFTypeRef, validate: () throws -> Void) throws {
        var canSet = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(self, key as CFString, &canSet) == .success,
            canSet.boolValue
        else {
            throw UserIssue("The selected control is read-only.")
        }
        try Task.checkCancellation()
        try validate()
        guard AXUIElementSetAttributeValue(self, key as CFString, value) == .success else {
            throw UserIssue("The control could not verify the requested change.")
        }
    }

    func perform(_ action: String, validate: () throws -> Void) throws {
        try Task.checkCancellation()
        try validate()
        guard AXUIElementPerformAction(self, action as CFString) == .success else {
            throw UserIssue("The control does not support this accessibility action.")
        }
    }
}
