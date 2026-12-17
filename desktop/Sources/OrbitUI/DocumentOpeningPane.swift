import SwiftUI

struct DocumentOpeningPane: View {
    @Environment(Studio.self) private var studio

    var body: some View {
        @Bindable var documents = studio.documents
        let destination = documents.application
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label(destination.rawValue, systemImage: "doc.viewfinder").fontWeight(.medium)
                if let folder = documents.folder {
                    Text(verbatim: folder.path)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .truncationMode(.middle).help(folder.path)
                }
                Spacer(minLength: 4)
                if documents.busy { ProgressView().controlSize(.small) }
                if documents.needsReview && !documents.busy {
                    Button(documents.folder == nil ? "Choose folder…" : "Change folder…") {
                        documents.choose(studio)
                    }
                    .disabled(studio.isTesting || !studio.canDispatch)
                }
                Button(
                    documents.folder != nil
                        ? "Release folder" : documents.needsReview ? "Cancel" : "Done"
                ) {
                    if destination == .reader { studio.reader.close(studio) }
                    documents.dismiss(studio)
                }
            }
            if let status = documents.status {
                Text(status).font(.callout).foregroundStyle(.secondary)
            }
            if documents.needsReview && !documents.busy {
                if let matches = documents.matches {
                    let suggestions = documents.suggestions
                    let files = matches.isEmpty ? suggestions : matches
                    if files.isEmpty {
                        Text(
                            "No permitted matches. Try another folder or ask again with a different name."
                        )
                    } else {
                        if !suggestions.isEmpty {
                            Label(
                                "Similar name only. Check the file before opening it.",
                                systemImage: "doc.text.magnifyingglass"
                            )
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                ForEach(files) { file in
                                    HStack {
                                        Text(verbatim: file.relative)
                                            .lineLimit(1).truncationMode(.middle).help(file.relative)
                                        Spacer()
                                        Button("Open in \(destination.rawValue)") {
                                            documents.open(file, studio: studio)
                                        }
                                        .accessibilityLabel(
                                            suggestions.isEmpty
                                                ? "Open \(file.relative) in \(destination.rawValue)"
                                                : "Open suggested file \(file.relative) in \(destination.rawValue)"
                                        )
                                        .disabled(!studio.canDispatch)
                                    }
                                }
                            }.padding(.trailing, 6)
                        }.frame(height: min(116, CGFloat(files.count * 32)))
                    }
                    if documents.partial {
                        Text("Partial results. Choose a visible file or narrow your search.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text(
                        "Search \(destination.formats) names in one folder and its subfolders on this Mac."
                    )
                    .foregroundStyle(.secondary)
                    if destination == .textEdit {
                        Text("Checks UTF-8 text up to 16 KiB locally. Protected text stays closed.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if destination == .reader {
                        Text(
                            "Local PDF Reader · Plain selectable text up to 8 MiB. Highlights stay in memory until you save a separate copy."
                        )
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle(
                        "Reuse this folder and open unique exact matches automatically during Live",
                        isOn: $documents.reuse)
                    Text(
                        "Similar names always need review. Access ends when you change the opening app, stop Live or reach \(studio.preferences.ttlMinutes) minutes."
                    )
                    .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .font(.callout)
        .padding(11)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
    }
}
