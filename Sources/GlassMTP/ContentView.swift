import QuickLook
import SwiftUI

struct RootView: View {
    @Bindable var devices: Devices
    let updater: Updater
    @AppStorage(Theme.key) private var theme = Theme.automatic
    @AppStorage(Glow.key) private var glow = Glow.soft
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ContentView(devices: devices, model: devices.current, companion: devices.current.companion, updater: updater)
            .background { ForEach(devices.all) { DeviceWork(devices: devices, model: $0) } }
            .task { await devices.watch() }
            .task { await updater.watch() }
            .onChange(of: theme, initial: true) { theme.apply() }
            .sheet(item: $devices.adding) { device in LinkView(model: device) { devices.added(device) } }
            .confirmationDialog("Is the phone on the cable one you already linked?", isPresented: Binding { devices.question != nil } set: { _ in }) {
                ForEach(devices.question?.candidates ?? []) { phone in
                    Button("Yes, It's \(phone.title)") { Task { await devices.answer(phone) } }
                }
                Button("No, It's Another Phone") { Task { await devices.answer(nil) } }
                Button("Ask Me Later", role: .cancel) { devices.askLater() }
            } message: { Text("“\(devices.question?.plugged.title ?? "")” is plugged in. GlassMTP asks once for each phone, so that it never mixes two up.") }
            .tint(glow.tint(isDark: scheme == .dark))
    }
}

/// Keeps one phone connected, whether or not it is on screen.
private struct DeviceWork: View {
    let devices: Devices
    let model: AppModel

    var body: some View {
        Color.clear
            .task { await model.watch() }
            .task { await model.companion.run() }
            .task(id: model.info?.connection) { await model.followDetails() }
            .onChange(of: model.details) { devices.remember(model) }
            .onChange(of: model.companion.isLinked) { devices.linkChanged(model) }
            .onChange(of: model.companion.problem) {
                guard let problem = model.companion.problem else { return }
                (model.message, model.companion.problem) = (problem, nil)
            }
    }
}

