import SwiftUI

struct GalleryView: View {
    let model: AppModel
    @Bindable var gallery: Gallery
    @AppStorage("galleryTileSize") private var size = 140.0
    @FocusState private var hasKeyboard: Bool
    /// Where a Shift-click starts from.
    @State private var lastTicked: FileEntry.ID?

    var body: some View {
        VStack(spacing: 0) {
            header
            Group { if gallery.isChoosingAlbum { albumGrid } else { grid } }.overlay { placeholder }
                .panel().padding([.horizontal, .bottom], 20)
        }
        .safeAreaInset(edge: .bottom) {
            if !gallery.selection.isEmpty { selectionBar.transition(.move(edge: .bottom).combined(with: .opacity)) }
        }
        .animation(.smooth(duration: 0.25), value: gallery.selection.isEmpty)
        .animation(.smooth(duration: 0.25), value: gallery.openAlbum)
    }

    private var header: some View {
        HStack(spacing: 0) {
            if gallery.album != nil {
                Button("All Albums", systemImage: "chevron.left") { gallery.openAlbum = nil }
                    .labelStyle(.iconOnly).quietButton().keyboardShortcut("[").help("Back to all albums").padding(.leading, 20)
            }
            PageHeader(title: gallery.album?.folder.name ?? "Gallery", subtitle: summary) {
                Picker("Arrange by", selection: $gallery.arrangement) { ForEach(Gallery.Arrangement.allCases, id: \.self) { Text($0.rawValue) } }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                Picker("Show", selection: $gallery.kind) { ForEach(Gallery.Kind.allCases, id: \.self) { Text($0.rawValue) } }
                    .labelsHidden().fixedSize().tint(Color?.none)
                HStack(spacing: 6) {
                    Image(systemName: "square.grid.3x3").font(.caption).accessibilityHidden(true)
                    Slider(value: $size, in: 90...240) { Text("Photo size") }.labelsHidden().controlSize(.small).frame(width: 100)
                    Image(systemName: "square").accessibilityHidden(true)
                }
                .foregroundStyle(.secondary).help("Photo size")
            }
        }
    }

    private var summary: String {
        if gallery.isEmpty { return "" }
        if gallery.isChoosingAlbum { return gallery.albums.count == 1 ? "1 album" : "\(gallery.albums.count) albums" }
        let count = gallery.count
        if gallery.hasMore { return "\(count.formatted()) items so far" }
        return count == 1 ? "1 item" : "\(count.formatted()) items"
    }

