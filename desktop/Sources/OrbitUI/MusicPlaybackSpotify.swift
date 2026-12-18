import ApplicationServices
import Foundation
import OrbitCore

extension MusicRequest {
    var query: String { title + " " + artist }

    func revalidateSpotify(_ approved: MusicTrack, in results: [MusicTrack]?) throws {
        guard service == .spotify, approved.hasLinkedSpotifyCredits, let results,
            try exact(results) == approved
        else {
            throw UserIssue("Spotify’s search changed. No playback request was sent.")
        }
    }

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

    static func validID(_ value: String) -> Bool {
        value.wholeMatch(of: #/[a-zA-Z0-9]{22}/#) != nil
    }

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
        guard components.count == 3, Self.validID(components[2]) else {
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
        if validID(value) { return value }
        guard case .track(let id) = Self(value) else { return nil }
        return id
    }
}

struct SpotifyLink {
    let reference: SpotifyReference
    let label: String
}

extension MusicTrack {
    /// One bounded, ordered set of visible links. Duplicate names, even with
    /// different artist IDs, cannot identify a single intended artist.
    var hasLinkedSpotifyCredits: Bool {
        func validLabel(_ label: String) -> Bool {
            label.count <= 300 && !label.allSatisfy(\.isWhitespace)
                && !label.unicodeScalars.contains {
                    $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0)
                }
        }
        guard SpotifyReference.validID(id), validLabel(title),
            (1...8).contains(credits.count), credits.first?.name == artist
        else { return false }
        var seen = Set([id])
        for (index, credit) in credits.enumerated() {
            guard SpotifyReference.validID(credit.id), seen.insert(credit.id).inserted,
                validLabel(credit.name),
                !credits.prefix(index).contains(where: { MusicRequest.same($0.name, credit.name) })
            else { return false }
        }
        return true
    }
}

/// Only combine links in the same accessible result row. Neither a web page's
/// title nor Spotify's now-playing strip is evidence for a search result.
struct SpotifySurface {
    private enum Loading: Error { case changed }

    /// Never trust half of a view while a player is rebuilding a list. The
    /// search observer can wait for fresh results. Final revalidation cannot.
    static func transient(_ error: AXError) -> Bool {
        error == .invalidUIElement || error == .cannotComplete
    }

    var searches: [String] = []
    var rows: [[SpotifyLink]] = []

    func matches(_ request: MusicRequest) -> [MusicTrack]? {
        guard request.service == .spotify, searches.count == 1,
            MusicRequest.same(searches[0], request.query)
        else { return nil }
        var results = [MusicTrack]()
        var seen = [String: MusicTrack]()
        var conflicts = Set<String>()
        for row in rows {
            let titles = row.compactMap { link -> (id: String, title: String)? in
                guard case let .track(id) = link.reference else { return nil }
                return (id, link.label)
            }
            guard let title = titles.first else { continue }
            let credits = row.compactMap { link -> MusicTrack.Credit? in
                guard case let .artist(id) = link.reference else { return nil }
                return MusicTrack.Credit(id: id, name: link.label)
            }
            let track = MusicTrack(
                id: title.id, title: title.title, artist: credits.first?.name ?? "", credits: credits)
            guard titles.count == 1, track.hasLinkedSpotifyCredits else {
                // A second malformed rendering must not disappear when it
                // could be this result or another version of the same song.
                conflicts.formUnion(titles.map { $0.id })
                if titles.contains(where: { MusicRequest.same($0.title, request.title) }),
                    credits.contains(where: { MusicRequest.same($0.name, request.artist) })
                {
                    return []
                }
                continue
            }
            if let other = seen.updateValue(track, forKey: track.id), other != track {
                conflicts.insert(track.id)
            }
            if request.matches(track) { results.append(track) }
        }
        guard results.allSatisfy({ !conflicts.contains($0.id) }) else { return [] }
        return results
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
            guard depth < 36, budget > 0, ContinuousClock.now < deadline else { throw changed }
            let ownerResult = AXUIElementGetPid(element, &owner)
            if transient(ownerResult) { throw Loading.changed }
            guard ownerResult == .success, owner == pid else { throw changed }
            budget -= 1
            let keys = [kAXRoleAttribute, kAXSubroleAttribute, kAXModalAttribute, "AXHidden"]
            var raw: CFArray?
            let keyResult = AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &raw)
            if transient(keyResult) { throw Loading.changed }
            guard keyResult == .success,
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
            if transient(countRead) { throw Loading.changed }
            if countRead == .attributeUnsupported || countRead == .noValue { return }
            guard countRead == .success, count <= budget else { throw changed }
            guard count > 0 else { return }
            var children: CFArray?
            let result = AXUIElementCopyAttributeValues(element, key, 0, count, &children)
            if transient(result) { throw Loading.changed }
            guard result == .success, let nodes = children as? [AXUIElement]
            else {
                throw changed
            }
            guard nodes.count == count else { throw Loading.changed }
            for child in nodes { try visit(child, depth: depth + 1, row: current) }
        }
        do {
            try visit(root, depth: 0, row: nil)
        } catch Loading.changed {
            return nil
        }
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