struct ContentView: View {
    let devices: Devices
    @Bindable var model: AppModel
    @Bindable var companion: Companion
    let updater: Updater
    @State private var area = CGRect.zero
    @AppStorage(AppModel.usesCableOnly) private var cableOnly = false
    @AppStorage(AppModel.hidesMacFolder) private var hidesMac = false
    @AppStorage(AppModel.showsHomePhotos) private var showsPhotos = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationSplitView {
            Sidebar(devices: devices, model: model, updater: updater).navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 300)
        } detail: {
            ZStack {
                page.id([AnyHashable(model.page), AnyHashable(model.id)]).transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 10)))
                    .accessibilityHidden(model.viewer != nil)
                if let viewer = model.viewer {
                    PhotoViewer(model: model, viewer: viewer)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.12, anchor: anchor(viewer.origin)).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // In full screen, macOS draws a gray strip behind the toolbar unless a scroll view reaches up to it.
            .background { ScrollView { Color.clear }.allowsHitTesting(false).accessibilityHidden(true) }
            .animation(.smooth(duration: 0.25), value: model.page)
            .animation(.smooth(duration: 0.25), value: model.id)
            .animation(.smooth(duration: 0.3), value: model.viewer == nil)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { area = $0 }
            .safeAreaInset(edge: .bottom) {
                // Home and Transfers show the progress themselves.
                if ![.home, .transfers].contains(model.page), model.queue.isPlanning || !model.queue.transfers.isEmpty {
                    TransferSummary(model: model).padding(16).glassEffect(in: .rect(cornerRadius: 22)).padding(12)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.smooth, value: model.queue.transfers.isEmpty)
        }
        .navigationTitle("GlassMTP")
        .navigationSubtitle(model.phoneName ?? "No phone connected")
        .toolbar {
            if [.files, .transfers].contains(model.page) {
                ToolbarItem(placement: .primaryAction) {
                    Toggle("USB Cable Only", systemImage: "cable.connector", isOn: $cableOnly)
                        .labelStyle(.titleAndIcon)
                        .help("Copy files over the faster USB cable only, never over Wi-Fi")
                }
                ToolbarSpacer(.fixed)
            }
            if model.page == .files {
                ToolbarItem(placement: .primaryAction) {
                    Toggle("Mac Folder", systemImage: "laptopcomputer", isOn: Binding { !hidesMac } set: { hidesMac = !$0 })
                        .labelStyle(.titleAndIcon)
                        .help("Show the Mac folder beside the phone's files")
                }
                ToolbarSpacer(.fixed)
            }
            ToolbarItem {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.refresh(fresh: true) } }.help("Refresh")
            }
        }
        .containerBackground(for: .window) { Glows() }
        .quickLookPreview($model.preview)
        .overlay {
            if let name = model.loadingPreview {
                ProgressView("Loading \(name)…").padding(24).glassEffect(in: .rect(cornerRadius: 20))
            }
        }
        .alert(conflictTitle, isPresented: Binding { model.conflict != nil } set: { if !$0 { model.answer(nil) } }) {
            Button("Keep Both") { model.answer(.keepBoth) }
            Button("Skip") { model.answer(.skip) }
            Button("Replace", role: .destructive) { model.answer(.replace) }
            Button("Cancel", role: .cancel) { model.answer(nil) }
        } message: {
            Text((model.conflict?.entries.prefix(4).map(\.name) ?? []).joined(separator: "\n"))
        }
        .alert(model.deleting.count == 1 ? "Delete “\(model.deleting[0].name)” from the phone?" : "Delete \(model.deleting.count.formatted()) items from the phone?",
               isPresented: Binding { !model.deleting.isEmpty } set: { if !$0 { model.deleting = [] } }) {
            Button("Delete", role: .destructive) { [entries = model.deleting] in model.delete(entries) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This can't be undone. Copy anything you want to keep to your Mac first.") }
        .onChange(of: cableOnly) { if cableOnly { model.remindOfFiles() } }
        .onChange(of: model.info?.isWireless) { if model.info?.isWireless == false { model.remindsOfFiles = false } }
        .alert("Choose File transfer on your phone", isPresented: $model.remindsOfFiles) {
            Button("OK") {}
        } message: { Text("1. Plug in the USB cable and unlock the phone.\n2. Swipe down and tap the USB notification.\n3. Choose File transfer.\n\nYour files appear here once that's done.") }
        .alert("Something went wrong", isPresented: Binding { model.message != nil } set: { if !$0 { model.message = nil } }) {
            Button("OK") {}
        } message: { Text(model.message ?? "") }
        .task(id: photosNeeded) { if photosNeeded != nil, let info = model.info { await model.gallery.load(info) } }
        .sheet(isPresented: $companion.showsLinking) { LinkView(model: model) }
        .sheet(isPresented: $model.asksForStart) { NewPhotosStart(model: model) }
    }

    @ViewBuilder private var page: some View {
        switch model.page {
        case .home: HomeView(model: model)
        case .screen: ScreenPage(devices: devices, model: model)
        case .gallery: phoneArea { GalleryView(model: model, gallery: model.gallery) }
        case .files:
            HStack(spacing: 10) {
                if !hidesMac {
                    PaneView(model: model, pane: model.mac).panel()
                        .transition(reduceMotion ? .opacity : .move(edge: .leading).combined(with: .opacity))
                }
                phoneArea { PaneView(model: model, pane: model.phone) }.panel()
            }
            .padding(12)
            .animation(.smooth(duration: 0.25), value: hidesMac)
        case .messages: MessagesView(companion: model.companion)
        case .notifications: NotificationsView(model: model)
        case .contacts: ContactsView(model: model)
        case .transfers: TransfersView(model: model)
        case .settings: SettingsPage(devices: devices, companion: model.companion, updater: updater)
        }
    }

    /// Changes when the photos have to be looked up again. Nil while no page shows them.
    private var photosNeeded: [Int]? {
        guard let info = model.info, model.page == .gallery || model.page == .home && showsPhotos else { return nil }
        return [model.id.hashValue, info.connection, model.gallery.refreshes]
    }

    /// The place where a photo was clicked, for it to grow from.
    private func anchor(_ origin: CGPoint?) -> UnitPoint {
        guard let origin, area.width > 0, area.height > 0 else { return .center }
        return UnitPoint(x: (origin.x - area.minX) / area.width, y: (origin.y - area.minY) / area.height)
    }

    private func phoneArea(@ViewBuilder _ content: () -> some View) -> some View {
        Group {
            if model.info != nil { content() } else { ConnectView(model: model) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var conflictTitle: String {
        let count = model.conflict?.entries.count ?? 0
        return count == 1 ? "This file already exists there" : "\(count) files already exist there"
    }
}

struct ConnectView: View {
    let model: AppModel
    @AppStorage(AppModel.alwaysTakeOver) private var always = false
    @AppStorage(AppModel.usesCableOnly) private var cableOnly = false
    private var status: PhoneError { model.status }

    var body: some View {
        if model.isConnecting {
            ProgressView { Text("Connecting to your phone…\nThis can take about 20 seconds.").multilineTextAlignment(.center) }
        } else { problem }
    }

    @State private var isSwitching = false
    private var needsCable: Bool { cableOnly && status == .notFound }

    private var problem: some View {
        ContentUnavailableView {
            Label(needsCable ? "Plug in the USB cable" : status == .notFound ? "Connect your phone" : "Can't open the phone", systemImage: "cable.connector")
        } description: {
            Text(needsCable
                ? "“USB Cable Only” is on, so files don't use Wi-Fi. Plug in your phone, unlock it, then tap the USB notification and choose File transfer."
                : status == .notFound
                ? "Plug it in, unlock it, then tap the USB notification and choose File transfer." + (model.companion.isLinked ? " Or keep it on the same Wi-Fi with GlassMTP Link on." : "")
                : status == .disconnected
                ? "Trying to reconnect. If your files aren't back in half a minute, unplug the cable and plug it in again."
                : status.localizedDescription)
        } actions: {
            if status == .heldByMacOS {
                Button("Use Phone in GlassMTP") { Task { await model.connect(takingOver: true) } }.buttonStyle(.glassProminent)
                Toggle("Always do this", isOn: $always)
            }
            if status == .locked, Adb.find() != nil {
                Button("Turn On File Transfer") {
                    isSwitching = true
                    Task {
                        await model.turnOnFiles()
                        isSwitching = false
                    }
                }
                .buttonStyle(.glassProminent).disabled(isSwitching)
            }
            if needsCable, model.companion.isLinked { Button("Use Wi-Fi Instead") { cableOnly = false }.quietButton() }
        }
    }
}

struct StorageGauge: View {
    let storage: PhoneStorage

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(storage.name, systemImage: "internaldrive").lineLimit(1)
            ProgressView(value: Double(max(0, storage.capacity - storage.free)), total: Double(max(1, storage.capacity)))
            Text("\(storage.free.formatted(.byteCount(style: .file))) free of \(storage.capacity.formatted(.byteCount(style: .file)))")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}
