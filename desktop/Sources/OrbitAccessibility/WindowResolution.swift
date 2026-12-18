import ApplicationServices
import OrbitCore

/// Kept on the Mac while a single tree is read. Only the digest needed to
/// protect the next observation survives the traversal.
struct WindowMetadata: Equatable {
    let document: String
    let title: String
    let identifier: String

    /// Some applications put "Edited" or a status in the title. Prefer an
    /// actual document reference. Without one, a title change in Automatic
    /// must stop the task before controls from another document can escape.
    func scope(automatic: Bool) throws -> String {
        try NativeIdentity.fingerprint([
            document, identifier, automatic && document.isEmpty ? title : "",
        ])
    }

    func requireScope(_ expected: String?, automatic: Bool) throws -> String {
        let digest = try scope(automatic: automatic)
        if let expected, expected != digest {
            throw UserIssue("The document changed. Check the window and start a new task.")
        }
        return digest
    }

    static func value(_ status: AXError, _ value: Any?) throws -> String {
        switch status {
        case .noValue, .attributeUnsupported: return ""
        case .success:
            if let text = value as? String { return text }
        default: break
        }
        throw UserIssue("I couldn’t confirm the document in this window. Check the app.")
    }

    static func read(_ window: AXUIElement) throws -> Self {
        func field(_ key: String) throws -> String {
            var raw: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(window, key as CFString, &raw)
            return try value(status, raw)
        }
        return try Self(
            document: field(kAXDocumentAttribute), title: field(kAXTitleAttribute),
            identifier: field(kAXIdentifierAttribute))
    }
}

enum WindowResolution {
    /// Retry only the absence of a window. Once a candidate exists, an AX
    /// error, dialog or unstable identity must end this launch attempt.
    static func hasLaunchWindow(_ status: AXError, count: CFIndex) throws -> Bool {
        if status == .noValue && count == 0 { return false }
        guard status == .success, count >= 0 else {
            throw UserIssue("The app opened, but I couldn’t check its windows. Check the app.")
        }
        return count > 0
    }

    /// An explicitly named app that has never been active may have no focused
    /// window. Only an absent focus attribute permits checking a sole window.
    /// An AX timeout or error never widens which windows can be considered.
    static func stable<Handle>(
        focus: () -> (AXError, Handle?), inactive: () -> Bool, windows: () -> [Handle],
        usable: (Handle, Bool) -> Bool, same: (Handle, Handle) -> Bool
    ) -> Handle? {
        func sample() -> (window: Handle, single: Bool)? {
            let (status, handle) = focus()
            switch status {
            case .success:
                guard let handle, usable(handle, false) else { return nil }
                return (handle, false)
            case .noValue, .attributeUnsupported:
                guard handle == nil, inactive() else { return nil }
                let candidates = windows()
                guard candidates.count == 1, let only = candidates.first, usable(only, true)
                else { return nil }
                return (only, true)
            default: return nil
            }
        }
        guard let first = sample(), let second = sample(),
            first.single == second.single, same(first.window, second.window)
        else { return nil }
        return first.window
    }
}
