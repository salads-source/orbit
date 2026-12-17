import SwiftUI

struct BrowserScrollSettings: View {
    @Bindable var studio: Studio

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Toggle(
                "Scroll without asking",
                isOn: Binding(
                    get: { studio.preferences.quickScroll },
                    set: { enabled in
                        var prefs = studio.preferences
                        prefs.quickScroll = enabled
                        if !enabled { prefs.plannerScroll = false }
                        studio.preferences = prefs
                    }))
            Text(
                "Say or type “Scroll down” or “Scroll up three times” on an authorised web page. Orbit handles these commands locally, up to 10 steps at a time."
            )
            .font(.callout).foregroundStyle(.secondary)
            if studio.preferences.quickScroll {
                Toggle("Include AI-planned scrolling", isOn: $studio.preferences.plannerScroll)
                    .padding(.top, 5)
                Text(
                    "Let the agent scroll up to 10 times per instruction on the same page. This can load more content and share newly visible text or images with the selected model. Your privacy filters still apply."
                )
                .font(.callout).foregroundStyle(.secondary)
            }
            Label(
                studio.preferences.readOnly
                    ? "Read-only tasks cannot scroll."
                    : "Clicks, typing and submissions still need your approval.",
                systemImage: "hand.raised"
            )
            .font(.callout).foregroundStyle(.secondary)
        }
        .disabled(studio.preferences.readOnly)
        .fixedSize(horizontal: false, vertical: true)
    }
}