    private var selectionBar: some View {
        let selected = gallery.selected
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text("\(selected.count.formatted()) selected").fontWeight(.semibold).contentTransition(.numericText())
                Text(selected.reduce(0) { $0 + $1.size }, format: .byteCount(style: .file)).font(.caption).foregroundStyle(.secondary)
            }
            .monospacedDigit()
            Spacer()
            if model.isDeleting { ProgressView().controlSize(.small) }
            Button("Delete…", systemImage: "trash") { model.deleting = selected }
                .quietButton().disabled(model.isDeleting).help("Delete from the phone")
            Button("Clear") { gallery.selection = [] }.quietButton()
                .keyboardShortcut(model.viewer == nil ? .cancelAction : nil).help("Clear the selection (Esc)")
            Text("Copy to").foregroundStyle(.secondary)
            DestinationMenu(model: model)
            Button("Copy to Mac", systemImage: "arrow.down") { model.copy(selected, to: model.mac); gallery.selection = [] }
                .buttonStyle(.glassProminent)
        }
        .padding(14)
        .glassEffect(in: .rect(cornerRadius: 22))
        .frame(maxWidth: 640)
        .padding(12)
    }

    // MARK: Albums

    private var albumGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: max(150, size)), spacing: 18)], spacing: 18) {
                ForEach(gallery.albums) { album in
                    Button { gallery.openAlbum = album.id } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            PhotoTile(model: model, entry: album.entries[0])
                            Text(album.folder.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            Text(size(of: album)).font(.caption).foregroundStyle(.secondary)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help(album.id.split(separator: "/").dropFirst().joined(separator: "/"))
                    .contextMenu { Button("Copy Whole Folder to Mac") { model.copy([album.folder], to: model.mac) } }
                    .accessibilityElement()
                    .accessibilityLabel("\(album.folder.name), \(size(of: album)) items")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { gallery.openAlbum = album.id }
                }
            }
            .padding(16)
        }
    }

    /// Files that haven't been read yet may not all be of the chosen kind.
    private func size(of album: Gallery.Album) -> String {
        if gallery.kind == .all { return (album.entries.count + album.unread).formatted() }
        return album.entries.count.formatted() + (album.unread > 0 ? "+" : "")
    }

    // MARK: Photos

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: size), spacing: 8)], alignment: .leading, spacing: 8, pinnedViews: .sectionHeaders) {
                ForEach(gallery.periods) { period in
                    Section {
                        ForEach(period.entries) { cell($0) }
                    } header: {
                        Text(title(period)).font(.headline).padding(.horizontal, 12).padding(.vertical, 6).glassEffect(in: .capsule)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6).accessibilityAddTraits(.isHeader)
                    }
                }
            }
            .padding([.horizontal, .bottom], 16).padding(.top, 8)
            if gallery.hasMore { LazyVStack { more } }
        }
        .focusable()
        .focused($hasKeyboard)
        .focusEffectDisabled()
        .onAppear { hasKeyboard = true }
        .onKeyPress(.space) {
            if model.viewer != nil { model.viewer = nil } else if let entry = gallery.selected.first { open(entry) } else { return .ignored }
            return .handled
        }
        .onDeleteCommand { if !model.isDeleting { model.deleting = model.viewer.map { [$0.entry] } ?? gallery.selected } }
        .onKeyPress(keys: ["a"]) { press in
            guard press.modifiers == .command else { return .ignored }
            gallery.selection = Set(gallery.visible.map(\.id))
            return .handled
        }
    }

    /// Reads on when it scrolls into view.
    @ViewBuilder private var more: some View {
        if let error = gallery.error {
            VStack { Text(error).foregroundStyle(.secondary); Button("Try Again") { gallery.loadMore() } }.padding(.bottom, 20)
        } else {
            ProgressView("Loading more…").controlSize(.small).opacity(gallery.isEmpty ? 0 : 1).padding(.bottom, 20)
                .task(id: [gallery.count, gallery.isLoadingMore ? 1 : 0]) { gallery.loadMore() }
        }
    }

    private func title(_ period: Gallery.Period) -> String {
        if period.entries[0].modified == nil { return "No date" }
        if gallery.arrangement == .months { return period.id.formatted(.dateTime.month(.wide).year()) }
        if Calendar.current.isDateInToday(period.id) { return "Today" }
        if Calendar.current.isDateInYesterday(period.id) { return "Yesterday" }
        return period.id.formatted(date: .complete, time: .omitted)
    }

    private func cell(_ entry: FileEntry) -> some View {
        let isSelected = gallery.selection.contains(entry.id)
        return PhotoTile(model: model, entry: entry, isSelected: isSelected) { select(entry) }
            .onTapGesture(coordinateSpace: .global) { click(entry, at: $0) }
            .contextMenu {
                Button("Open") { open(entry) }
                Button(isSelected ? "Deselect" : "Select") { select(entry) }
                Button("Copy to Mac") { model.copy(isSelected ? gallery.selected : [entry], to: model.mac) }
                Divider()
                Button("Delete…", role: .destructive) { model.deleting = isSelected ? gallery.selected : [entry] }.disabled(model.isDeleting)
            }
            .help(entry.name)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { click(entry) }
            .accessibilityAction(named: isSelected ? "Deselect" : "Select") { select(entry) }
            .accessibilityAction(named: "Open") { open(entry) }
    }

    private func open(_ entry: FileEntry, from origin: CGPoint? = nil) {
        model.viewer = .init(entry: entry, list: gallery.visible, origin: origin)
    }

    /// Opens the photo, or selects it once others are selected.
    private func click(_ entry: FileEntry, at origin: CGPoint? = nil) {
        if gallery.selection.isEmpty, NSEvent.modifierFlags.isDisjoint(with: [.command, .shift]) { open(entry, from: origin) } else { select(entry) }
    }

    /// Adds or removes one photo, and Shift adds everything since the last one.
    private func select(_ entry: FileEntry) {
        gallery.selection = gallery.selection.ticking(entry, after: lastTicked, in: gallery.visible, isRange: NSEvent.modifierFlags.contains(.shift))
        lastTicked = entry.id
        hasKeyboard = true
    }

    @ViewBuilder private var placeholder: some View {
        if let error = gallery.error, gallery.isEmpty {
            ContentUnavailableView("Can't show the gallery", systemImage: "exclamationmark.triangle", description: Text(error))
        } else if gallery.isEmpty {
            if gallery.isLoading || gallery.hasMore { ProgressView("Looking for photos…") } else { ContentUnavailableView("Nothing to show", systemImage: "photo.on.rectangle.angled") }
        }
    }
}

/// A square photo that fills the space it is given.
struct PhotoTile: View {
    let model: AppModel
    let entry: FileEntry
    var isSelected = false
    /// Shows a round tick for selecting the photo.
    var select: (() -> Void)?
    @State private var image: NSImage?
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isVideo = Gallery.isVideo(entry)
        Rectangle().fill(.quaternary).aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image { Image(nsImage: image).resizable().scaledToFill().transition(.opacity) } else {
                    Image(systemName: isVideo ? "film" : "photo").font(.title).foregroundStyle(.secondary)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if isVideo { Image(systemName: "play.fill").foregroundStyle(.white).shadow(radius: 3).padding(10) }
            }
            .clipShape(.rect(cornerRadius: 14))
            .overlay { if isSelected { RoundedRectangle(cornerRadius: 14).strokeBorder(.tint, lineWidth: 4) } }
            .overlay(alignment: .topTrailing) {
                if let select {
                    SelectionTick(isSelected: isSelected, isHovered: isHovered, action: select)
                }
            }
            .contentShape(.rect)
            .scaleEffect(isHovered && !reduceMotion ? 1.025 : 1)
            .onHover { isHovered = $0 }
            .animation(.snappy(duration: 0.18), value: isHovered)
            .animation(.snappy(duration: 0.18), value: isSelected)
            .animation(.easeOut(duration: 0.2), value: image == nil)
            .task(id: entry.id) { image = await model.thumbnail(entry) }
            .accessibilityElement()
            .accessibilityLabel("\(isVideo ? "Video" : "Photo"), \(entry.name)")
    }
}
