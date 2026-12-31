import SwiftUI
import UniformTypeIdentifiers

struct PaneView: View {
    let model: AppModel
    @Bindable var pane: Pane
    @State private var isTargeted = false
    @State private var renaming: FileEntry?
    @State private var deleting: [FileEntry] = []
    @State private var isNaming = false
    @State private var name = ""
    /// Where a Shift-click starts from.
    @State private var lastTicked: FileEntry.ID?
    @FocusState private var hasKeyboard: Bool
    @AppStorage(AppModel.hidesMacFolder) private var hidesMac = false

    /// Marks a drag that started in this app. The files themselves are in `model.dragged`.
    private static let marker = UTType(exportedAs: "app.glassmtp.files")


    var body: some View {
        VStack(spacing: 0) {
            header
            Group {
                if pane.showsGrid { grid } else { table }
            }
            .contextMenu(forSelectionType: FileEntry.ID.self) { ids in menu(for: pane.visible.filter { ids.contains($0.id) }) } primaryAction: { ids in
                if let entry = pane.visible.first(where: { ids.contains($0.id) }) { open(entry) }
            }
            .overlay { placeholder }
            .safeAreaInset(edge: .bottom) {
                if !pane.selection.isEmpty { selectionBar.transition(.move(edge: .bottom).combined(with: .opacity)) }
            }
            .animation(.smooth(duration: 0.25), value: pane.selection.isEmpty)
        }
        .onKeyPress(.space) {
            guard let entry = pane.selected.first, !entry.isFolder else { return .ignored }
            model.showPreview(entry)
            return .handled
        }
        .onDeleteCommand { deleting = pane.selected }
        .onDrop(of: [Self.marker, .fileURL], isTargeted: $isTargeted, perform: drop)
        .overlay {
            if isTargeted {
                RoundedRectangle(cornerRadius: 18).fill(.tint.opacity(0.12)).strokeBorder(.tint, lineWidth: 3)
                    .overlay {
                        Label("Copy to \(pane.crumbs.last?.name ?? "")", systemImage: "arrow.down.circle.fill").font(.title3.bold())
                            .padding(16).glassEffect(in: .capsule)
                    }
                    .allowsHitTesting(false).transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.2), value: isTargeted)
        .alert("Rename", isPresented: Binding { renaming != nil } set: { if !$0 { renaming = nil } }) {
            TextField("Name", text: $name)
            Button("Rename") { [renaming, name] in
                if let renaming, !name.isEmpty, name != renaming.name { model.change(pane) { try await model.files.rename(renaming, to: name) } }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("New Folder", isPresented: $isNaming) {
            TextField("Name", text: $name)
            Button("Create") { [name] in
                if let location = pane.location, !name.isEmpty { model.change(pane) { _ = try await model.files.makeFolder(name, in: location) } }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert(deleteTitle, isPresented: Binding { !deleting.isEmpty } set: { if !$0 { deleting = [] } }) {
            Button(pane.isPhone ? "Delete" : "Move to Trash", role: .destructive) { [deleting] in
                model.change(pane) { for entry in deleting { try await model.files.delete(entry) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(pane.isPhone ? "Phones have no Trash. This can't be undone." : "You can get it back from the Trash.")
        }
    }

    private var deleteTitle: String {
        let what = deleting.count == 1 ? "“\(deleting[0].name)”" : "\(deleting.count) items"
        return pane.isPhone ? "Delete \(what) from the phone?" : "Move \(what) to the Trash?"
    }

    // MARK: Header

    private var header: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button("Enclosing Folder", systemImage: "chevron.up") { pane.up() }
                    .labelStyle(.iconOnly).quietButton().disabled(pane.crumbs.count < 2)
                Menu {
                    Section("Go to") {
                        if pane.isPhone {
                            ForEach(PhonePlace.all, id: \.name) { place in
                                Button(place.name, systemImage: place.icon) { Task { await model.open(place) } }
                            }
                        } else {
                            ForEach(DestinationMenu.places, id: \.name) { place in
                                Button(place.name, systemImage: place.icon) { pane.show(Pane.trail(place.url)) }
                            }
                        }
                    }
                    if pane.isPhone, let storages = model.info?.storages, storages.count > 1 {
                        Section("Storage") { ForEach(storages) { storage in Button(storage.name) { pane.show([model.crumb(storage)]) } } }
                    }
                    Section("Open folder") { ForEach(Array(pane.crumbs.enumerated()).reversed(), id: \.element) { index, crumb in
                        Button(crumb.name) { pane.show(Array(pane.crumbs.prefix(index + 1))) }
                    } }
                } label: {
                    Label(pane.crumbs.last?.name ?? "", systemImage: pane.isPhone ? "smartphone" : "laptopcomputer").lineLimit(1)
                }
                .quietButton()
                .frame(maxWidth: 200)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search", text: $pane.search).textFieldStyle(.plain).onSubmit { pane.searchSubfolders() }
                        .help("Press Return to search subfolders too")
                    if !pane.search.isEmpty {
                        Button("Clear Search", systemImage: "xmark.circle.fill") { pane.search = "" }.labelStyle(.iconOnly).buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .frame(minWidth: 80, maxWidth: 200)
                .glassEffect(in: .capsule)
                Button(pane.showsGrid ? "Show as List" : "Show as Grid", systemImage: pane.showsGrid ? "list.bullet" : "square.grid.2x2") {
                    pane.showsGrid.toggle()
                }
                .labelStyle(.iconOnly).quietButton()
                Menu("More", systemImage: "ellipsis") {
                    Button("New Folder…", systemImage: "folder.badge.plus") { name = ""; isNaming = true }
                    Toggle("Show Hidden Files", isOn: $pane.showsHidden)
                }
                .labelStyle(.iconOnly).menuIndicator(.hidden).quietButton().fixedSize()
            }
        }
        .padding(10)
    }

    @ViewBuilder private var placeholder: some View {
        if let error = pane.error {
            ContentUnavailableView("Can't show this folder", systemImage: "exclamationmark.triangle", description: Text(error))
        } else if pane.isLoading, pane.visible.isEmpty {
            ProgressView()
        } else if pane.visible.isEmpty {
            if pane.search.isEmpty { ContentUnavailableView("Empty folder", systemImage: "folder") } else {
                ContentUnavailableView {
                    Label("No matches", systemImage: "magnifyingglass")
                } actions: {
                    if pane.results == nil { Button("Search Subfolders") { pane.searchSubfolders() }.quietButton() }
                }
            }
        }
    }

    // MARK: Files

    private var table: some View {
        Table(of: FileEntry.self, selection: $pane.selection, sortOrder: $pane.sort) {
            TableColumn("Name", value: \.name, comparator: .localizedStandard) { entry in
                HStack(spacing: 8) {
                    Thumbnail(model: model, entry: entry, size: 20)
                    Text(entry.name).lineLimit(1).truncationMode(.middle)
                }
            }
            .width(min: 140, ideal: 240)
            TableColumn("Size", value: \.size) { entry in
                Text(entry.isFolder ? "—" : entry.size.formatted(.byteCount(style: .file))).foregroundStyle(.secondary).monospacedDigit()
            }
            .width(min: 60, ideal: 76)
            TableColumn("Modified", value: \.sortDate) { entry in
                Text(entry.modified?.formatted(date: .abbreviated, time: .shortened) ?? "—").foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 140)
        } rows: {
            ForEach(pane.visible) { entry in TableRow(entry).itemProvider { drag(entry) } }
        }
        .scrollContentBackground(.hidden)
        .alternatingRowBackgrounds(.disabled)
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), spacing: 10)], spacing: 10) {
                ForEach(pane.visible) { entry in
                    let isSelected = pane.selection.contains(entry.id)
                    FileTile(model: model, entry: entry, isSelected: isSelected, drag: { drag(entry) }) { select(entry) }
                        .onTapGesture { click(entry) }
                        .contextMenu { menu(for: isSelected ? pane.selected : [entry]) }
                        .help(entry.name)
                        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                        .accessibilityAction { click(entry) }
                        .accessibilityAction(named: isSelected ? "Deselect" : "Select") { select(entry) }
                        .accessibilityAction(named: "Open") { open(entry) }
                }
            }
            .padding(12)
        }
        .focusable()
        .focused($hasKeyboard)
        .focusEffectDisabled()
        .onKeyPress(keys: ["a"]) { press in
            guard press.modifiers == .command else { return .ignored }
            pane.selection = Set(pane.visible.map(\.id))
            return .handled
        }
    }

