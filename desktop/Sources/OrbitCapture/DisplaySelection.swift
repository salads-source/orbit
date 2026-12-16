import AppKit
import CryptoKit
import Foundation
import OrbitCore

/// All display coordinates are global macOS points, with the origin at the top left.
public struct DisplayScreen: Sendable, Equatable, Identifiable {
    public let id: CGDirectDisplayID
    public let frame: CGRect
    let uuid: String
    public var target: String { "display:" + String(id) }
    public var title: String {
        "Display \(id)  ·  \(Int(frame.width)) × \(Int(frame.height))"
    }
}

struct DisplayWindow: Sendable, Equatable, Identifiable {
    let id: CGWindowID
    let pid: pid_t
    let bundle: String
    let name: String
    let frame: CGRect
}

public struct DisplayApplication: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let count: Int
}

public enum DisplaySafety {
    /// Include all registered HTTP(S) handlers, even if the app uses an unfamiliar brand.
    @MainActor public static var webHandlers: Set<String> {
        var result = Set<String>()
        for scheme in ["http", "https"] {
            guard let url = URL(string: scheme + "://example.invalid/") else { continue }
            for app in NSWorkspace.shared.urlsForApplications(toOpen: url) {
                if let identifier = Bundle(url: app)?.bundleIdentifier { result.insert(identifier) }
            }
        }
        return result
    }

    public static func isBrowser(_ bundle: String, registered: Set<String>) -> Bool {
        if registered.contains(bundle) { return true }
        let id = bundle.lowercased()
        return [
            "browser", "chrome", "chromium", "safari", "firefox", "mozilla", "brave", "vivaldi", "opera",
            "edgemac", "microsoft.edge", "arc.net", "thebrowser", "duckduckgo", "orion", "waterfox",
            "torproject",
        ].contains { id.contains($0) }
    }

    static func permitted(_ bundle: String, registered: Set<String>) -> Bool {
        guard !bundle.isEmpty, bundle != Brand.bundleIdentifier, bundle != "org.orbit.local",
            !isBrowser(bundle, registered: registered)
        else { return false }
        return ![
            "com.apple.dock", "com.apple.finder", "com.apple.keychainaccess", "com.apple.passwords",
            "com.apple.systemuiserver", "com.apple.notificationcenterui", "com.apple.windowmanager",
        ].contains(bundle.lowercased())
    }
}

public struct DisplayCatalog: Sendable {
    public let screens: [DisplayScreen]
    let windows: [DisplayWindow]
    public init() { screens = []; windows = [] }
    init(screens: [DisplayScreen], windows: [DisplayWindow]) {
        self.screens = screens.sorted { $0.id < $1.id }
        self.windows = windows.sorted { $0.id < $1.id }
    }

    private func chosen(_ scope: String) -> [DisplayScreen] {
        scope == "display:all" ? screens : screens.filter { $0.target == scope }
    }

    private func available(_ scope: String) -> [DisplayWindow] {
        let displays = chosen(scope)
        return windows.filter { window in
            displays.contains { $0.frame.intersects(window.frame) }
        }
    }

    public func applications(_ scope: String) -> [DisplayApplication] {
        Dictionary(grouping: available(scope), by: \.bundle)
            .map {
                DisplayApplication(
                    id: $0.key, name: $0.value.first?.name ?? $0.key, count: $0.value.count)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func select(_ scope: String, applications: Set<String>, preferences: Preferences) throws
        -> DisplaySelection
    {
        let chosenScreens = chosen(scope)
        let included = available(scope).filter { applications.contains($0.bundle) }
        guard !chosenScreens.isEmpty, !included.isEmpty, chosenScreens.count <= 8,
            Set(included.map(\.bundle)) == applications, included.count <= 48
        else {
            throw UserIssue("Choose visible windows on up to eight displays and at most 48 windows.")
        }
        let result = DisplaySelection(target: scope, screens: chosenScreens, windows: included)
        try result.validate(preferences)
        return result
    }

    func matches(_ selection: DisplaySelection) -> Bool {
        chosen(selection.target) == selection.screens
            && selection.windows.allSatisfy { windows.contains($0) }
    }
}

/// The grant pins processes, windows and geometry. New windows do not inherit selection.
/// Only a local layout digest can accompany a persistent mask. The grant stays in memory.
public struct DisplaySelection: Sendable, Equatable {
    public let target: String
    let screens: [DisplayScreen]
    let windows: [DisplayWindow]

    public var applications: Set<String> { Set(windows.map(\.bundle)) }
    public var windowCount: Int { windows.count }
    public var title: String {
        let name = target == "display:all" ? "All displays" : "Display " + String(target.dropFirst(8))
        return name + " · " + String(windowCount) + (windowCount == 1 ? " window" : " windows")
    }

    public var layout: String {
        let displays = screens.map { $0.uuid + ":" + NSStringFromRect($0.frame) }
        let geometry = windows.map { $0.bundle + ":" + NSStringFromRect($0.frame) }.sorted()
        let key = (displays + geometry).joined(separator: "\u{1f}")
        return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func validate(_ preferences: Preferences) throws {
        guard applications.isDisjoint(with: preferences.excludedApps) else {
            throw UserIssue("An included app is excluded from observation. Choose displays again.")
        }
        for (scope, mask) in preferences.masks where mask.enabled && mask.count > 0 {
            if scope == target {
                guard mask.hidden.isEmpty, mask.displayLayout == layout else {
                    throw UserIssue(
                        "The saved display mask does not match this layout. Review protected regions in Privacy."
                    )
                }
            } else if scope.hasPrefix("display:") || scope.hasPrefix("http")
                || applications.contains(where: { scope == "native:" + $0 })
            {
                throw UserIssue(
                    "A narrower privacy mask cannot be mapped safely. Use the original target.")
            }
        }
    }
}

struct DisplayLayout {
    let logical: CGRect
    let width: Int
    let height: Int

    init(screens: [DisplayScreen]) throws {
        let rect = screens.reduce(CGRect.null) { $0.union($1.frame) }.integral
        guard Rect(rect).valid, (1...65536).contains(rect.width), (1...65536).contains(rect.height),
            !screens.contains(where: { first in
                screens.contains { other in
                    first.id != other.id && first.frame.intersects(other.frame)
                }
            })
        else { throw UserIssue("This display arrangement cannot be mapped safely.") }
        logical = rect
        let scale = min(
            1.5, 2400 / max(rect.width, rect.height), sqrt(3_800_000 / (rect.width * rect.height)))
        width = max(1, Int((rect.width * scale).rounded()))
        height = max(1, Int((rect.height * scale).rounded()))
    }

    /// CGContext's origin is at the bottom left. Round boundaries, not widths.
    func destination(_ rect: CGRect) -> CGRect {
        let left = ((rect.minX - logical.minX) * CGFloat(width) / logical.width).rounded()
        let right = ((rect.maxX - logical.minX) * CGFloat(width) / logical.width).rounded()
        let top = ((logical.maxY - rect.minY) * CGFloat(height) / logical.height).rounded()
        let bottom = ((logical.maxY - rect.maxY) * CGFloat(height) / logical.height).rounded()
        return CGRect(x: left, y: bottom, width: right - left, height: top - bottom)
    }
}
