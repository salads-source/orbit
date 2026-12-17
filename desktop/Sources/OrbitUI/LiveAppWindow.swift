import Foundation
import Observation
import OrbitAccessibility
import OrbitCore

/// A launch ends locally. Keep only its window reference for the next
/// instruction. It is never a grant to read that application or a way to
/// upgrade the launch task's offline provider to a network provider.
@Observable @MainActor final class LiveAppWindow {
    private struct Link {
        let session: UUID
        let authority: ContinuationAuthority
        let title: String
        let target: String
        let task: String?
        let deadline: ContinuousClock.Instant
        var window: NativeTarget?
        var verified: Bool
    }
    private var link: Link?
    private(set) var revision: UUID?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    #if DEBUG
        @ObservationIgnored var testLifetime: Duration?
    #endif

    /// An expired reference must keep blocking implicit foreground selection.
    var engaged: Bool { revision != nil }
    var opening: String? { link?.verified == false ? link?.task : nil }
    var ready: Bool { link?.verified == true && link?.window != nil }
    var message: String {
        guard let link else { return "Window unavailable. Name the app again." }
        if link.verified { return "Next instruction goes to " + link.title }
        return "Waiting for " + link.title + " to open"
    }

    func remember(_ route: ResolvedCommand, task: String?, in studio: Studio) {
        clear(studio)
        guard let session = studio.live.id, studio.mode == .background,
            studio.target == "automatic", route.mode == .background,
            route.goal == "Open application", let native = route.native,
            route.target == "native:" + native.bundle,
            !studio.preferences.excludedApps.contains(native.bundle),
            studio.orderedRun == nil, studio.verifyText.isEmpty
        else { return }
        revision = UUID()
        // A text-only handoff uses the same original settings. Never
        // escalate a request to an image grant or fall through if unavailable.
        guard !studio.preferences.shareImage,
            (task == nil && route.alreadyRunning != nil && native.window?.boundToDocument == true)
                || (route.launchIfNeeded && native.requireStopped
                    && task.map(studio.live.owns) == true)
        else { return }
        var duration: Duration = .seconds(min(120, studio.preferences.ttlMinutes * 60))
        #if DEBUG
            if studio.isTesting, let testLifetime { duration = testLifetime }
        #endif
        let deadline = ContinuousClock.now.advanced(by: duration)
        link = Link(
            session: session, authority: ContinuationAuthority(CommandScope(studio)),
            title: route.title, target: route.target, task: task, deadline: deadline,
            window: task == nil ? native : nil, verified: task == nil)
        scheduleRemaining(studio, until: deadline)
    }

    /// NativeSession has already verified the PID and window. Wait for the
    /// engine's terminal receipt before treating the launch as successful.
    func received(_ window: NativeTarget?, id: String, in studio: Studio) {
        guard opening == id, studio.activeCommand == id, studio.live.owns(id) else { return }
        guard let window, !window.requireStopped, link?.target == "native:" + window.bundle,
            window.window?.boundToDocument == true
        else { invalidate(studio); return }
        link?.window = window
    }

    func reconcile(_ studio: Studio) {
        guard let link else { return }
        guard current(link, studio) else { invalidate(studio); return }
        guard !link.verified, let id = link.task, let task = studio.commandAgent, task.id == id
        else { return }
        if task.state == .completed, task.target == link.target, link.window != nil {
            self.link?.verified = true
            revision = UUID()
            // Keep the original monotonic deadline; the first turn may
            // already have consumed part of its allowance awaiting review.
            scheduleRemaining(studio, until: link.deadline)
        } else if task.state.isTerminal || task.state == .paused || task.requiresRestart == true {
            invalidate(studio)
        }
    }

    private func scheduleRemaining(_ studio: Studio, until deadline: ContinuousClock.Instant) {
        expiry?.cancel()
        let expected = revision
        expiry = Task { [weak self, weak studio] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, let studio, self.revision == expected else { return }
            self.invalidate(studio)
        }
    }

    private func current(_ link: Link, _ studio: Studio) -> Bool {
        link.session == studio.live.id && .now < link.deadline
            && studio.connection == .online && !studio.emergency && !studio.snapshot.stopped
            && !studio.damagedPreferences && studio.target == "automatic" && studio.mode == .background
            && studio.activeCommand == link.task && studio.followup == nil
            && studio.readyWorkspace == nil && !studio.preferences.shareImage
            && link.authority == ContinuationAuthority(CommandScope(studio))
    }

    func route(_ instruction: String, in studio: Studio) throws -> ResolvedCommand {
        guard let link, link.verified, let native = link.window, current(link, studio),
            !studio.reader.pinned, studio.verifyText.isEmpty, studio.orderedRun == nil,
            !instruction.isEmpty
        else {
            throw UserIssue("The window isn’t ready. Name the app, or release the window first.")
        }
        let route = ResolvedCommand(
            target: link.target, title: link.title, mode: .background, goal: instruction,
            native: native, launchReference: revision)
        _ = try studio.scope(link.target, route: route)
        return route
    }

    func valid(_ route: ResolvedCommand?, in studio: Studio) -> Bool {
        guard let route, let expected = route.launchReference else { return true }
        guard expected == revision, let link, current(link, studio),
            link.verified, let window = link.window?.window, let selected = route.native?.window
        else { return false }
        return route.target == link.target && window.id == selected.id
            && window.matchesDocument(selected)
    }

    private func invalidate(_ studio: Studio) {
        clear(studio)
        revision = UUID()
    }

    func clear(_ studio: Studio) {
        expiry?.cancel()
        expiry = nil
        if let pending = studio.pendingRemote, pending.route?.launchReference != nil {
            if pending.draft == studio.draft { studio.draft = "" }
            studio.declineRemote()
        }
        link = nil
        revision = nil
    }
}
