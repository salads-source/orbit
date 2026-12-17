import ApplicationServices
import Foundation
import OrbitCore

extension MusicRequest {
    var query: String { title + " " + artist }

    /// Send only a search to Spotify's own registered scheme. No default
    /// browser, clipboard, key events or arbitrary deep link from the command.
    var spotifySearch: URL? {
        let unreserved = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        guard service == .spotify,
            let encoded = query.addingPercentEncoding(withAllowedCharacters: unreserved)
        else {
            return nil
        }
        return URL(string: "spotify:search:" + encoded)
    }
}

enum SpotifyReference: Equatable {
    case track(String)
    case artist(String)

    init?(_ address: String) {
        let components: [String]
        if address.hasPrefix("spotify:") {
            components = address.components(separatedBy: ":")
        } else {
            guard let url = URLComponents(string: address), url.scheme == "https",
                url.host == "open.spotify.com" || url.host == "xpui.app.spotify.com",
                url.user == nil, url.password == nil, url.port == nil
            else { return nil }
            var path = url.percentEncodedPath.components(separatedBy: "/")
            if path.count == 4, path[1].wholeMatch(of: #/intl-[a-z]{2}/#) != nil {
                path.remove(at: 1)
            }
            components = path
        }
        guard components.count == 3, components[2].wholeMatch(of: #/[a-zA-Z0-9]{22}/#) != nil else {
            return nil
        }
        switch components[1] {
        case "track": self = .track(components[2])
        case "artist": self = .artist(components[2])
        default: return nil
        }
    }

    /// The player dictionary can return a bare ID. AX links must additionally
    /// identify the kind of resource and the trusted application or host.
    static func trackID(_ value: String) -> String? {
        if value.wholeMatch(of: #/[a-zA-Z0-9]{22}/#) != nil { return value }
        guard case .track(let id) = Self(value) else { return nil }
        return id
    }
}

struct SpotifyLink {
    let reference: SpotifyReference
    let label: String
}

/// Only combine links in the same accessible result row. Neither a web page's
/// title nor Spotify's now-playing strip is evidence for a search result.
struct SpotifySurface {
    var searches: [String] = []
    var rows: [[SpotifyLink]] = []

    func matches(_ request: MusicRequest) -> [MusicTrack]? {
        guard searches.count == 1, MusicRequest.same(searches[0], request.query) else { return nil }
        return rows.compactMap { row in
            let tracks = row.filter { if case .track = $0.reference { true } else { false } }
            let artists = row.filter { if case .artist = $0.reference { true } else { false } }
            guard tracks.count == 1, artists.count == 1,
                case let .track(id) = tracks[0].reference
            else { return nil }
            let track = MusicTrack(id: id, title: tracks[0].label, artist: artists[0].label)
            return request.matches(track) ? track : nil
        }
    }

    static func read(_ request: MusicRequest, pid: pid_t) throws -> [MusicTrack]? {
        guard AXIsProcessTrusted() else { throw UserIssue("Spotify search needs Accessibility access.") }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        let root: AXUIElement
        if let window = app.musicAttribute(kAXMainWindowAttribute),
            CFGetTypeID(window) == AXUIElementGetTypeID()
        {
            root = window as! AXUIElement
        } else if let windows = app.musicAttribute(kAXWindowsAttribute) as? [AXUIElement],
            windows.count == 1
        {
            root = windows[0]
        } else {
            return nil
        }
        guard let bounds = root.musicBounds, root.musicAttribute(kAXMinimizedAttribute) as? Bool != true
        else { return nil }
        var surface = Self()
        var budget = 850
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        let changed = UserIssue("Spotify’s accessible search view is unavailable or changed.")
        func visit(_ element: AXUIElement, depth: Int, row: Int?) throws {
            try Task.checkCancellation()
            var owner: pid_t = 0
            guard depth < 36, budget > 0, ContinuousClock.now < deadline,
                AXUIElementGetPid(element, &owner) == .success, owner == pid
            else { throw changed }
            budget -= 1
            let keys = [kAXRoleAttribute, kAXSubroleAttribute, kAXModalAttribute, "AXHidden"]
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &raw) == .success,
                let values = raw as? [Any], values.count == keys.count, let role = values[0] as? String
            else { throw changed }
            if (values[3] as? Bool) == true { return }
            let subrole = values[1] as? String ?? ""
            guard (values[2] as? Bool) != true, role != kAXSheetRole,
                !["AXDialog", "AXSystemDialog", "AXSecureTextField"].contains(subrole)
            else { throw changed }
            var current = row
            if role == "AXRow" || role == "AXListItem" || (role == "AXGroup" && subrole == "AXListItem")
            {
                current = surface.rows.count
                surface.rows.append([])
            }
            switch role {
            case "AXTextField", "AXSearchField", "AXComboBox":
                guard element.musicBounds?.intersects(bounds) == true,
                    element.musicAttribute("AXProtectedContent") as? Bool != true
                else { return }
                let searchLabel = [
                    kAXRoleDescriptionAttribute, kAXTitleAttribute,
                    kAXDescriptionAttribute, kAXPlaceholderValueAttribute,
                ].contains { key in
                    (element.musicAttribute(key) as? String)?.localizedCaseInsensitiveContains("search")
                        == true
                }
                if subrole == "AXSearchField" || role == "AXSearchField"
                    || searchLabel
                {
                    surface.searches.append(element.musicAttribute(kAXValueAttribute) as? String ?? "")
                }
                return
            case "AXLink":
                guard let current, element.musicBounds?.intersects(bounds) == true,
                    let raw = element.musicAttribute(kAXURLAttribute),
                    let href = (raw as? URL)?.absoluteString ?? raw as? String,
                    let reference = SpotifyReference(href)
                else { return }
                let label = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
                    .lazy.compactMap { element.musicAttribute($0) as? String }.first { !$0.isEmpty }
                guard let label, label.count <= 300 else { throw changed }
                surface.rows[current].append(SpotifyLink(reference: reference, label: label))
                return
            case "AXStaticText", "AXImage", "AXButton", "AXMenuBar", "AXScrollBar":
                return
            default: break
            }
            let key = kAXChildrenAttribute as CFString
            var count = 0
            let countRead = AXUIElementGetAttributeValueCount(element, key, &count)
            if countRead == .attributeUnsupported || countRead == .noValue { return }
            guard countRead == .success, count <= budget else { throw changed }
            guard count > 0 else { return }
            var children: CFArray?
            let result = AXUIElementCopyAttributeValues(element, key, 0, count, &children)
            guard result == .success, let nodes = children as? [AXUIElement], nodes.count == count
            else {
                throw changed
            }
            for child in nodes { try visit(child, depth: depth + 1, row: current) }
        }
        try visit(root, depth: 0, row: nil)
        return surface.matches(request)
    }
}

private extension AXUIElement {
    func musicAttribute(_ key: String) -> CFTypeRef? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, key as CFString, &raw) == .success else { return nil }
        return raw
    }

    var musicBounds: CGRect? {
        var point = CGPoint.zero
        var size = CGSize.zero
        guard let origin = musicAttribute(kAXPositionAttribute),
            let extent = musicAttribute(kAXSizeAttribute),
            CFGetTypeID(origin) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID(),
            AXValueGetValue(origin as! AXValue, .cgPoint, &point),
            AXValueGetValue(extent as! AXValue, .cgSize, &size),
            point.x.isFinite, point.y.isFinite, size.width > 0, size.height > 0
        else { return nil }
        return CGRect(origin: point, size: size)
    }
}
