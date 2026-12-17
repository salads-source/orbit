import OrbitCore
import SwiftUI

struct FindPane: View {
    @Bindable var studio: Studio
    @Bindable var review: LocalInquiry

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let results = review.results {
                HStack {
                    if let folder = review.folder {
                        Text(verbatim: folder.path).lineLimit(1).truncationMode(.middle).help(
                            folder.path)
                    }
                    Spacer()
                    Button("Change filters") { review.discardResults() }
                    Button("Release folder") {
                        review.folder = nil; review.discardResults()
                    }
                }
                if results.matches.isEmpty {
                    Text("No matching files found. Try fewer words or a different folder.")
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(results.matches) { match in row(match) }
                        }
                    }.frame(height: min(190, CGFloat(results.matches.count * 46)))
                }
                Text(
                    "\(results.scanned) entries checked · \(results.matches.count) shown"
                        + (results.truncated ? " · Partial results. Narrow your search." : "")
                )
                .font(.caption).foregroundStyle(.secondary)
                if let command = review.proposal?.command {
                    HStack {
                        Text("No file data will be passed along.").font(.caption)
                        Spacer()
                        Button("Review later steps") {
                            review.folder = nil
                            review.discardResults()
                            review.phase = .outline
                        }.help(command.steps.map(\.title).joined(separator: " → "))
                    }
                }
            } else {
                HStack(spacing: 8) {
                    TextField("Words in filename", text: $review.words).accessibilityLabel(
                        "Filename words")
                    TextField("Extensions", text: $review.extensions).frame(width: 110)
                        .accessibilityLabel("File extensions").help("For example pdf, md, txt")
                    Picker("Order", selection: $review.order) {
                        Text("Newest first").tag(LocalFileQuery.Order.recent)
                        Text("Oldest first").tag(LocalFileQuery.Order.oldest)
                        Text("Name").tag(LocalFileQuery.Order.name)
                    }.labelsHidden().frame(width: 120)
                }.textFieldStyle(.roundedBorder)
                Text(
                    "Searches names in one folder and its subfolders. Only a file you select for preview is read."
                )
                .font(.callout).foregroundStyle(.secondary)
                HStack {
                    if let folder = review.folder {
                        Text(verbatim: folder.path).lineLimit(1).truncationMode(.middle)
                        Button("Release") { review.folder = nil }
                    } else if review.proposal?.compose == true || review.answering {
                        Text("Next · Review filtered text").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 5)
                    Button("Choose folder…") { studio.chooseSearchFolder(review) }
                    if let folder = review.folder {
                        Button("Search") { studio.searchFolder(folder, review: review) }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
    }

    private func row(_ match: FileMatch) -> some View {
        HStack(spacing: 9) {
            Image(systemName: "doc").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: match.relative).fontWeight(.medium)
                    .lineLimit(1).truncationMode(.middle).help(match.relative)
                HStack {
                    Text(
                        Date(timeIntervalSince1970: match.modified),
                        format: .dateTime.year().month().day().hour().minute())
                    Text(ByteCountFormatter.string(fromByteCount: match.size, countStyle: .file))
                }.font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if match.canPreview {
                Button("Preview") { studio.inspectMatch(match, in: review, read: true) }
                    .accessibilityLabel("Preview \(match.relative)")
            }
            if studio.canRevealMatch {
                Button("Show in Finder") { studio.inspectMatch(match, in: review, read: false) }
                    .accessibilityLabel("Show \(match.relative) in Finder")
            } else if !match.canPreview {
                Text("Name only").font(.caption).foregroundStyle(.secondary)
            }
        }.frame(minHeight: 36)
    }
}
