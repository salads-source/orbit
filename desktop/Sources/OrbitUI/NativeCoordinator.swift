import AppKit
import OrbitAccessibility
import OrbitCapture
import OrbitCore
import OrbitIPC
import OrbitOverlay
import OrbitPrivacy

@MainActor final class NativeCoordinator {
    private struct Job {
        let id: String
        let work: Task<Void, Never>
    }
    private let annotation = Annotation()
    private let ocr = LocalOCR()
    private var sessions: [String: NativeSession] = [:]
    private var heldWindows = Set<String>()
    private var jobs: [String: Job] = [:]
    private var displays: [String: (DisplayCapture, NativeGate)] = [:]

    func installDisplay(_ id: String, assignment: DisplaySelection, request: Start, client: EngineClient)
    {
        guard request.target == assignment.target, request.readOnly,
            request.mode == .guide || request.mode == .dryRun,
            !request.provider.allowRemote, request.decision?.allowRemote != true
        else { return }
        let gate = NativeGate(
            mode: request.mode, readOnly: true, allowVisual: false,
            ttl: request.ttlSeconds, connected: { client.available })
        displays[id] = (DisplayCapture(assignment), gate)
    }

    func install(
        _ id: String, assignment: NativeTarget, request: Start, preferences: Preferences,
        client: EngineClient
    ) {
        heldWindows.remove(id)
        if request.keepReady && request.target == "native:" + assignment.bundle {
            heldWindows.insert(id)
        }
        let gate = NativeGate(
            mode: request.mode, readOnly: request.readOnly,
            allowVisual: preferences.allowVisualInput && request.allowVisualInput,
            ttl: request.ttlSeconds,
            connected: { client.available })
        sessions[id] = NativeSession(assignment, gate: gate) { [weak self] box, text in
            if preferences.companionOverlay && gate.active {
                self?.annotation.mark(box, label: text, owner: id)
            }
        }
    }

    /// The engine separately re-observes the original AX handle and checks
    /// the local view fingerprint before ever asking a planner to continue.
    func ownsWindow(_ id: String, target: String) -> Bool {
        guard heldWindows.contains(id), let session = sessions[id] else { return false }
        return session.gate.active && session.gate.mode == .background
            && target == "native:" + session.target.bundle
    }

    func permit(_ id: String, _ review: Confirmation) {
        sessions[id]?.gate.permitOneAction(review)
    }
    func resume(_ id: String) {
        sessions[id]?.gate.resume()
        displays[id]?.1.resume()
    }

    func halt(_ id: String, revoke: Bool = false, finishAnnotation: Bool = false) {
        sessions[id]?.gate.cancel(revoke: revoke)
        displays[id]?.1.cancel(revoke: revoke)
        if revoke { sessions[id] = nil; displays[id] = nil; heldWindows.remove(id) }
        if !finishAnnotation { annotation.hide(owner: id) }
        for job in jobs.values where job.id == id { job.work.cancel() }
    }

    func haltAll(revoke: Bool = false) {
        annotation.hide()
        for session in sessions.values { session.gate.cancel(revoke: revoke) }
        for job in jobs.values { job.work.cancel() }
        for (_, gate) in displays.values { gate.cancel(revoke: revoke) }
        if revoke { sessions.removeAll(); displays.removeAll(); heldWindows.removeAll() }
    }

    func humanInput(motion: Bool) -> [String] {
        guard !sessions.isEmpty else { return [] }
        let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        return sessions.compactMap { id, session in
            guard session.gate.active else { return nil }
            if session.gate.mode == .companion || (!motion && session.target.bundle == app) {
                return id
            }
            return nil
        }
    }

