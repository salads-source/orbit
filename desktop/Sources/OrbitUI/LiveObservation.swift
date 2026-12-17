import Foundation
import Observation
import OrbitAccessibility
import OrbitCapture
import OrbitCore
import OrbitIPC

/// One filtered local sample for display. Never an input to a command.
struct LiveWindowPreview: Identifiable, Sendable {
    let id: String
    let app: String
    let image: String?
    let elements: [Element]
    let width, height: Double
    let regions: [Rect]

    func unchanged(from previous: Self?) -> Bool {
        guard let previous else { return false }
        return previous.app == app && previous.width == width && previous.height == height
            && previous.elements == elements && previous.regions == regions && previous.image == image
    }
}

/// The Live session grants read-only access to the current window between
/// commands. All actual requests still resolve, observe and verify their own
/// targets. No live window grant is ever installed in NativeCoordinator.
@MainActor @Observable final class LiveObservation {
    private struct Consent: Equatable {
        let session, cancellation: UUID
        let settings: Preferences
        let labels: [String]
        let patterns: String
        let revision: Int

        @MainActor init(_ studio: Studio) {
            session = studio.commandSession
            cancellation = studio.cancellationGeneration
            settings = studio.preferences
            labels = studio.labels
            patterns = studio.customPatterns
            revision = studio.policyRevision
        }
    }

    private struct Binding {
        let id = UUID().uuidString.lowercased()
        let app: CommandApp
        let reader: WindowReader
        let policy: Policy
        let client: EngineClient
    }

    private enum Phase: Equatable {
        case stopped, paused, watching(UUID)
    }

    private enum Unavailable: Error {
        case browser, access, stale
    }

    private(set) var active = false
    private(set) var status = ""
    private(set) var preview: LiveWindowPreview?
    @ObservationIgnored private let capture: LiveWindowCapture
    @ObservationIgnored private weak var owner: Studio?
    @ObservationIgnored private var consent: Consent?
    @ObservationIgnored private var epoch = UUID()
    @ObservationIgnored private var phase = Phase.stopped
    @ObservationIgnored private var images = false
    @ObservationIgnored private var pin: Binding?
    @ObservationIgnored private var unchanged = 0
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var nextImage = ContinuousClock.now

    /// No new AX lookup here. Capture a reference only from a locally
    /// authorised, already filtered preview when a voice turn begins.
    var speechWindow: WindowChoice? {
        guard active, preview != nil, let owner, let pin, authorized(owner, pin.app),
            let window = pin.reader.window, window.boundToDocument
        else { return nil }
        return window
    }

    init(capture: LiveWindowCapture = LiveWindowCapture()) {
        self.capture = capture
    }

    func start(_ studio: Studio, includeImage: Bool = false) {
        stop()
        guard studio.target == "automatic" else {
            status = "Choose Automatic to preview the front window."
            return
        }
        guard studio.canDispatch, !studio.snapshot.stopped, capture.authorized(studio) else {
            status = "Window preview needs Accessibility and a connected local engine."
            return
        }
        owner = studio
        consent = Consent(studio)
        images = includeImage && capture.screenAccess()
        active = true
        watch(studio, epoch)
    }

    func stop() {
        epoch = UUID()
        phase = .stopped
        worker?.cancel()
        retire()
        consent = nil
        owner = nil
        images = false
        active = false
        status = ""
    }

    private func retire() {
        expiry?.cancel()
        nextImage = .now
        preview = nil
        unchanged = 0
        guard let pin else { return }
        self.pin = nil
        pin.reader.revoke()
        let end = capture.end
        Task { [client = pin.client, id = pin.id] in await end(client, id) }
    }

    private func state(_ studio: Studio) -> Phase {
        guard studio.target == "automatic", studio.connection == .online,
            !studio.snapshot.stopped, !studio.emergency,
            !studio.damagedPreferences, consent == Consent(studio)
        else { return .stopped }
        if studio.launching || studio.confirmRemote || studio.pendingRemote != nil
            || studio.liveToolReview || studio.reader.pinned
            || !studio.live.choices.isEmpty
            || studio.orderedRun != nil || studio.inquiry != nil || studio.pickingDisplays
            || studio.followup != nil || studio.readyWorkspace != nil || studio.live.appWindow.engaged
            || (studio.activeCommand != nil && studio.commandAgent?.state.isTerminal != true)
            || studio.active.contains(where: {
                $0.confirmation != nil || $0.target.hasPrefix("native:")
            })
        {
            return .paused
        }
        return .watching(studio.foregroundRevision)
    }

    private func watch(_ studio: Studio, _ id: UUID) {
        guard active, epoch == id else { return }
        let next = withObservationTracking {
            state(studio)
        } onChange: { [weak self, weak studio] in
            Task { @MainActor in
                if let studio { self?.watch(studio, id) }
            }
        }
        if next == .stopped {
            stop()
            status = "Window preview ended. Check access before starting again."
            return
        }
        guard phase != next else { return }
        phase = next
        worker?.cancel()
        retire()
        status = next == .paused ? "Window preview paused during the task" : "Checking the front window"
        schedule()
    }

    /// An interrupted screen read may take time to unwind. Its completion
    /// wakes the latest request instead of launching overlapping captures.
    private func schedule() {
        guard worker == nil, owner != nil, case .watching = phase else { return }
        worker = Task { [weak self] in
            if let delay = await self?.sample() { try? await Task.sleep(for: delay) }
            self?.worker = nil
            self?.schedule()
        }
    }

