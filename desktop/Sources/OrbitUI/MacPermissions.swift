import AVFoundation
import ApplicationServices
import CoreGraphics
import Speech
import SwiftUI

enum MacPermission: String, CaseIterable, Identifiable {
    case accessibility = "Accessibility"
    case screen = "Screen recording"
    case microphone = "Microphone"
    case speech = "Speech recognition"
    case listen = "Input monitoring"

    var id: Self { self }
    var purpose: String {
        switch self {
        case .accessibility: "Read controls and use permitted native actions."
        case .screen: "Capture an assigned window for images or read the display windows you include."
        case .microphone: "Receive speech during an active voice session."
        case .speech:
            "Apple uses on-device recognition by default. Network processing requires separate consent."
        case .listen: "Detect two Escape presses outside Orbit and pause for your input."
        }
    }
    var granted: Bool {
        switch self {
        case .accessibility: AXIsProcessTrusted()
        case .screen: CGPreflightScreenCaptureAccess()
        case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case .speech: SFSpeechRecognizer.authorizationStatus() == .authorized
        case .listen: CGPreflightListenEventAccess()
        }
    }

    @MainActor func request() async {
        switch self {
        case .accessibility:
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        case .screen:
            _ = CGRequestScreenCaptureAccess()
        case .microphone:
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        case .speech:
            _ = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0.rawValue) }
            }
        case .listen:
            _ = CGRequestListenEventAccess()
        }
    }
}

struct PermissionList: View {
    @Bindable var studio: Studio
    @State private var granted = Set<MacPermission>()
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            ForEach(MacPermission.allCases) { permission in
                HStack(alignment: .center, spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(permission.rawValue).fontWeight(.medium)
                        Text(permission.purpose).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if granted.contains(permission) {
                        Label("Allowed", systemImage: "checkmark.circle").foregroundStyle(Ink.accent)
                    } else {
                        Button("Request") {
                            guard !studio.isTesting else { return }
                            Task {
                                await permission.request()
                                refresh()
                            }
                        }
                        .disabled(studio.isTesting)
                        .accessibilityLabel("Request \(permission.rawValue)")
                    }
                }
            }
            HStack {
                Button("Refresh access") { refresh() }
                Button("Open Privacy & Security") {
                    if let url = URL(
                        string: "x-apple.systempreferences:com.apple.preference.security?Privacy")
                    {
                        NSWorkspace.shared.open(url)
                    }
                }.disabled(studio.isTesting)
            }
            Text(
                "You can skip each request. Reopen Orbit if macOS asks you to restart after a permission change."
            )
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
        { _ in refresh() }
    }

    private func refresh() {
        if !studio.isTesting { granted = Set(MacPermission.allCases.filter(\.granted)) }
    }
}
