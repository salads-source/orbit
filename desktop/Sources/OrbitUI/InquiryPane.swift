import OrbitCore
import SwiftUI

struct InquiryPane: View {
    @Bindable var studio: Studio
    @Bindable var review: LocalInquiry

    private var header: (String, String) {
        switch review.phase {
        case .provider: ("lock.shield", "Review model request")
        case .thinking:
            (
                "point.3.connected.trianglepath.dotted",
                review.busy ? "Planning on this Mac" : "Plan on this Mac"
            )
        case .outline: ("list.number", "Review steps")
        case .filters, .matches: ("folder", "Find a file")
        case .excerpt: ("doc.text", review.selection == nil ? "Review result" : "Filtered excerpt")
        case .writing:
            review.answering
                ? ("text.magnifyingglass", "Checking sources") : ("pencil", "Preparing a draft")
        case .answer: ("text.quote", "Answer from selected sources")
        case .draft: ("square.and.pencil", "Unsent draft")
        case .permission: ("envelope", "Open this draft in Apple Mail?")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: header.0).foregroundStyle(Ink.accent)
                Text(header.1).fontWeight(.semibold)
                if review.busy { ProgressView().controlSize(.small) }
                Spacer()
                if review.spentCalls > 0 {
                    Text(
                        "\(review.spentCalls) \(review.spentCalls == 1 ? "call" : "calls") · \(review.spentTokens) tokens"
                    )
                    .font(.caption).foregroundStyle(.secondary)
                } else if review.phase != .provider {
                    Text("On this Mac").font(.caption).foregroundStyle(.secondary)
                }
                IconButton("Close and clear this review", "xmark") { studio.closeInquiry() }
            }
            Group {
                switch review.phase {
                case .provider: providerReview
                case .thinking:
                    if !review.busy && !review.unusable {
                        Button("Try again") { studio.suggestOutline(onDevice: review.planner == .apple) }
                    }
                case .outline:
                    outline
                case .filters, .matches:
                    FindPane(studio: studio, review: review)
                case .excerpt:
                    excerpt
                case .writing:
                    Text("Checking the selected text and permissions…").foregroundStyle(.secondary)
                case .draft:
                    writer
                case .answer:
                    AnswerPane(studio: studio, review: review)
                case .permission:
                    permission
                }
            }.disabled(review.busy)
            if let error = review.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12).background(Ink.fill, in: RoundedRectangle(cornerRadius: 11))
        .onChange(of: review.phase) { _, _ in studio.present(.resizeCommand) }
        .onChange(of: review.error) { _, _ in studio.present(.resizeCommand) }
        .onChange(of: review.busy) { _, _ in studio.present(.resizeCommand) }
    }

    @ViewBuilder private var providerReview: some View {
        if let offer = review.pending {
            VStack(alignment: .leading, spacing: 7) {
                Text(verbatim: "\(offer.provider.title) · \(offer.profile.model) · \(offer.destination)")
                    .font(.callout.weight(.medium)).textSelection(.enabled)
                switch offer.operation {
                case .outline:
                    Caption("Instruction only · Website addresses are replaced with references")
                case .draft:
                    Caption("Instruction and filtered text for an unsent draft")
                case .answer:
                    Caption("Instruction and selected text for one answer · No actions")
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: offer.instruction)
                        if !offer.evidence.isEmpty {
                            Divider()
                            Text(verbatim: offer.evidence)
                        }
                    }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 98)
                HStack {
                    Text(
                        offer.labels.joined(separator: " · ")
                            + (offer.remote ? " · Provider charges may apply" : " · Local endpoint")
                    )
                    .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { studio.closeInquiry() }
                    Button("Allow once") { studio.approveSuggestion(review, id: offer.id) }
                        .buttonStyle(.borderedProminent)
                }
            }
        } else if review.busy {
            Text("Waiting for \(review.planner.title)…").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var outline: some View {
        if let plan = review.proposal {
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    if plan.current { Text("Use the original instruction in the current view.") }
                    if let prefix = plan.beforeSearch {
                        steps(prefix)
                        Label("Choose a folder and review matching files", systemImage: "folder")
                    }
                    if let command = plan.command {
                        steps(command, offset: plan.beforeSearch.map { $0.steps.count + 1 } ?? 0)
                    }
                    if plan.compose || plan.answer {
                        Label(
                            plan.answer
                                ? "Choose sources for one answer" : "Review an unsent draft on this Mac",
                            systemImage: plan.answer ? "text.quote" : "pencil")
                        if let match = review.selection {
                            Text(
                                verbatim:
                                    "Only the final response can use \(([match.relative] + review.extraFiles.map { $0.match.relative }).joined(separator: ", ")). Other steps receive no file contents."
                            )
                            .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(
                height: min(
                    165,
                    CGFloat(
                        (plan.command?.steps.count ?? 1) * 46
                            + (plan.compose || plan.answer ? 46 : 0)
                            + (plan.beforeSearch == nil ? 0 : 100))))
            HStack {
                Text("Each destination has its own permissions. Close this review to edit your request.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(
                    plan.compose && plan.command == nil && plan.beforeSearch == nil
                        ? "Write draft" : "Use these steps"
                ) {
                    studio.runOutline(review)
                }.buttonStyle(.borderedProminent)
                    .disabled(studio.mode == .dryRun)
            }
        }
    }

    private func steps(_ command: OrderedCommand, offset: Int = 0) -> some View {
        ForEach(Array(command.steps.enumerated()), id: \.offset) { index, step in
            HStack(alignment: .firstTextBaseline) {
                Text("\(offset + index + 1)").monospacedDigit().foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    if case .website(let url, _) = step.destination {
                        Text(verbatim: url).fontWeight(.medium)
                    } else {
                        Text(verbatim: step.title).fontWeight(.medium)
                    }
                    Text(verbatim: step.instruction ?? "Open only").foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var sourceChoices: some View {
        if !review.sources.isEmpty && review.proposal?.command == nil {
            Text(review.answering ? "Choose results for the answer" : "Include results in this draft")
                .font(.callout.weight(.medium))
            ForEach(review.sources) { source in
                if let task = studio.reviewedResult(source) {
                    Toggle(
                        isOn: Binding(
                            get: {
                                review.included.contains(source.id)
                            },
                            set: { enabled in
                                if enabled {
                                    review.included.insert(source.id)
                                } else {
                                    review.included.remove(source.id)
                                }
                                review.requestOnly = false
                                review.error = nil
                            })
                    ) {
                        Text(verbatim: source.title).font(.callout.weight(.medium))
                    }
                    Text(verbatim: task.summary).font(.callout).padding(.leading, 19)
                    if task.partialExcerpt {
                        Text("Partial excerpt · 1,500 character limit")
                            .font(.caption).foregroundStyle(.secondary).padding(.leading, 19)
                    }
                } else {
                    Label(
                        "\(source.title) has no verified text to include.", systemImage: "minus.circle"
                    )
                    .font(.callout).foregroundStyle(.secondary)
                }
            }
            if !review.answering, review.evidence == nil, review.included.isEmpty {
                Toggle("Write using only my original request", isOn: $review.requestOnly)
            }
        }
    }

    @ViewBuilder private var excerpt: some View {
        if review.evidence != nil || !review.sources.isEmpty {
            let ready =
                review.evidence?.excerpt.isEmpty == false || !review.included.isEmpty
                || review.extraFiles.contains { !$0.detail.excerpt.isEmpty }
                || (!review.answering && review.requestOnly)
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    if !review.extraFiles.isEmpty || !review.availableFiles.isEmpty {
                        FileSourcePicker(studio: studio, review: review)
                    }
                    if let detail = review.evidence {
                        if let match = review.selection {
                            Text(verbatim: match.relative).fontWeight(.medium).lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Text(verbatim: detail.excerpt.isEmpty ? "Empty file" : detail.excerpt)
                        Text(
                            (detail.truncated ? "Partial excerpt · " : "")
                                + detail.labels.joined(separator: " · ")
                        )
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    if !review.extraFiles.isEmpty {
                        AdditionalExcerpts(review: review)
                    }
                    sourceChoices
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(height: 150)
            HStack {
                if review.selection != nil && review.results != nil {
                    Button("Back to files") {
                        review.phase = .matches
                        review.evidence = nil
                        review.extraFiles.removeAll()
                        review.selection = nil
                        review.error = nil
                    }
                }
                Spacer()
                if review.proposal?.command != nil {
                    Button(
                        review.answering
                            ? "Use for answer and review next steps"
                            : review.proposal?.compose == true
                                ? "Use for draft and review next steps" : "Review next steps"
                    ) {
                        review.phase = .outline
                        review.error = nil
                    }.buttonStyle(.borderedProminent)
                } else {
                    if review.planner != .apple, OnDeviceModel.unavailable == nil {
                        Button(review.answering ? "Answer locally" : "Draft locally") {
                            studio.prepareResponse(review, onDevice: true)
                        }.disabled(
                            !ready)
                    }
                    Button(
                        "\(review.answering ? "Answer" : "Draft") with \(review.planner.title)",
                        systemImage: review.answering ? "text.quote" : "pencil"
                    ) {
                        studio.prepareResponse(review)
                    }.disabled(!ready || (review.planner == .apple && OnDeviceModel.unavailable != nil))
                }
            }
            if review.proposal?.command == nil, review.planner == .apple,
                let reason = OnDeviceModel.unavailable
            {
                Text(reason).font(.caption)
            }
        }
    }

    private var writer: some View {
        VStack(alignment: .leading, spacing: 9) {
            TextEditor(text: $review.body).font(.body)
                .frame(height: 140).scrollContentBackground(.hidden).padding(6)
                .background(Ink.fill, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel("Draft body")
            HStack {
                Text(studio.mailBlock ?? "Check the facts and edit before opening Mail.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Review for Mail…") { studio.reviewMail(review) }
                    .disabled(studio.mailBlock != nil || review.body.isEmpty)
            }
        }
    }

    private var permission: some View {
        VStack(alignment: .leading, spacing: 9) {
            ScrollView {
                Text(verbatim: review.reviewedBody ?? "").frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 138)
            Text(
                "Opens a new message with no recipients in Apple Mail. Its drafts may sync to your mail account. You control sending."
            )
            .font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Back to editing") {
                    review.reviewedBody = nil; review.phase = .draft
                }
                Spacer()
                Button("Open unsent draft") { studio.handToMail(review) }
                    .disabled(studio.mailBlock != nil || review.reviewedBody != review.body)
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}
