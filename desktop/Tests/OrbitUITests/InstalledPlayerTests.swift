import Foundation
import XCTest

@testable import OrbitUI

/// ORBIT_INSTALLED_PLAYERS=1 checks installed bundle metadata and static signatures only.
/// Never resolve a running application, request Automation access or send an Apple event.
final class InstalledPlayerTests: XCTestCase {
    private func installed(_ service: MusicService) throws -> CommandApp {
        guard ProcessInfo.processInfo.environment["ORBIT_INSTALLED_PLAYERS"] == "1" else {
            throw XCTSkip("Opt in with ORBIT_INSTALLED_PLAYERS=1 to check installed players.")
        }
        let path = service == .spotify ? "/Applications/Spotify.app" : "/System/Applications/Music.app"
        guard FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("The player is absent from its standard location.")
        }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let info = try metadata(url, "Contents/Info.plist")
        let identifier = try XCTUnwrap(info["CFBundleIdentifier"] as? String)
        XCTAssertEqual(identifier, service.bundle)
        let name = url.deletingPathExtension().lastPathComponent
        XCTAssertEqual(name, service.application)
        return CommandApp(name: name, bundle: identifier, url: url, pid: nil)
    }

    private func data(_ app: URL, _ relative: String) throws -> Data {
        let file = app.appendingPathComponent(relative)
        guard file.resolvingSymlinksInPath().path == file.path else {
            throw MusicIdentity.unavailable
        }
        return try Data(contentsOf: file)
    }

    private func metadata(_ app: URL, _ relative: String) throws -> [String: Any] {
        let plist = try PropertyListSerialization.propertyList(
            from: data(app, relative), options: [], format: nil)
        return try XCTUnwrap(plist as? [String: Any])
    }

    private func checkSignature(_ service: MusicService) throws {
        let app = try installed(service)
        try MusicIdentity.installed(app, service)
        // A matching name and bundle string cannot substitute for signed code.
        let other: MusicService = service == .spotify ? .music : .spotify
        let mislabeled = CommandApp(
            name: other.application, bundle: other.bundle, url: app.url, pid: nil)
        XCTAssertThrowsError(try MusicIdentity.installed(mislabeled, other))
    }

    func testSpotifySigningRequirement() throws {
        try checkSignature(.spotify)
    }

    func testAppleMusicSigningRequirement() throws {
        try checkSignature(.music)
    }

    private func dictionary(_ app: CommandApp, name: String, scheme: String) throws -> XMLDocument {
        let info = try metadata(app.url, "Contents/Info.plist")
        XCTAssertEqual(info["NSAppleScriptEnabled"] as? Bool, true)
        XCTAssertEqual(info["OSAScriptingDefinition"] as? String, name)
        let handlers = try XCTUnwrap(info["CFBundleURLTypes"] as? [[String: Any]])
        XCTAssertTrue(
            handlers.contains {
                ($0["CFBundleURLSchemes"] as? [String])?.contains(scheme) == true
            })
        // The dictionary declares an external DTD. Only parse the bundled document.
        let xml = try XMLDocument(
            data: data(app.url, "Contents/Resources/" + name), options: [.nodeLoadExternalEntitiesNever])
        try check(
            xml,
            [
                "class[@name='application']/property[@name='current track' and @code='pTrk' and @type='track']",
                "class[@name='application']/property[@name='player state' and @code='pPlS' and @type='ePlS']",
                "enumeration[@code='ePlS']/enumerator[@name='playing' and @code='kPSP']",
                "class[@name='track']/property[@name='artist' and @code='pArt' and @type='text']",
            ])
        return xml
    }

    private func check(_ xml: XMLDocument, _ terms: [String]) throws {
        for term in terms {
            XCTAssertEqual(try xml.nodes(forXPath: "/dictionary/suite/" + term).count, 1, term)
        }
    }

    func testSpotifyRouteAndDictionary() throws {
        let app = try installed(.spotify)
        let song = try XCTUnwrap(MusicRequest.parse("Play Café & Rain by A/B on Spotify"))
        XCTAssertEqual(song.service, .spotify)
        let search = try XCTUnwrap(song.spotifySearch)
        XCTAssertEqual(search.absoluteString, "spotify:search:Caf%C3%A9%20%26%20Rain%20A%2FB")
        let xml = try dictionary(app, name: "Spotify.sdef", scheme: XCTUnwrap(search.scheme))
        try check(
            xml,
            [
                "class[@name='track']/property[@name='id' and @code='ID  ' and @type='text']",
                "class[@name='track']/property[@name='name' and @code='pnam' and @type='text']",
                "command[@name='play track' and @code='spfyPCtx']/direct-parameter[@type='text']",
            ])
    }

    func testAppleMusicRouteAndDictionary() throws {
        let app = try installed(.music)
        let song = try XCTUnwrap(MusicRequest.parse("Open Apple Music and play Café by Birch"))
        XCTAssertEqual(song.service, .music)
        XCTAssertNil(song.spotifySearch)
        let xml = try dictionary(app, name: "com.apple.Music.sdef", scheme: "music")
        try check(
            xml,
            [
                "class[@name='library playlist' and @code='cLiP' and @inherits='playlist']",
                "class[@name='track' and @code='cTrk' and @inherits='item']",
                "class[@name='item']/property[@name='persistent ID' and @code='pPIS' and @type='text']",
                "class[@name='item']/property[@name='name' and @code='pnam' and @type='text']",
                "command[@name='search' and @code='hookSrch']/direct-parameter[@type='playlist']",
                "command[@name='search']/parameter[@name='for' and @code='pTrm' and @type='text']",
                "command[@name='search']/result[@type='track']",
                "command[@name='play' and @code='hookPlay']/direct-parameter[@type='specifier']",
                "command[@name='play']/parameter[@name='once' and @code='POne' and @type='boolean']",
            ])
    }
}
