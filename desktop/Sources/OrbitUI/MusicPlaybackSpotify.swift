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

    /// Keep path boundaries encoded until the route has been checked. A slash
    /// in an artist name is data, not permission to visit a second resource.
    private static func route(_ address: String) -> [String]? {
        guard address.utf8.count <= 4096 else { return nil }
        if address.hasPrefix("spotify:") {
            return Array(address.components(separatedBy: ":").dropFirst())
        }
        guard let url = URLComponents(string: address), url.scheme == "https",
            url.host == "open.spotify.com" || url.host == "xpui.app.spotify.com",
            url.user == nil, url.password == nil, url.port == nil,
            url.query == nil, url.fragment == nil
        else { return nil }
        var path = Array(url.percentEncodedPath.components(separatedBy: "/").dropFirst())
        if path.first?.wholeMatch(of: #/intl-[a-z]{2}/#) != nil {
            path.removeFirst()
        }
        return path
    }

    static func searchPage(_ address: String, for request: MusicRequest) -> Bool {
        guard request.service == .spotify, let path = route(address),
            path.count == 2 || (path.count == 3 && path.last == "tracks"),
            path[0] == "search", let query = path[1].removingPercentEncoding
        else { return false }
        return MusicRequest.same(query, request.query)
    }

    static func album(_ address: String) -> Bool {
        guard let path = route(address), path.count == 2 else { return false }
        return path[0] == "album" && validID(path[1])
    }

    init?(_ address: String) {
        guard let path = Self.route(address), path.count == 2, Self.validID(path[1]) else { return nil }
        switch path[0] {
        case "track": self = .track(path[1])
        case "artist": self = .artist(path[1])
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

/// Classify the evidence without retaining a different query or any unrelated
/// links. Only a transient AX failure is eligible for a second read at play.
enum SpotifyScan: Sendable, Equatable {
    case transitioning, windowUnavailable, missingSearch, changedQuery, noRows, noLinks
    case results([MusicTrack])

    var issue: UserIssue {
        switch self {
        case .transitioning:
            UserIssue("Spotify’s results kept changing. No playback request was sent.")
        case .windowUnavailable:
            UserIssue("Orbit couldn’t read a Spotify window. Check that it’s open and restored.")
        case .missingSearch:
            UserIssue("Spotify didn’t expose one verifiable search in its accessible results.")
        case .changedQuery:
            UserIssue("The Spotify search didn’t match this request. Nothing was played.")
        case .noRows:
            UserIssue("The search matched, but Spotify didn’t expose accessible result rows.")
        case .noLinks:
            UserIssue("The search matched, but Spotify didn’t expose linked songs in the visible rows.")
        case .results:
            UserIssue("Spotify didn’t show one stable, exact title and artist match.")
        }
    }

    enum Review { case readAgain, validated }

    func review(_ request: MusicRequest, approved: MusicTrack, attempt: Int) throws -> Review {
        switch self {
        case .transitioning where (0..<2).contains(attempt): return .readAgain
        case .results(let candidates):
            try request.revalidateSpotify(approved, in: candidates)
            return .validated
        default: throw issue
        }
    }
}

/// Only evidence useful for the current request survives traversal. In
/// particular the value of an unrelated edit field and the document URL never
/// enter the result, a prompt or a diagnostic.
enum SpotifySearchNode {
    case field(Bool), webArea(Bool?, [Self]), results([Self])
    case row([Self]), group([Self]), container([Self]), link(SpotifyLink), invalidLink

    static func field(
        role: String, subrole: String, labels: [String], hints: [String] = [], request: MusicRequest,
        value: () throws -> String?
    ) rethrows -> Self? {
        guard ["AXTextField", "AXSearchField", "AXComboBox"].contains(role),
            subrole != "AXSecureTextField"
        else { return nil }
        // Chromium sometimes reports only AXTextField with no accessible
        // label. Do not read named fields unrelated to a search.
        guard
            role == "AXSearchField" || subrole == "AXSearchField"
                || labels.allSatisfy({ $0.allSatisfy(\.isWhitespace) })
                || (labels + hints).contains(where: { $0.localizedCaseInsensitiveContains("search") })
        else { return nil }
        guard let text = try value(), text.count <= 300 else { return .field(false) }
        return .field(MusicRequest.same(text, request.query))
    }

    static func allowsRegion(_ role: String, _ subrole: String, _ label: String) -> Bool {
        let excluded = [
            "AXMenu", "AXOutline", "AXSidebar",
            "AXLandmarkComplementary", "AXLandmarkContentInfo",
        ]
        guard !excluded.contains(role), !excluded.contains(subrole) else { return false }
        // A recommendation, library or player strip can repeat the requested
        // title. Never let such a section establish search result identity.
        return label.range(
            of:
                #"(?i)\b(?:recommendations?|recommended|your library|now playing|player controls|play queue|recently played|related artists|made for you)\b"#,
            options: .regularExpression) == nil
    }

    /// A search field may live in the Chromium header. Those toolbars can
    /// also carry persistent links to the current track, which are never rows.
    static func fieldsOnly(_ role: String, _ subrole: String) -> Bool {
        let header = ["AXToolbar", "AXLandmarkNavigation", "AXLandmarkBanner", "AXLandmarkSearch"]
        return header.contains(role) || header.contains(subrole)
    }

    static func scan(_ nodes: [Self], for request: MusicRequest) -> SpotifyScan {
        var fields = 0
        var documents = 0
        var exactPage = false
        var conflicting = false
        var surface = SpotifySurface()
        var invalid = Set<Int>()
        var documentRange: Range<Int>?
        func visit(_ node: Self, scoped: Bool, row: Int?) {
            switch node {
            case .field(let exact):
                fields += 1
                if !exact { conflicting = true }
            case .webArea(let exact, let children):
                documents += 1
                if exact == false { conflicting = true }
                if exact == true { exactPage = true }
                let first = surface.rows.count
                for child in children { visit(child, scoped: exact == true, row: nil) }
                documentRange = first..<surface.rows.count
            case .results(let children):
                for child in children { visit(child, scoped: true, row: nil) }
            case .container(let children):
                for child in children { visit(child, scoped: scoped, row: row) }
            case .row(let children):
                let index = scoped ? surface.rows.count : nil
                if scoped { surface.rows.append([]) }
                for child in children { visit(child, scoped: scoped, row: index) }
            case .group(let children):
                // Only semantic rows may combine links across nested cells.
                // An unmarked card must directly own its links. Never combine
                // a title in one card with an artist in a sibling.
                let direct =
                    scoped && row == nil
                    && children.contains {
                        if case .link(let link) = $0, case .track = link.reference { return true }
                        return false
                    }
                let local = direct ? surface.rows.count : nil
                if direct { surface.rows.append([]) }
                for child in children {
                    switch child {
                    case .link, .invalidLink: visit(child, scoped: scoped, row: row ?? local)
                    default:
                        // A card with multiple nested sets of credits is not
                        // a compact unmarked row. Do not discard half a credit.
                        if let local { invalid.insert(local) }
                        visit(child, scoped: scoped, row: row)
                    }
                }
            case .link(let link):
                if let row { surface.rows[row].append(link) }
            case .invalidLink:
                if let row { invalid.insert(row) }
            }
        }
        for node in nodes { visit(node, scoped: false, row: nil) }
        guard !conflicting else { return .changedQuery }
        guard request.service == .spotify, documents <= 1, fields <= 1, exactPage || fields == 1
        else { return .missingSearch }
        let permitted = documentRange ?? surface.rows.indices
        for index in invalid where permitted.contains(index) {
            if surface.rows[index].contains(where: {
                if case .track = $0.reference { return MusicRequest.same($0.label, request.title) }
                return false
            }) {
                return .results([])
            }
            surface.rows[index] = []
        }
        surface.rows = Array(surface.rows[permitted])
        surface.searches = [request.query]
        return surface.scan(request)
    }
}

/// Only combine links in the same accessible result row. Neither a web page's
/// title nor Spotify's now-playing strip is evidence for a search result.
struct SpotifySurface {
    fileprivate enum Loading: Error { case changed }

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

    func scan(_ request: MusicRequest) -> SpotifyScan {
        guard searches.count == 1 else { return .missingSearch }
        guard let tracks = matches(request) else { return .changedQuery }
        guard !rows.isEmpty else { return .noRows }
        guard
            rows.contains(where: { row in
                row.contains { link in
                    if case .track = link.reference { return true }
                    return false
                }
            })
        else { return .noLinks }
        return .results(tracks)
    }

    static func read(_ request: MusicRequest, pid: pid_t) throws -> SpotifyScan {
        do {
            return try inspect(request, pid: pid)
        } catch Loading.changed {
            return .transitioning
        }
    }

    private static func inspect(_ request: MusicRequest, pid: pid_t) throws -> SpotifyScan {
        guard AXIsProcessTrusted() else { throw UserIssue("Spotify search needs Accessibility access.") }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        let root: AXUIElement
        if let window = try app.musicAttribute(kAXMainWindowAttribute),
            CFGetTypeID(window) == AXUIElementGetTypeID()
        {
            root = window as! AXUIElement
        } else if let windows = try app.musicAttribute(kAXWindowsAttribute) as? [AXUIElement],
            windows.count == 1
        {
            root = windows[0]
        } else {
            return .windowUnavailable
        }
        guard let bounds = try root.musicBounds(),
            try root.musicAttribute(kAXMinimizedAttribute) as? Bool != true
        else { return .windowUnavailable }
        var budget = 850
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        let changed = UserIssue("Spotify’s accessible search view is unavailable or changed.")
        func visit(_ element: AXUIElement, depth: Int, fieldsOnly: Bool = false) throws
            -> [SpotifySearchNode]
        {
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
            if (values[3] as? Bool) == true { return [] }
            let subrole = values[1] as? String ?? ""
            guard (values[2] as? Bool) != true, role != kAXSheetRole,
                !["AXDialog", "AXSystemDialog", "AXSecureTextField"].contains(subrole)
            else { throw changed }
            switch role {
            case "AXTextField", "AXSearchField", "AXComboBox":
                guard try element.musicBounds()?.intersects(bounds) == true,
                    try element.musicAttribute("AXProtectedContent") as? Bool != true
                else { return [] }
                let labels = try [kAXTitleAttribute, kAXDescriptionAttribute]
                    .compactMap { try element.musicAttribute($0) as? String }
                let hints = try [kAXRoleDescriptionAttribute, kAXPlaceholderValueAttribute]
                    .compactMap { try element.musicAttribute($0) as? String }
                let field = try SpotifySearchNode.field(
                    role: role, subrole: subrole, labels: labels, hints: hints, request: request
                ) { try element.musicAttribute(kAXValueAttribute) as? String }
                return field.map { [$0] } ?? []
            case "AXLink":
                guard !fieldsOnly, try element.musicBounds()?.intersects(bounds) == true else {
                    return []
                }
                guard try element.musicAttribute("AXProtectedContent") as? Bool != true else {
                    return [.invalidLink]
                }
                guard let href = try element.musicAddress(kAXURLAttribute) else { return [.invalidLink] }
                guard let reference = SpotifyReference(href) else {
                    // An album column is neither a title nor an artist credit.
                    return SpotifyReference.album(href) ? [] : [.invalidLink]
                }
                for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
                    if let text = try element.musicAttribute(key) as? String, !text.isEmpty {
                        guard text.count <= 300 else { throw changed }
                        return [.link(SpotifyLink(reference: reference, label: text))]
                    }
                }
                throw changed
            case "AXStaticText", "AXImage", "AXButton", "AXMenuBar", "AXScrollBar":
                return []
            default: break
            }
            let isRow =
                role == "AXRow" || role == "AXListItem"
                || (role == "AXGroup" && subrole == "AXListItem")
            let region = ["AXGroup", "AXList", "AXTable", "AXGrid", "AXRegion"].contains(role)
            var label = ""
            if region && !isRow {
                label =
                    try element.musicAttribute(kAXTitleAttribute) as? String
                    ?? element.musicAttribute(kAXDescriptionAttribute) as? String ?? ""
            }
            guard SpotifySearchNode.allowsRegion(role, subrole, label) else { return [] }
            let header = fieldsOnly || SpotifySearchNode.fieldsOnly(role, subrole)
            var children = [SpotifySearchNode]()
            for child in try element.musicChildren(limit: budget) {
                children += try visit(child, depth: depth + 1, fieldsOnly: header)
            }
            if header { return children }
            if role == "AXWebArea" {
                let addresses = try [kAXURLAttribute, kAXDocumentAttribute]
                    .compactMap { try element.musicAddress($0) }
                let exact =
                    addresses.isEmpty
                    ? nil : addresses.allSatisfy { SpotifyReference.searchPage($0, for: request) }
                return [.webArea(exact, children)]
            }
            guard !children.isEmpty else { return [] }
            if isRow { return [.row(children)] }
            if role == "AXGroup" && label.lowercased() == "top result" {
                return [.results([.group(children)])]
            }
            if role == "AXLandmarkMain" || subrole == "AXLandmarkMain"
                || ["search results", "songs", "top result", "tracks"].contains(label.lowercased())
            {
                return [.results(children)]
            }
            return role == "AXGroup" ? [.group(children)] : [.container(children)]
        }
        return try SpotifySearchNode.scan(visit(root, depth: 0), for: request)
    }
}

private extension AXUIElement {
    func musicAttribute(_ key: String) throws -> CFTypeRef? {
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(self, key as CFString, &raw)
        if SpotifySurface.transient(status) { throw SpotifySurface.Loading.changed }
        if status == .attributeUnsupported || status == .noValue { return nil }
        guard status == .success else { throw UserIssue("Spotify’s window couldn’t be checked.") }
        return raw
    }

    func musicAddress(_ key: String) throws -> String? {
        guard let raw = try musicAttribute(key) else { return nil }
        return (raw as? URL)?.absoluteString ?? raw as? String ?? ""
    }

    func musicChildren(limit: Int) throws -> [AXUIElement] {
        for key in [kAXVisibleChildrenAttribute, kAXChildrenAttribute] {
            var count = 0
            let countRead = AXUIElementGetAttributeValueCount(self, key as CFString, &count)
            if SpotifySurface.transient(countRead) { throw SpotifySurface.Loading.changed }
            if countRead == .attributeUnsupported || countRead == .noValue { continue }
            guard countRead == .success, count <= limit else {
                throw UserIssue("Spotify’s accessible search view is unavailable or changed.")
            }
            guard count > 0 else { return [] }
            var children: CFArray?
            let result = AXUIElementCopyAttributeValues(self, key as CFString, 0, count, &children)
            if SpotifySurface.transient(result) { throw SpotifySurface.Loading.changed }
            guard result == .success, let nodes = children as? [AXUIElement], nodes.count == count
            else { throw SpotifySurface.Loading.changed }
            return nodes
        }
        return []
    }

    func musicBounds() throws -> CGRect? {
        var point = CGPoint.zero
        var size = CGSize.zero
        guard let origin = try musicAttribute(kAXPositionAttribute),
            let extent = try musicAttribute(kAXSizeAttribute),
            CFGetTypeID(origin) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID(),
            AXValueGetValue(origin as! AXValue, .cgPoint, &point),
            AXValueGetValue(extent as! AXValue, .cgSize, &size),
            point.x.isFinite, point.y.isFinite, size.width > 0, size.height > 0
        else { return nil }
        return CGRect(origin: point, size: size)
    }
}
