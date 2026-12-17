import ApplicationServices
import Foundation
import OrbitAccessibility
import OrbitCapture
import OrbitCore
import OrbitIPC

/// This packet goes only to the authenticated local privacy filter. No
/// agent, model configuration or persistent task is involved.
struct WindowSample: Encodable, Sendable {
    let sessionId: String
    let raw: RawView
    let policy: Policy
    let labels: [String]
}

private struct EndWindow: Encodable, Sendable { let sessionId: String }

struct FilteredWindow: Decodable, Sendable {
    struct Row: Decodable, Sendable {
        let id, role, text: String
        let bounds: Rect?
    }

    let observationId, source, origin: String
    let generation, width, height: Int
    let elements: [Row]
    let maskedRegions: [Rect]
    let labels: [String]
    let image: String?

    func preview(of sample: WindowSample, app: String) throws -> LiveWindowPreview {
        let raw = sample.raw
        guard source == "accessibility", origin.isEmpty, !observationId.isEmpty,
            generation == raw.generation, width == raw.width, height == raw.height,
            !labels.isEmpty, !labels.contains("CREDENTIAL"), Set(labels).isSubset(of: sample.labels),
            image == nil || (sample.policy.shareImage && raw.image != nil && raw.ocrComplete),
            maskedRegions.allSatisfy(\.valid), elements.count <= raw.elements.count
        else { throw IPCError.badFrame }
        // Never pull display text or pixels out of the raw request, even if
        // the filter deliberately omitted every field from the response.
        let allowed = Set(raw.elements.filter { !$0.sensitive }.map(\.id))
            .subtracting(sample.policy.hiddenIds)
        var seen = Set<String>()
        let visible = try elements.map { row in
            guard allowed.contains(row.id), seen.insert(row.id).inserted, row.bounds?.valid != false
            else { throw IPCError.badFrame }
            return Element(id: row.id, role: row.role, text: row.text, bounds: row.bounds)
        }
        return LiveWindowPreview(
            id: observationId, app: app, image: image, elements: visible,
            width: Double(width), height: Double(height), regions: maskedRegions)
    }
}

/// Only a read operation and an identity check escape this adapter. A gate
/// can be revoked immediately while the AX or capture actor is suspended.
@MainActor struct WindowReader {
    let matchesFocus: @MainActor () async throws -> Bool
    let observe: @MainActor (Bool) async throws -> RawView
    let revoke: @MainActor () -> Void
    var window: WindowChoice?
}

@MainActor struct LiveWindowCapture {
    var authorized: @MainActor (Studio) -> Bool = {
        !$0.isTesting && $0.client.available && AXIsProcessTrusted()
    }
    var screenAccess: @MainActor () -> Bool = { CGPreflightScreenCaptureAccess() }
    var webHandlers: @MainActor () -> Set<String> = { DisplaySafety.webHandlers }
    var open: @MainActor (Studio, NativeTarget, pid_t) async throws -> WindowReader = {
        studio, target, pid in
        guard !studio.isTesting else { throw CancellationError() }
        let choice = try await target.focusedWindow(pid: pid).bindingDocument()
        try Task.checkCancellation()
        var pinned = target
        pinned.window = choice
        let client = studio.client
        let gate = NativeGate(
            mode: .guide, readOnly: true, allowVisual: false, ttl: 600,
            connected: { client.available })
        let session = NativeSession(pinned, gate: gate) { _, _ in }
        return WindowReader(
            matchesFocus: {
                guard gate.active else { return false }
                let current = try await target.focusedWindow(pid: pid)
                guard gate.active, choice.matches(current) else { return false }
                let bound = try await current.bindingDocument()
                return gate.active && choice.matchesDocument(bound)
            },
            observe: { try await session.observe(shareImage: $0) },
            revoke: { gate.cancel(revoke: true) }, window: choice)
    }
    var filter: @MainActor (EngineClient, WindowSample) async throws -> FilteredWindow = {
        client, sample in
        try await client.call("preview_window", sample, as: FilteredWindow.self, timeout: .seconds(5))
    }
    var end: @MainActor (EngineClient, String) async -> Void = { client, id in
        _ = try? await client.call(
            "end_preview_window", EndWindow(sessionId: id), as: Empty.self, timeout: .seconds(2))
    }
}
