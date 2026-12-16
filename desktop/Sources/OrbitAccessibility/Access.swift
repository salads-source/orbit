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
}

public struct NativeTarget: Sendable {
    public let bundle: String
    public let application: URL
    public var window: WindowChoice?
    public init(bundle: String, application: URL, window: WindowChoice? = nil) {
        self.bundle = bundle
        self.application = application.standardizedFileURL.resolvingSymlinksInPath()
        self.window = window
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
