import SwiftUI

struct LiveFilesPane: View {
    @Environment(Studio.self) private var studio

    var body: some View {
        @Bindable var files = studio.liveFiles
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label(files.operation, systemImage: "folder").fontWeight(.medium)
                if let folder = files.folder {
                    Text(verbatim: folder.path).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(folder.path)
                }
                Spacer(minLength: 4)
                if files.busy { ProgressView().controlSize(.small) }
                Button(files.needsReview ? "Cancel" : files.folder == nil ? "Done" : "Release folder") {
                    files.dismiss(studio)
                }
                .disabled(files.busy)
            }
            if let offer = files.offer {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: offer.description)
                        if let content = offer.content {
                            Text(content.isEmpty ? "Empty text file" : "Complete new contents")
                                .font(.caption).foregroundStyle(.secondary)
                            if !content.isEmpty {
                                Text(verbatim: content).font(.system(.callout, design: .monospaced))
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .frame(height: offer.content == nil ? 86 : 134)
                .id(offer.id)
                HStack {
                    Text("Recovery copies stay on this Mac.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(offer.undo ? "Undo change" : "Apply change") {
                        studio.run { try await files.confirm(offer.id, studio: studio) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!studio.canDispatch || files.busy)
                    .accessibilityIdentifier("live.files.confirm")
                }
            } else if files.needsReview && !files.busy {
                Text(
                    "Choose the folder containing your files. Review the exact change before applying it."
                )
                .foregroundStyle(.secondary)
                HStack {
                    Toggle("Reuse this folder during Live", isOn: $files.reuse)
                    Spacer()
                    Button("Choose folder…") { files.choose(studio) }
                        .disabled(studio.isTesting || !studio.canDispatch)
                        .accessibilityIdentifier("live.files.choose")
                }
                Text(
                    "Access ends with Live or after \(studio.preferences.ttlMinutes) minutes. Confirm each change separately."
                )
                .font(.caption).foregroundStyle(.secondary)
            } else if let status = files.status {
                HStack {
                    Text(status)
                    Spacer()
                    if files.canUndo {
                        Button("Review undo…") {
                            studio.run { try await files.reviewUndo(studio) }
                        }.disabled(!studio.canDispatch || !studio.draft.isEmpty)
                            .accessibilityIdentifier("live.files.undo")
                    }
                }
                if files.folder != nil {
                    Text(
                        files.reusingFolder
                            ? "Folder available for new reviews." : "Folder retained for this undo only."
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
