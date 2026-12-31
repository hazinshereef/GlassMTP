import SwiftUI

/// One photo as large as the window allows. The arrow keys go through the others, and Esc closes it.
struct PhotoViewer: View {
    let model: AppModel
    let viewer: AppModel.Viewer
    @State private var small: NSImage?
    @State private var full: NSImage?
    @State private var isLoading = false
    @State private var problem: String?

    private var entry: FileEntry { viewer.entry }
    private var index: Int { viewer.list.firstIndex { $0.id == entry.id } ?? 0 }

    var body: some View {
        VStack(spacing: 0) {
            header
            picture.frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .leading) { step("Previous", "chevron.left", -1, .leftArrow) }
                .overlay(alignment: .trailing) { step("Next", "chevron.right", 1, .rightArrow) }
        }
        .background(.ultraThickMaterial)
        .task(id: entry.id) { await load() }
        .accessibilityAddTraits(.isModal)
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name).font(.headline).lineLimit(1).truncationMode(.middle)
                Text([entry.modified?.formatted(date: .long, time: .shortened), entry.size.formatted(.byteCount(style: .file)),
                      "\(index + 1) of \(viewer.list.count.formatted())"].compactMap(\.self).joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            if isLoading { ProgressView().controlSize(.small) }
            Spacer()
            Text("Copy to").foregroundStyle(.secondary)
            DestinationMenu(model: model)
            Button("Copy to Mac", systemImage: "arrow.down") { model.copy([entry], to: model.mac) }.buttonStyle(.glassProminent)
            Button("Delete…", systemImage: "trash") { model.deleting = [entry] }
                .labelStyle(.iconOnly).quietButton().keyboardShortcut(.delete).disabled(model.isDeleting).help("Delete from the phone")
            Button("Close", systemImage: "xmark") { model.viewer = nil }
                .labelStyle(.iconOnly).quietButton().keyboardShortcut(.cancelAction).help("Close")
        }
        .padding(14)
    }

    @ViewBuilder private var picture: some View {
        ZStack {
            if let image = full ?? small {
                Image(nsImage: image).resizable().scaledToFit()
                    .clipShape(.rect(cornerRadius: 10))
                    .accessibilityLabel(entry.name)
            }
            if Gallery.isVideo(entry) {
                Button("Play Video", systemImage: "play.fill") { model.showPreview(entry) }
                    .labelStyle(.iconOnly).font(.largeTitle).quietButton().controlSize(.extraLarge).help("Play")
            } else if let problem {
                Text(problem).padding(12).glassEffect(in: .capsule)
            }
        }
        .padding(.horizontal, 64).padding(.bottom, 20)
    }

    private func step(_ title: String, _ icon: String, _ by: Int, _ key: KeyEquivalent) -> some View {
        Button(title, systemImage: icon) { model.viewer?.entry = viewer.list[index + by] }
            .labelStyle(.iconOnly).font(.title2).quietButton().controlSize(.large)
            .keyboardShortcut(key, modifiers: [])
            .disabled(!viewer.list.indices.contains(index + by))
            .padding(12)
    }

    private func load() async {
        (small, full, problem, isLoading) = (nil, nil, nil, !Gallery.isVideo(entry))
        small = await model.thumbnail(entry)
        guard isLoading, !Task.isCancelled else { return }
        do {
            let image = try await model.photo(entry)
            guard !Task.isCancelled else { return }
            if image == nil { problem = "This picture can't be shown here. Copy it to your Mac to open it." }
            withAnimation(.easeOut(duration: 0.2)) { full = image }
        } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        if !Task.isCancelled { isLoading = false }
    }
}