    private var selectionBar: some View {
        let selected = pane.selected
        return HStack(spacing: 10) {
            Text("\(selected.count.formatted()) selected").fontWeight(.semibold).monospacedDigit().contentTransition(.numericText())
            Spacer(minLength: 0)
            Button(pane.isPhone ? "Delete…" : "Move to Trash…", systemImage: "trash") { deleting = selected }
                .labelStyle(.iconOnly).quietButton().help(pane.isPhone ? "Delete from the phone" : "Move to the Trash")
            Button("Clear") { pane.selection = [] }.quietButton().keyboardShortcut(.cancelAction).help("Clear the selection (Esc)")
            if hidesMac { DestinationMenu(model: model) }
            Button(pane.isPhone ? "Copy to Mac" : "Copy to Phone", systemImage: pane.isPhone ? "arrow.left" : "arrow.right") {
                model.copy(selected, to: model.other(pane))
                pane.selection = []
            }
            .buttonStyle(.glassProminent).disabled(model.other(pane).location == nil || !pane.isPhone && model.info == nil)
        }
        .lineLimit(1)
        .padding(12)
        .glassEffect(in: .rect(cornerRadius: 20))
        .frame(maxWidth: 640)
        .padding(10)
    }

    /// Opens the file, or selects it once others are selected.
    private func click(_ entry: FileEntry) {
        if pane.selection.isEmpty, NSEvent.modifierFlags.isDisjoint(with: [.command, .shift]) { open(entry) } else { select(entry) }
    }

