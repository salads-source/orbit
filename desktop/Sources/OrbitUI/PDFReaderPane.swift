import SwiftUI

struct PDFReaderPane: View {
    @Environment(Studio.self) private var studio
    @State private var discarding = false

    var body: some View {
        let reader = studio.reader
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "doc.richtext").foregroundStyle(Ink.accent)
                Text(verbatim: reader.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                if reader.busy || reader.saving { ProgressView().controlSize(.small) }
                Spacer(minLength: 0)
                if reader.pinned {
                    Button {
                        reader.step(-1, studio: studio)
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .accessibilityLabel("Previous PDF page")
                    .disabled(reader.page <= 1 || reader.needsReview || !studio.draft.isEmpty)
                    Text("\(reader.page) / \(reader.pageCount)").monospacedDigit()
                    Button {
                        reader.step(1, studio: studio)
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .accessibilityLabel("Next PDF page")
                    .disabled(
                        reader.page >= reader.pageCount || reader.needsReview || !studio.draft.isEmpty)
                } else {
                    Button("Show PDF") { reader.step(0, studio: studio) }
                        .disabled(!studio.draft.isEmpty || reader.needsReview)
                }
                if reader.markCount > 0 {
                    Button("Save copy…") { reader.showSavePanel(studio) }
                        .disabled(!reader.canSave(studio) || studio.isTesting)
                }
                Button(reader.unsaved ? "Discard…" : "Close") {
                    if reader.unsaved { discarding = true } else { reader.close(studio) }
                }
                .confirmationDialog("Discard all unsaved highlights?", isPresented: $discarding) {
                    Button("Discard and close", role: .destructive) { reader.close(studio) }
                    Button("Keep reading", role: .cancel) {}
                }
            }
            if let plan = reader.pending {
                Label(
                    "Share \(plan.contentLabel) once with \(plan.provider.rawValue)",
                    systemImage: "text.page"
                )
                .font(.callout.weight(.medium))
                Text(verbatim: "\(plan.profile.model) · \(plan.destination) · Public text only")
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: plan.instruction).fontWeight(.medium)
                        Text(verbatim: plan.evidence)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .textSelection(.enabled).frame(maxHeight: 146)
                HStack {
                    Text(
                        plan.operation == .passage
                            ? "Select an exact passage for the local copy."
                            : "Answer from \(plan.contentLabel)."
                    )
                    .foregroundStyle(.secondary).font(.caption)
                    Spacer()
                    Button("Cancel") { reader.dismissReview(studio) }
                    Button("Allow once") {
                        studio.run { try await reader.approve(plan.id, studio: studio) }
                    }
                    .buttonStyle(.borderedProminent).tint(Ink.accent)
                    .disabled(!studio.canDispatch || !reader.pinned)
                }
            } else if reader.pinned {
                if let response = reader.response {
                    ScrollView {
                        Text(verbatim: response).frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }.frame(maxHeight: 64).font(.callout)
                }
                Text(
                    reader.unsaved
                        ? "Unsaved highlights clear when this Live session or grant ends."
                        : "Local reader · Try “next page” or “highlight the deadline”."
                )
                .foregroundStyle(.secondary).font(.caption)
            }
        }
        .buttonStyle(.bordered).controlSize(.small)
    }
}