    func accept(_ request: NativeRequest, studio: Studio) {
        let id = request.taskId
        let client = studio.client
        if request.operation == .close {
            halt(id, revoke: true, finishAnnotation: true)
            Task { try? await client.nativeResult(request, Empty()) }
            return
        }
        guard jobs.count < 20, jobs[request.requestId] == nil else {
            Task { try? await client.nativeFailure(request, "Native queue is busy.") }
            return
        }
        let work = Task { [weak self, weak studio] in
            guard let self, let studio else { return }
            defer { self.jobs[request.requestId] = nil }
            do {
                // An engine can issue observe immediately after sending the start reply.
                // Give the corresponding UI grant a bounded window to arrive.
                for _ in 0..<15 where studio.runPolicy[id] == nil && studio.launching {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try Task.checkCancellation()
                guard !studio.emergency, client.available,
                    let policy = studio.runPolicy[id], policy.allowedTargets == [request.target],
                    !policy.excludedTargets.contains(request.target)
                else {
                    throw UserIssue("No active matching desktop grant.")
                }
                if request.operation == .infer {
                    guard let input = request.localInput,
                        studio.localRoles[id]?.contains(input.role) == true,
                        !policy.shareImage, request.action == nil, request.image == nil
                    else { throw IPCError.badFrame }
                    let result: LocalReply
                    do {
                        result = try await OnDeviceModel.generate(input)
                    } catch {
                        guard !Task.isCancelled, !studio.emergency, client.available,
                            studio.localRoles[id]?.contains(input.role) == true,
                            studio.runPolicy[id] == policy,
                            let failure = LocalInferenceFailure(error)
                        else { throw error }
                        try await client.nativeResult(request, failure)
                        return
                    }
                    try Task.checkCancellation()
                    guard !studio.emergency, client.available,
                        studio.localRoles[id]?.contains(input.role) == true,
                        studio.runPolicy[id] == policy
                    else { throw CancellationError() }
                    try await client.nativeResult(request, result)
                    return
                }
                if request.target.hasPrefix("display:") {
                    guard request.operation == .observe,
                        let (capture, gate) = self.displays[id], gate.active,
                        request.mode == gate.mode, request.target == capture.grant.target
                    else {
                        throw UserIssue("A display assignment only permits observation.")
                    }
                    try capture.grant.validate(studio.preferences)
                    let observation = try await capture.observe(
                        shareImage: policy.shareImage && request.shareImage == true)
                    try Task.checkCancellation()
                    guard gate.active else { throw CancellationError() }
                    try capture.grant.validate(studio.preferences)
                    try await client.nativeResult(request, observation)
                    return
                }
                if request.operation == .ocr {
                    guard policy.shareImage, let image = request.image, let width = request.width,
                        let height = request.height
                    else { throw UserIssue("Image sharing is off.") }
                    let result = await self.ocr.recognize(encoded: image, width: width, height: height)
                    try Task.checkCancellation()
                    try await client.nativeResult(request, result)
                    return
                }
                guard let native = self.sessions[id], request.target == "native:" + native.target.bundle,
                    request.mode == native.gate.mode, native.gate.active,
                    !studio.preferences.excludedApps.contains(native.target.bundle)
                else {
                    throw UserIssue("The application grant was paused or revoked.")
                }
                switch request.operation {
                case .observe:
                    let observation = try await native.observe(
                        shareImage: policy.shareImage && request.shareImage == true)
                    try Task.checkCancellation()
                    try await client.nativeResult(request, observation)
                case .execute:
                    guard let action = request.action, let generation = request.generation,
                        let fingerprint = request.fingerprint
                    else { throw IPCError.badFrame }
                    let response = try await native.perform(
                        action, generation: generation, fingerprint: fingerprint,
                        approvalNonce: request.approvalNonce,
                        explicitMasks: !policy.masks.isEmpty || !policy.hiddenIds.isEmpty)
                    try Task.checkCancellation()
                    if action.action == .openApplication, response.verified == .verified,
                        studio.live.appWindow.opening == id
                    {
                        let opened = try? await native.launchedTarget()
                        try Task.checkCancellation()
                        studio.live.appWindow.received(opened, id: id, in: studio)
                    }
                    try await client.nativeResult(request, response)
                default: throw IPCError.badFrame
                }
            } catch {
                if !Task.isCancelled, let issue = error as? UserIssue { studio.problem = issue.message }
                // A cancelled Swift task must still settle a pending engine await when the link is alive.
                Task { try? await client.nativeFailure(request, "Desktop operation unavailable.") }
            }
        }
        jobs[request.requestId] = Job(id: id, work: work)
    }
}

extension Studio {
    var nativeSelection: NativeTarget? {
        guard let nativeApp, let applicationURL else { return nil }
        let window = windows.first { $0.id == nativeWindowId }
        if nativeWindowId != nil && window == nil { return nil }
        return NativeTarget(bundle: nativeApp, application: applicationURL, window: window)
    }

    func refreshWindows() {
        guard let nativeApp, let applicationURL else { return }
        let chosen = NativeTarget(bundle: nativeApp, application: applicationURL)
        run { [self] in
            let options = try await chosen.choices()
            guard self.applicationURL == applicationURL else { return }
            self.windows = options
            nativeWindowId = nil
        }
    }

    public func isOwnEvent(_ event: NSEvent) -> Bool {
        event.cgEvent?.getIntegerValueField(.eventSourceUserData) == NativeGate.eventTag
    }

    public func userIntervention(motion: Bool) {
        for id in native.humanInput(motion: motion) {
            if motion && snapshot.tasks.contains(where: { $0.id == id && $0.state == .waitingForUser }) {
                continue
            }
            control(.intervene, id)
        }
    }
}