    /// Adds or removes one file, and Shift adds everything since the last one.
    private func select(_ entry: FileEntry) {
        pane.selection = pane.selection.ticking(entry, after: lastTicked, in: pane.visible, isRange: NSEvent.modifierFlags.contains(.shift))
        (lastTicked, hasKeyboard) = (entry.id, true)
    }

    private func open(_ entry: FileEntry) {
        if entry.isFolder { pane.open(entry) } else { model.showPreview(entry) }
    }

    @ViewBuilder private func menu(for entries: [FileEntry]) -> some View {
        if !entries.isEmpty {
            Button(pane.isPhone ? "Copy to Mac" : "Copy to Phone") { model.copy(entries, to: model.other(pane)) }
                .disabled(model.other(pane).location == nil)
            if entries.count == 1 {
                Button(entries[0].isFolder ? "Open" : "Quick Look") { open(entries[0]) }
                if case .mac(let url) = entries[0].source {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
                Button("Rename…") { name = entries[0].name; renaming = entries[0] }
            }
            Divider()
            Button(pane.isPhone ? "Delete…" : "Move to Trash…", role: .destructive) { deleting = entries }
        }
    }

    // MARK: Drag and drop

    private func drag(_ entry: FileEntry) -> NSItemProvider {
        model.dragged = pane.selection.contains(entry.id) ? pane.selected : [entry]
        // Mac files also carry their address, so they can be dropped on other apps.
        var provider = NSItemProvider()
        if case .mac(let url) = entry.source { provider = NSItemProvider(object: url as NSURL) }
        provider.registerDataRepresentation(forTypeIdentifier: Self.marker.identifier, visibility: .ownProcess) { done in
            done(Data(), nil)
            return nil
        }
        return provider
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        if providers.contains(where: { $0.hasItemConformingToTypeIdentifier(Self.marker.identifier) }) {
            guard model.dragged.first.map({ $0.location.isPhone != pane.isPhone }) == true else { return false }
            model.copy(model.dragged, to: pane)
            return true
        }
        guard pane.isPhone else { return false }
        Task {
            var entries: [FileEntry] = []
            for provider in providers {
                let url: URL? = await withCheckedContinuation { continuation in
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
                }
                if let url, let entry = FileEntry(url) { entries.append(entry) }
            }
            model.copy(entries, to: pane)
        }
        return true
    }
}

/// A file or folder in the grid.
private struct FileTile: View {
    let model: AppModel
    let entry: FileEntry
    let isSelected: Bool
    let drag: () -> NSItemProvider
    let select: () -> Void
    @State private var isHovered = false

    var body: some View {
        VStack(spacing: 6) {
            Thumbnail(model: model, entry: entry, size: 96)
            Text(entry.name).font(.callout).lineLimit(2, reservesSpace: true).truncationMode(.middle).multilineTextAlignment(.center)
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(isSelected ? AnyShapeStyle(.tint.opacity(0.25)) : AnyShapeStyle(.primary.opacity(isHovered ? 0.07 : 0)), in: .rect(cornerRadius: 14))
        .contentShape(.rect)
        .onDrag(drag)
        // Outside the part that drags, so that a shaky click still ticks.
        .overlay(alignment: .topTrailing) { SelectionTick(isSelected: isSelected, isHovered: isHovered, isOnPhoto: false, action: select) }
        .onHover { isHovered = $0 }
        .animation(.snappy(duration: 0.18), value: isHovered)
        .accessibilityElement()
        .accessibilityLabel("\(entry.isFolder ? "Folder" : "File"), \(entry.name)")
    }
}

struct Thumbnail: View {
    let model: AppModel
    let entry: FileEntry
    let size: CGFloat
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().scaledToFill() } else {
                Image(systemName: icon).font(.system(size: size * 0.7)).foregroundStyle(entry.isFolder ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: size * 0.16))
        .accessibilityHidden(true)
        .task(id: entry.id) { image = await model.thumbnail(entry) }
    }

    private var icon: String {
        if entry.isFolder { return "folder.fill" }
        guard let type = UTType(filenameExtension: (entry.name as NSString).pathExtension) else { return "doc" }
        let icons: [(UTType, String)] = [(.image, "photo"), (.audio, "music.note"), (.audiovisualContent, "film"), (.archive, "doc.zipper"), (.text, "doc.text")]
        return icons.first { type.conforms(to: $0.0) }?.1 ?? "doc"
    }
}