    private func current(_ studio: Studio) -> Bool {
        !Task.isCancelled && owner === studio && state(studio) == phase && active
    }

    private func authorized(_ studio: Studio, _ app: CommandApp) -> Bool {
        current(studio) && capture.authorized(studio) && (!images || capture.screenAccess())
            && (try? studio.environment.foreground()) == app
    }

    private func bind(_ studio: Studio, to app: CommandApp) async throws -> Binding {
        guard let pid = app.pid, pid > 0, app.bundle.wholeMatch(of: /[a-zA-Z0-9._-]+/) != nil,
            ![
                "org.orbit.local", "com.apple.loginwindow", "com.apple.systemuiserver",
                "com.apple.notificationcenterui", "com.apple.dock", "com.apple.windowmanager",
            ]
            .contains(app.bundle.lowercased()),
            !studio.preferences.excludedApps.contains(where: {
                $0.caseInsensitiveCompare(app.bundle) == .orderedSame
            })
        else { throw Unavailable.access }
        try studio.checkAutomaticAccess(to: app)
        if DisplaySafety.isBrowser(app.bundle, registered: [])
            || DisplaySafety.isBrowser(app.bundle, registered: capture.webHandlers())
        {
            throw Unavailable.browser
        }
        let target = NativeTarget(bundle: app.bundle, application: app.url)
        let key = "native:" + app.bundle
        let route = ResolvedCommand(target: key, title: app.name, mode: .guide, goal: "", native: target)
        let scope = try studio.scope(key, route: route)
        var policy = studio.policy(target: key, scope: scope)
        // This is separate, explicit consent to local capture. Never infer
        // it from the profile's remote image setting.
        policy.shareImage = images
        let reader = try await capture.open(studio, target, pid)
        guard authorized(studio, app) else { reader.revoke(); throw CancellationError() }
        return Binding(app: app, reader: reader, policy: policy, client: studio.client)
    }

    private func read(_ pin: Binding, _ studio: Studio) async throws -> RawView {
        if images && ContinuousClock.now >= nextImage {
            do {
                return try await pin.reader.observe(true)
            } catch {
                // A screen capture may be unavailable while the AX grant is
                // still valid. Never retry a privacy rejection as text only.
                guard authorized(studio, pin.app), try await pin.reader.matchesFocus(),
                    authorized(studio, pin.app)
                else { throw CancellationError() }
                nextImage = .now.advanced(by: .seconds(8))
            }
        }
        return try await pin.reader.observe(false)
    }

    private func show(_ view: LiveWindowPreview) {
        if view.unchanged(from: preview) {
            unchanged = min(3, unchanged + 1)
        } else {
            unchanged = 0
            preview = view
        }
        if view.image != nil {
            status = "Local window text and image"
        } else {
            status = view.elements.isEmpty ? "No unmasked window text" : "Local window text"
        }
        // A slow or unresponsive target must not leave a stale sample visible.
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard let self, self.preview != nil else { return }
            self.preview = nil
            self.status = "Waiting for a fresh window preview"
        }
    }

    private func sample() async -> Duration {
        guard let studio = owner, current(studio) else { return .zero }
        guard capture.authorized(studio) else {
            stop()
            status = "Window access ended. Check Accessibility and the local engine."
            return .zero
        }
        if images && !capture.screenAccess() {
            retire()
            images = false
        }
        guard let app = try? studio.environment.foreground() else {
            retire()
            status = "Bring a permitted Mac app forward"
            return .seconds(1)
        }
        if pin?.app != app { retire() }
        do {
            if let pin, (try? await pin.reader.matchesFocus()) != true {
                try Task.checkCancellation()
                retire()
            }
            guard authorized(studio, app) else { throw CancellationError() }
            if pin == nil { pin = try await bind(studio, to: app) }
            guard let pin else { throw CancellationError() }
            let raw = try await read(pin, studio)
            try Task.checkCancellation()
            let expires = ContinuousClock.now.advanced(by: .seconds(4))
            if raw.elements.contains(where: { $0.role == "AXWebArea" }) { throw Unavailable.browser }
            guard raw.target == "native:" + app.bundle, raw.source == "accessibility",
                raw.origin.isEmpty, raw.width > 0, raw.height > 0, raw.fingerprint != "not-running",
                raw.image == nil || (images && raw.ocrComplete),
                (try? await pin.reader.matchesFocus()) == true, authorized(studio, app)
            else { throw CancellationError() }
            let sample = WindowSample(
                sessionId: pin.id, raw: raw, policy: pin.policy, labels: studio.labels)
            let filtered = try await capture.filter(pin.client, sample)
            try Task.checkCancellation()
            guard (try? await pin.reader.matchesFocus()) == true, authorized(studio, app) else {
                throw CancellationError()
            }
            guard ContinuousClock.now < expires else { throw Unavailable.stale }
            show(try filtered.preview(of: sample, app: app.name))
            return .milliseconds(min(2000, (images ? 900 : 450) * (1 + unchanged)))
        } catch {
            guard current(studio) else { return .zero }
            preview = nil
            unchanged = 0
            if case Unavailable.browser = error {
                retire()
                status = "Browser windows stay out of the local preview"
                return .seconds(2)
            }
            if error is CancellationError || !authorized(studio, app) {
                retire()
                status = "Checking the front window"
                return .milliseconds(200)
            }
            status =
                pin == nil ? "Choose a permitted Mac window" : "Window hidden · check access and masks"
            return .seconds(1)
        }
    }
}
