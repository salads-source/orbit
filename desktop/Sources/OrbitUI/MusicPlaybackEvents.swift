import ApplicationServices
import Foundation
import OrbitCore

/// Fixed Apple-event vocabulary from Spotify.sdef and com.apple.Music.sdef.
/// User input is always descriptor data. No AppleScript or shell evaluation.
final class MusicEvents {
    typealias Descriptor = NSAppleEventDescriptor
    private let identity: MusicIdentity
    private let target: Descriptor
    private let transmit: (Descriptor) throws -> Descriptor
    private var references = [String: Descriptor]()
    private let failure = UserIssue(
        "The player didn’t confirm the request. Check the music app before trying again.")

    init(_ identity: MusicIdentity, transport: ((Descriptor) throws -> Descriptor)? = nil) {
        self.identity = identity
        target = Descriptor(processIdentifier: identity.pid)
        transmit =
            transport ?? { event in
                try identity.validate()
                return try event.sendEvent(
                    options: [.waitForReply, .neverInteract, .dontRecord], timeout: 1.5)
            }
    }

    func authorize() throws {
        guard let address = target.aeDesc else { throw failure }
        let status = AEDeterminePermissionToAutomateTarget(address, typeWildCard, typeWildCard, true)
        if status == errAEEventNotPermitted || status == errAEEventWouldRequireUserConsent {
            throw UserIssue(
                "Allow Orbit to control \(identity.service.rawValue) in Privacy & Security → Automation."
            )
        }
        guard status == noErr else {
            throw UserIssue("The player didn’t respond to the Automation check. No search was sent.")
        }
    }

    private func code(_ literal: StaticString) -> UInt32 {
        literal.withUTF8Buffer { bytes in
            precondition(bytes.count == 4)
            return bytes.reduce(0) { ($0 << 8) | UInt32($1) }
        }
    }

    @discardableResult
    private func send(
        _ suite: StaticString, _ command: StaticString, _ object: Descriptor,
        _ parameters: [UInt32: Descriptor] = [:]
    ) throws -> Descriptor? {
        let event = Descriptor(
            eventClass: code(suite), eventID: code(command), targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(object, forKeyword: keyDirectObject)
        for (key, value) in parameters { event.setParam(value, forKeyword: key) }
        try Task.checkCancellation()
        let reply = try transmit(event)
        guard (reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value ?? 0) == 0 else {
            throw failure
        }
        return reply.paramDescriptor(forKeyword: keyDirectObject)
    }

    private func object(
        _ kind: StaticString, form: StaticString, selector: Descriptor, within: Descriptor?
    ) throws -> Descriptor {
        let record = Descriptor.record()
        record.setDescriptor(Descriptor(typeCode: code(kind)), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(Descriptor(enumCode: code(form)), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(selector, forKeyword: AEKeyword(keyAEKeyData))
        record.setDescriptor(within ?? Descriptor.null(), forKeyword: AEKeyword(keyAEContainer))
        guard let spec = record.coerce(toDescriptorType: typeObjectSpecifier) else { throw failure }
        return spec
    }

    private func property(_ name: StaticString, _ source: Descriptor? = nil) throws -> Descriptor {
        try object("prop", form: "prop", selector: Descriptor(typeCode: code(name)), within: source)
    }

    private func get(_ name: StaticString, _ source: Descriptor? = nil) throws -> Descriptor {
        guard let value = try send("core", "getd", property(name, source)) else { throw failure }
        return value
    }

    private func identifier(_ source: Descriptor) throws -> String {
        if identity.service == .spotify {
            guard let raw = try get("ID  ", source).stringValue,
                let id = SpotifyReference.trackID(raw)
            else { throw failure }
            return id
        }
        guard let raw = try get("pPIS", source).stringValue,
            raw.wholeMatch(of: #/[0-9a-fA-F]{16}/#) != nil
        else {
            throw failure
        }
        return raw
    }

    private func details(_ source: Descriptor) throws -> MusicTrack {
        let id = try identifier(source)
        guard let title = try get("pnam", source).stringValue,
            let artist = try get("pArt", source).stringValue,
            try identifier(source) == id
        else { throw failure }
        return MusicTrack(id: id, title: title, artist: artist)
    }

    func libraryMatches(_ request: MusicRequest) throws -> [MusicTrack] {
        let playlist = try object("cLiP", form: "indx", selector: Descriptor(int32: 1), within: nil)
        guard
            let result = try send(
                "hook", "Srch", playlist, [code("pTrm"): Descriptor(string: request.title)])
        else { return [] }
        guard result.descriptorType == typeAEList || result.descriptorType == typeObjectSpecifier else {
            throw failure
        }
        let count = result.descriptorType == typeAEList ? result.numberOfItems : 1
        guard count <= 16 else {
            throw UserIssue("Too many library matches. Select a recording in Music.")
        }
        var tracks = [MusicTrack]()
        for index in 0..<count {
            let item = result.descriptorType == typeAEList ? result.atIndex(index + 1) : result
            guard let item, item.descriptorType == typeObjectSpecifier else { throw failure }
            let track = try details(item)
            if request.matches(track) {
                references[track.id] = item
                tracks.append(track)
            }
        }
        return tracks
    }

    func verifyLibraryReference(_ track: MusicTrack) throws {
        guard let item = references[track.id], try details(item) == track else { throw failure }
    }

    func play(_ track: MusicTrack) throws {
        if identity.service == .spotify {
            guard SpotifyReference.trackID(track.id) == track.id else { throw failure }
            try send("spfy", "PCtx", Descriptor(string: "spotify:track:" + track.id))
        } else {
            guard let item = references.removeValue(forKey: track.id) else { throw failure }
            try send("hook", "Play", item, [code("POne"): Descriptor(boolean: true)])
        }
    }

    func playing() throws -> MusicTrack? {
        guard try get("pPlS").enumCodeValue == code("kPSP") else { return nil }
        let track = try details(property("pTrk"))
        guard try get("pPlS").enumCodeValue == code("kPSP") else { return nil }
        return track
    }
}
