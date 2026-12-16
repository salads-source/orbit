import AppKit
import Carbon
import OrbitCore
import OrbitUI

@MainActor final class Shortcuts {
    private let studio: Studio
    private var local: Any?
    private var global: Any?
    private var handler: EventHandlerRef?
    private var registrations: [EventHotKeyRef] = []
    private var previous: TimeInterval?
    private static weak var active: Shortcuts?

    init(studio: Studio) { self.studio = studio }

    func start() {
        if studio.isTesting { installLocal(); return }
        Self.active = self
        var events = [
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ in
                guard let event else { return OSStatus(eventNotHandledErr) }
                var key = EventHotKeyID()
                let result = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID), nil,
                    MemoryLayout<EventHotKeyID>.size, nil, &key)
                guard result == noErr, key.signature == 0x4F524254 else {
                    return OSStatus(eventNotHandledErr)
                }
                let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
                let identifier = key.id
                Task { @MainActor in Shortcuts.active?.hotkey(identifier, pressed: pressed) }
                return noErr
            }, events.count, &events, nil, &handler)
        installLocal()
        refreshEscapeMonitor()
        update()
    }

    private func installLocal() {
        local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == kVK_Escape && !event.isARepeat {
                MainActor.assumeIsolated { self?.escape(at: event.timestamp) }
            }
            return event
        }
    }

    func refreshEscapeMonitor() {
        let permitted = CGPreflightListenEventAccess() || AXIsProcessTrusted()
        if !permitted, let global {
            NSEvent.removeMonitor(global)
            self.global = nil
        }
        if permitted && global == nil {
            global = NSEvent.addGlobalMonitorForEvents(matching: [
                .keyDown, .leftMouseDown,
                .rightMouseDown, .otherMouseDown, .mouseMoved, .scrollWheel,
            ]) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, !self.studio.isOwnEvent(event) else { return }
                    if event.type == .keyDown && event.keyCode == kVK_Escape && !event.isARepeat {
                        self.escape(at: event.timestamp)
                    }
                    self.studio.userIntervention(motion: event.type == .mouseMoved)
                }
            }
        }
    }

    private func escape(at time: TimeInterval) {
        if let previous, time > previous && time - previous < 0.85 {
            self.previous = nil
            studio.emergencyStop()
        } else {
            previous = time
        }
    }

    private func hotkey(_ identifier: UInt32, pressed: Bool) {
        if identifier == 1 && pressed { studio.present(.command) }
        if identifier == 2 { studio.holdToTalk(pressed) }
    }

    private func keyCode(_ key: Preferences.Shortcut) -> Int? {
        switch key {
        case .space: kVK_Space
        case .o: kVK_ANSI_O
        case .v: kVK_ANSI_V
        case .k: kVK_ANSI_K
        case .j: kVK_ANSI_J
        case .backslash: kVK_ANSI_Backslash
        case .disabled: nil
        }
    }

    func update() {
        guard !studio.isTesting else { return }
        unregister()
        studio.shortcutIssue = nil
        studio.installedHotkeys = false
        for (offset, key) in [studio.preferences.commandShortcut, studio.preferences.voiceShortcut]
            .enumerated()
        {
            guard let code = keyCode(key) else { continue }
            let identifier = EventHotKeyID(signature: 0x4F524254, id: UInt32(offset + 1))
            var result: EventHotKeyRef?
            let status = RegisterEventHotKey(
                UInt32(code), UInt32(controlKey | optionKey), identifier,
                GetApplicationEventTarget(), 0, &result)
            if status == noErr, let result {
                registrations.append(result)
                if offset == 0 { studio.installedHotkeys = true }
            } else {
                studio.shortcutIssue =
                    "Shortcut \(key.title) is unavailable. Choose another combination."
            }
        }
    }

    private func unregister() {
        for key in registrations { UnregisterEventHotKey(key) }
        registrations.removeAll()
    }

    func stop() {
        unregister()
        if let local { NSEvent.removeMonitor(local) }
        if let global { NSEvent.removeMonitor(global) }
        if let handler { RemoveEventHandler(handler) }
        Self.active = nil
    }
}
