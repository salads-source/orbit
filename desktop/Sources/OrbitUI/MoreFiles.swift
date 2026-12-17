import SwiftUI

/// Other text files in the same approved search, chosen one at a time.
/// Opening this list does not read any of the files.
struct FileSourcePicker: View {
    let studio: Studio
    @Bindable var review: LocalInquiry

    var body: some View {
        HStack {
            if !review.availableFiles.isEmpty {
                Menu {
                    ForEach(review.availableFiles) { file in
                        Button {
                            studio.includeFile(file, in: review)
                        } label: {
                            Text(verbatim: file.relative)
                        }
                    }
                } label: {
                    Label("Add another file", systemImage: "doc.badge.plus")
                }
                .fixedSize().accessibilityIdentifier("files.addSource")
            }
            Text("\(review.extraFiles.count + 1) of 4 files").font(.caption).foregroundStyle(.secondary)
        }
        .disabled(review.busy || review.unusable || review.pending != nil)
    }
}

struct AdditionalExcerpts: View {
    @Bindable var review: LocalInquiry

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(review.extraFiles) { file in
                Divider()
                HStack {
                    Text(verbatim: file.match.relative).fontWeight(.medium).lineLimit(1).truncationMode(
                        .middle)
                    Spacer()
                    Button {
                        guard review.phase == .excerpt, !review.busy, review.pending == nil else {
                            return
                        }
                        review.extraFiles.removeAll { $0.id == file.id }
                        review.error = nil
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain).accessibilityLabel(
                        "Remove \(file.match.relative) from this request")
                }
                Text(verbatim: file.detail.excerpt.isEmpty ? "Empty file" : file.detail.excerpt)
                Text(
                    (file.detail.truncated ? "Partial excerpt · " : "")
                        + file.detail.labels.joined(separator: " · ")
                )
                .font(.caption).foregroundStyle(.secondary)
            }
        }.disabled(review.busy || review.unusable || review.pending != nil)
    }
}
