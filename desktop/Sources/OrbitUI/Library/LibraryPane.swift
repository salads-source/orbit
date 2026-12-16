import OrbitCore
import OrbitIPC
import SwiftUI

struct LibraryPane: View {
    @Bindable var studio: Studio
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Picker("Library", selection: $studio.libraryTab) {
                    Text("Workflows").tag(0)
                    Text("Sharing").tag(1)
                    Text("Files").tag(2)
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 380)
                if studio.libraryTab == 0 {
                    WorkflowPane(studio: studio)
                } else if studio.libraryTab == 1 {
                    SharingPane(studio: studio)
                } else {
                    FilePane(studio: studio)
                }
            }.frame(maxWidth: 760, alignment: .leading)
                .padding(Ink.margin)
                .frame(maxWidth: .infinity)
        }
    }
}

struct SectionTitle: View {
    let title: String
    let icon: String
    let detail: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon).font(.headline).foregroundStyle(Ink.accent)
            Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(
                horizontal: false, vertical: true)
        }
    }
}
