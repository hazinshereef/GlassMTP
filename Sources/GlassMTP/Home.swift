import SwiftUI

struct HomeView: View {
    let model: AppModel
    @AppStorage(AppModel.showsHomePhotos) private var showsPhotos = true
    @AppStorage(AppModel.showsHomeFolders) private var showsFolders = true
    @AppStorage(AppModel.showsHomeScreen) private var showsScreen = true
    @State private var isTargeted = false
    private var companion: Companion { model.companion }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                hero
                actions
                if model.queue.isPlanning || !model.queue.transfers.isEmpty { TransferSummary(model: model).card() }
                if model.info != nil, showsFolders { folders }
                if model.info != nil, showsPhotos { photos }
                if companion.isLinked { news } else { linkCard }
                Button("Choose What Home Shows…") { model.page = .settings }.buttonStyle(.plain).font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: 1040)
            .padding(20)
            .frame(maxWidth: .infinity)
            .animation(.smooth, value: model.info?.connection)
            .animation(.smooth, value: model.queue.transfers.isEmpty)
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard model.info != nil, !files.isEmpty else { return false }
            model.send(files)
            return true
        } isTargeted: { isTargeted = $0 }
        .overlay {
            if isTargeted {
                RoundedRectangle(cornerRadius: 18).fill(.tint.opacity(0.12)).strokeBorder(.tint, lineWidth: 3)
                    .overlay {
                        Label(model.info == nil ? "Connect your phone first" : "Copy to Download on \(model.phoneName ?? "your phone")", systemImage: "arrow.down.circle.fill")
                            .font(.title3.bold()).padding(16).glassEffect(in: .capsule)
                    }
                    .padding(8).allowsHitTesting(false).transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.2), value: isTargeted)
    }

    // MARK: Phone

    @ViewBuilder private var hero: some View {
        if let info = model.info {
            HStack(spacing: 22) {
                if let battery = model.details?.battery { BatteryRing(level: battery) } else {
                    Image(systemName: "smartphone").font(.system(size: 48)).foregroundStyle(.tint).frame(width: 92, height: 92).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.phoneName ?? "").font(.largeTitle.bold()).lineLimit(1).accessibilityAddTraits(.isHeader)
                        PhoneStatus(model: model)
                    }
                    ForEach(info.storages) { storage in
                        Button { model.phone.show([model.crumb(storage)]); model.page = .files } label: { StorageGauge(storage: storage) }
                            .buttonStyle(.plain).help("Open \(storage.name)")
                    }
                }
            }
            .card(padding: 20)
        } else {
            ConnectView(model: model).frame(maxWidth: .infinity, minHeight: 230).card(padding: 8)
        }
    }

    private var actions: some View {
        let isBusy = model.queue.isRunning || model.queue.isPlanning, folder = model.mac.crumbs.last?.name ?? "Mac"
        return HStack(spacing: 12) {
            action("Send Files", "square.and.arrow.up", "To Download on the phone", isOn: model.info != nil, send)
            action("Get New Photos", "photo.badge.arrow.down", model.isLookingForPhotos ? "Looking…" : model.photosNote ?? "To \(folder) on this Mac",
                   isOn: model.info != nil && !isBusy && !model.isLookingForPhotos) { model.getNewPhotos() }
            action("New Message", "square.and.pencil", "Text from this Mac", isOn: companion.isConnected && companion.allowed.messages) {
                companion.compose(to: "")
                model.page = .messages
            }
            action("Browse Files", "folder", "Mac and phone", isOn: true) { model.page = .files }
            if showsScreen { action("Phone Screen", "smartphone", "Use it from this Mac", isOn: true) { model.page = .screen } }
        }
    }

    private func action(_ title: String, _ icon: String, _ detail: String, isOn: Bool, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.title2).foregroundStyle(isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary)).frame(height: 26)
                Text(title).fontWeight(.medium)
                Text(detail).font(.caption).foregroundStyle(.secondary).contentTransition(.opacity)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14).padding(.horizontal, 8)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(isOn), in: .rect(cornerRadius: 18))
        .disabled(!isOn)
    }

    private func send() {
        let panel = NSOpenPanel()
        (panel.canChooseDirectories, panel.allowsMultipleSelection, panel.prompt) = (true, true, "Send")
        panel.message = "Choose files to copy to the Download folder on your phone"
        if panel.runModal() == .OK { model.send(panel.urls) }
    }

    // MARK: Folders

    private var folders: some View {
        section("Folders on the phone", more: "All Files", .files) {
            HStack(spacing: 10) {
                ForEach(PhonePlace.shortcuts, id: \.name) { place in
                    Button { Task { if await model.open(place) { model.page = .files } } } label: {
                        Label(place.name, systemImage: place.icon).lineLimit(1).frame(maxWidth: .infinity)
                    }
                    .quietButton().controlSize(.large)
                }
            }
        }
    }

    // MARK: Photos

    private var photos: some View {
        section("Recent photos", more: "See All", .gallery) {
            if model.gallery.recent.isEmpty {
                Group {
                    if let error = model.gallery.error { Text(error) } else if model.gallery.isLoading {
                        ProgressView("Looking for photos…")
                    } else { Text("No photos found") }
                }
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 124)
            } else {
                let recent = Array(model.gallery.recent.prefix(24))
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 10) {
                        ForEach(recent) { entry in
                            PhotoTile(model: model, entry: entry).frame(width: 124, height: 124)
                                .onTapGesture(coordinateSpace: .global) { model.viewer = .init(entry: entry, list: recent, origin: $0) }
                                .accessibilityAddTraits(.isButton)
                                .accessibilityAction { model.viewer = .init(entry: entry, list: recent) }
                        }
                    }
                }
                .scrollIndicators(.never)
                .frame(height: 124)
                .clipShape(.rect(cornerRadius: 14))
            }
        }
    }

    // MARK: Messages and notifications

    private var news: some View {
        HStack(alignment: .top, spacing: 14) {
            section("Unread messages", more: "All Messages", .messages) {
                if !companion.isConnected || !companion.allowed.messages { empty(companion.isConnected ? "Messages are off on the phone" : "Looking for your phone…") }
                else if companion.unread.isEmpty { empty("You're all caught up") } else {
                    ForEach(companion.unread.prefix(3)) { conversation in
                        Button { companion.thread = conversation.id; model.page = .messages } label: {
                            line(conversation.name.isEmpty ? "Unknown" : conversation.name, conversation.text, conversation.time)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            section("Latest notifications", more: "All Notifications", .notifications) {
                if !companion.isConnected || !companion.allowed.notifications { empty(companion.isConnected ? "Notifications are off on the phone" : "Looking for your phone…") }
                else if companion.notifications.isEmpty { empty("No notifications") } else {
                    ForEach(companion.notifications.prefix(3)) { notification in
                        Button { model.open(notification.id) } label: {
                            line(notification.app, notification.title.isEmpty ? notification.text : "\(notification.title): \(notification.text)", notification.time)
                        }
                        .buttonStyle(.plain).help("Open it in the phone's screen")
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func line(_ title: String, _ text: String, _ time: Double) -> some View {
        HStack(spacing: 10) {
            Avatar(name: title)
            VStack(alignment: .leading, spacing: 1) {
                HStack {
                    Text(title).fontWeight(.medium)
                    Spacer()
                    Text(Date(phone: time), format: .relative(presentation: .named, unitsStyle: .abbreviated)).font(.caption).foregroundStyle(.secondary)
                }
                Text(text).font(.callout).foregroundStyle(.secondary)
            }
            .lineLimit(1)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    private func empty(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 60)
    }

    private var linkCard: some View {
        HStack(spacing: 14) {
            Image(systemName: "wifi").font(.title).foregroundStyle(.tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Link your phone over Wi-Fi").font(.headline)
                Text("See messages, notifications and contacts here, and copy files without a cable.").foregroundStyle(.secondary)
            }
            Spacer()
            Button("Link Phone…") { companion.showsLinking = true }.buttonStyle(.glassProminent)
        }
        .card()
    }

    private func section(_ title: String, more: String, _ page: AppModel.Page, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(more) { model.page = page }.quietButton().controlSize(.small)
            }
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .card()
    }
}

/// Asked once: photos from before this day are left alone.
struct NewPhotosStart: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var start = Calendar.current.startOfDay(for: .now)

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Which photos are new?").font(.title2.bold())
            Text("GlassMTP copies photos and videos taken from this day on. After that, it remembers what it has copied and only gets the rest.")
                .fixedSize(horizontal: false, vertical: true)
            DatePicker("Start from", selection: $start, in: ...Date.now, displayedComponents: .date)
            HStack { Text("Copy to"); DestinationMenu(model: model) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Get Photos") { dismiss(); model.getNewPhotos(since: Calendar.current.startOfDay(for: start)) }
                    .buttonStyle(.glassProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 420)
    }
}
