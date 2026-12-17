import OrbitCore
import SwiftUI

/// A final answer is inert text. Keep the selected source records available
/// locally for checking without turning any of the response into a new goal.
struct AnswerPane: View {
    @Bindable var studio: Studio
    @Bindable var review: LocalInquiry
    @State private var showReferences = false

    private var readingHeight: CGFloat {
        let lines = review.body.components(separatedBy: .newlines).reduce(0) {
            $0 + max(1, ($1.count + 61) / 62)
        }
        return min(152, max(44, CGFloat(lines) * 21 + 6))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    if showReferences {
                        if let file = review.selection, let excerpt = review.evidence {
                            source(title: file.relative, text: excerpt.excerpt)
                            if excerpt.truncated { Caption("Partial file excerpt") }
                        }
                        ForEach(review.extraFiles) { file in
                            source(title: file.match.relative, text: file.detail.excerpt)
                            if file.detail.truncated { Caption("Partial file excerpt") }
                        }
                        ForEach(review.sources.filter { review.included.contains($0.id) }) { item in
                            if let task = studio.reviewedResult(item) {
                                source(title: item.title, text: task.summary)
                                if task.partialExcerpt { Caption("Partial excerpt") }
                            }
                        }
                    } else {
                        Text(verbatim: review.body).font(.body).lineSpacing(3)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(height: showReferences ? 152 : readingHeight)
            HStack {
                Text("\(review.answerProvider?.title ?? "Model") · Check important details")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                Button(showReferences ? "Show answer" : "Check sources") {
                    showReferences.toggle()
                }
                Button("Done") { studio.closeInquiry() }.buttonStyle(.borderedProminent)
            }
            .onChange(of: showReferences) { _, _ in studio.present(.resizeCommand) }
        }
    }

    @ViewBuilder private func source(title: String, text: String) -> some View {
        Text(verbatim: title).font(.callout.weight(.semibold)).foregroundStyle(Ink.accent)
        Text(verbatim: text).font(.callout)
    }
}
