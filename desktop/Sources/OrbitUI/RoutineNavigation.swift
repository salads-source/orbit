import OrbitCore
import SwiftUI

/// Transient only. A refreshed review must always start on "Allow once".
struct RoutineNavigationChoice {
    private var selected: Offer?

    struct Offer: Equatable {
        let id: String
        let target: String
        let nonce: String
        let repeats: Int

        init?(_ task: Agent) {
            guard task.canContinue, task.state == .waitingForUser,
                task.mode == .autonomous && task.target == "web"
                    || task.mode == .background && task.target.hasPrefix("chrome:"),
                let review = task.confirmation, review.verb == .click,
                let repeats = review.routineNavigation, (1...12).contains(repeats)
            else { return nil }
            self.id = task.id
            self.target = task.target
            self.nonce = review.nonce
            self.repeats = repeats
        }
    }

    func enabled(for offer: Offer?) -> Bool {
        offer != nil && selected == offer
    }

    mutating func choose(_ offer: Offer, enabled: Bool) {
        selected = enabled ? offer : nil
    }
}

struct RoutineNavigationToggle: View {
    let offer: RoutineNavigationChoice.Offer
    @Binding var choice: RoutineNavigationChoice

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(
                "Allow routine navigation on this page",
                isOn: Binding(
                    get: { choice.enabled(for: offer) },
                    set: { choice.choose(offer, enabled: $0) })
            )
            .toggleStyle(.checkbox)
            let count = offer.repeats == 1 ? "one more click" : "up to \(offer.repeats) more clicks"
            Text(
                "Allow \(count) on this button after verified progress, for this instruction only. Pause to stop. Use only on trusted sites. Page scripts can change data."
            )
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
