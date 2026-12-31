import AppKit
import Observation
import QuickLookThumbnailing
import UniformTypeIdentifiers

@MainActor @Observable final class Pane {
    struct Crumb: Hashable { var name: String, location: Location }

    let isPhone: Bool
    private let files: Files
    private(set) var crumbs: [Crumb] = []
    private(set) var entries: [FileEntry] = []
    private(set) var results: [FileEntry]?
    private(set) var isLoading = false
    private(set) var error: String?
    var selection: Set<FileEntry.ID> = []
    var search = "" { didSet { if search.isEmpty { endSearch() } } }
    var showsHidden = false
    /// Remembered for each side.
    var showsGrid: Bool { didSet { UserDefaults.standard.set(showsGrid, forKey: Self.gridKey(isPhone)) } }
    private static func gridKey(_ isPhone: Bool) -> String { isPhone ? "phoneGrid" : "macGrid" }
    var sort = [KeyPathComparator(\FileEntry.name, comparator: .localizedStandard)]
    @ObservationIgnored private var work: Task<Void, Never>?

    init(isPhone: Bool, files: Files) {
        (self.isPhone, self.files) = (isPhone, files)
        showsGrid = UserDefaults.standard.object(forKey: Self.gridKey(isPhone)) as? Bool ?? true
    }

    var location: Location? { crumbs.last?.location }

    var visible: [FileEntry] {
        let base = results ?? entries.filter { search.isEmpty || $0.name.localizedStandardContains(search) }
        let sorted = base.filter { showsHidden || !$0.isHidden }.sorted(using: sort)
        return sorted.filter(\.isFolder) + sorted.filter { !$0.isFolder }
    }

    var selected: [FileEntry] { visible.filter { selection.contains($0.id) } }

    func show(_ crumbs: [Crumb]) {
        self.crumbs = crumbs
        entries = []
        selection = []
        results = nil
        search = ""
        reload()
    }

    func open(_ folder: FileEntry) {
        // Search results live elsewhere, so the trail restarts at the folder for the phone and is rebuilt for the Mac.
        if case .mac(let url) = folder.source { show(Self.trail(url)) } else {
            show((results == nil ? crumbs : Array(crumbs.prefix(1))) + [Crumb(name: folder.name, location: folder.location)])
        }
    }

    static func trail(_ url: URL) -> [Crumb] {
        let home = URL.homeDirectory.standardizedFileURL
        var crumbs: [Crumb] = [], at = url.standardizedFileURL
        while at.path != "/", at != home {
            crumbs.insert(Crumb(name: at.lastPathComponent, location: .mac(at)), at: 0)
            at = at.deletingLastPathComponent().standardizedFileURL
        }
        let start = at.path == home.path ? home : URL(filePath: "/")
        return [Crumb(name: at.path == home.path ? "Home" : "Mac", location: .mac(start))] + crumbs
    }

    func up() { if crumbs.count > 1 { show(Array(crumbs.dropLast())) } }

    /// `fresh` asks the phone about every file again, in case something on the phone changed them.
    func reload(fresh: Bool = false) {
        guard let location else { return entries = [] }
        // An empty pane fills in as files arrive. A full one keeps its files until the new list is complete.
        let showsProgress = entries.isEmpty
        run {
            var loaded: [FileEntry] = []
            for try await batch in self.files.batches(location, fresh: fresh) {
                guard !Task.isCancelled else { return }
                loaded += batch
                if showsProgress { self.entries = loaded }
            }
            guard !Task.isCancelled else { return }
            self.entries = loaded
            self.selection.formIntersection(loaded.map(\.id))
        }
    }

    /// Looks through every folder below this one, showing matches as they are found.
    func searchSubfolders() {
        guard let location, !search.isEmpty else { return }
        let term = search
        results = []
        run {
            var folders = [location]
            while !folders.isEmpty {
                let found: [FileEntry]
                do { found = try await self.files.list(folders.removeFirst(), fresh: false) } catch PhoneError.disconnected {
                    throw PhoneError.disconnected
                } catch { continue } // a folder we may not read
                guard !Task.isCancelled else { return }
                self.results? += found.filter { $0.name.localizedStandardContains(term) }
                folders += found.filter { $0.isFolder && (self.showsHidden || !$0.isHidden) }.map(\.location)
            }
        }
    }

    private func endSearch() {
        guard results != nil else { return }
        results = nil
        reload()
    }

    private func run(_ body: @escaping @MainActor () async throws -> Void) {
        work?.cancel()
        isLoading = true
        error = nil
        work = Task {
            do { try await body() } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            if !Task.isCancelled { isLoading = false }
        }
    }
}

/// A well-known folder, and where the different phone brands keep it.
struct PhonePlace {
    let name: String, icon: String, paths: [[String]]

    /// Shown on Home.
    static let shortcuts = [
        PhonePlace(name: "Downloads", icon: "arrow.down.circle", paths: [["Download"]]),
        PhonePlace(name: "Camera", icon: "camera", paths: [["DCIM", "Camera"], ["DCIM"]]),
        PhonePlace(name: "Screenshots", icon: "camera.viewfinder", paths: [["DCIM", "Screenshots"], ["Pictures", "Screenshots"]]),
        PhonePlace(name: "Documents", icon: "doc", paths: [["Documents"]]),
        PhonePlace(name: "WhatsApp", icon: "phone.bubble", paths: [["Android", "media", "com.whatsapp", "WhatsApp", "Media"], ["WhatsApp", "Media"]]),
    ]
    static let all = shortcuts + [
        PhonePlace(name: "Pictures", icon: "photo", paths: [["Pictures"]]),
        PhonePlace(name: "Movies", icon: "film", paths: [["Movies"]]),
        PhonePlace(name: "Music", icon: "music.note", paths: [["Music"]]),
    ]
}

@MainActor @Observable final class AppModel: Identifiable {
    struct Conflict {
        let entries: [FileEntry]
        let answer: (ConflictChoice?) -> Void
    }

    enum Page: String, CaseIterable {
        case home = "Home", screen = "Screen", gallery = "Gallery", files = "Files", messages = "Messages"
        case notifications = "Notifications", contacts = "Contacts", transfers = "Transfers", settings = "Settings"

        var icon: String {
            switch self {
            case .home: "house"
            case .screen: "smartphone"
            case .gallery: "photo.on.rectangle.angled"
            case .files: "folder"
            case .messages: "message"
            case .notifications: "bell"
            case .contacts: "person.2"
            case .transfers: "arrow.left.arrow.right"
            case .settings: "gearshape"
            }
        }
    }

    /// A photo shown large, the ones the arrow keys go through, and where on screen it was opened.
    struct Viewer { var entry: FileEntry, list: [FileEntry], origin: CGPoint? = nil }

    var page = Page.home { didSet { viewer = nil } }
    var viewer: Viewer?
    let companion: Companion
    let cable: Cable
    let mirror: Mirror
    /// What a linked phone was called when it was last here.
    var knownName: String?
    let gallery: Gallery
    let files: Files
    let mac: Pane
    let phone: Pane
    let queue: TransferQueue
    private(set) var info: PhoneInfo? = nil
    private(set) var details: PhoneDetails?
    private(set) var status = PhoneError.notFound
    private(set) var isConnecting = false
    private(set) var loadingPreview: String? = nil
    var conflict: Conflict? = nil
    var message: String? = nil
    var preview: URL? = nil
    /// Photos the user is asked about before they are deleted from the phone.
    var deleting: [FileEntry] = []
    private(set) var isDeleting = false
    /// Asking from which date on photos are new, the first time.
    var asksForStart = false
    private(set) var isLookingForPhotos = false
    /// How the last look for new photos ended.
    private(set) var photosNote: String?
    @ObservationIgnored private let copied: CopiedPhotos
    @ObservationIgnored var dragged: [FileEntry] = []
    @ObservationIgnored private let thumbnails = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 200 << 20
        return cache
    }()
    @ObservationIgnored private let isPresent: () -> Bool
    /// GlassMTP was given the phone since it was opened, so it may take it back from macOS after an interruption.
    @ObservationIgnored var hadPhone = false
    /// The phone folder that was open when the connection was lost.
    @ObservationIgnored private var place: [String] = []
    @ObservationIgnored private var previewFlag: CancelFlag? = nil
    @ObservationIgnored private let previews = AppModel.previews.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    static let previews = URL.temporaryDirectory.appending(path: "GlassMTP-previews", directoryHint: .isDirectory)

    /// Whether a cable was there at the last check. A phone that is plugged in moves from Wi-Fi to the faster cable.
    @ObservationIgnored private var hadCable = false
    /// Whether the user wants files to use the faster cable only, also while the phone is on Wi-Fi.
    @ObservationIgnored var cableOnly = { UserDefaults.standard.bool(forKey: AppModel.usesCableOnly) }
    static let usesCableOnly = "usesCableOnly"
    static let hidesMacFolder = "hidesMacFolder"
    /// What the user can leave out of Home.
    static let showsHomePhotos = "showsHomePhotos", showsHomeFolders = "showsHomeFolders", showsHomeScreen = "showsHomeScreen"
    @ObservationIgnored private var lastWirelessCheck = ContinuousClock.now

    init(phone: Phone? = nil, companion: Companion = Companion(), cable: Cable = Cable(), mac: Pane? = nil, copied: CopiedPhotos = CopiedPhotos(), isPresent: (() -> Bool)? = nil) {
        self.companion = companion
        self.cable = cable
        self.copied = copied
        let phone = phone ?? Phone(open: { try USBTransport.open(cable.serial) }, takeOver: { try USBTransport.takeOver(cable.serial) }, wireless: { [finder = companion.finder] in
            do { return WiFiTransport(link: try finder.open(.files)) } catch is SecureLink.NotLinked { throw PhoneError.notFound }
        })
        files = Files(phone: phone)
        gallery = Gallery(files: files)
        let isPresent = isPresent ?? { cable.serial.map(USBTransport.serials().contains) ?? false }
        self.isPresent = isPresent
        mirror = Mirror(known: { cable.serial }, setWiFi: { companion.setWiFiDebugging($0) }) { isPresent() ? cable.serial : nil }
        self.mac = mac ?? Pane(isPhone: false, files: files)
        self.phone = Pane(isPhone: true, files: files)
        queue = TransferQueue(files: files)
        if mac == nil { self.mac.show(Pane.trail(.downloadsDirectory)) }
        queue.onFinish = { [weak self] in await self?.refresh() }
        queue.onCopied = { transfer in if !transfer.toPhone, Gallery.isMedia(transfer.entry) { copied.add(transfer.entry) } }
    }

    func open(_ notification: PhoneNotification.ID) {
        page = .screen
        mirror.open(notification)
    }

    /// Watches for the phone being plugged in or removed, for as long as the window is open.
    func watch() async {
        while !Task.isCancelled {
            await check()
            // Quick to notice the cable, because macOS's photo service keeps a phone busy for a while if it gets there first.
            let had = isPresent()
            for _ in 0..<8 where !Task.isCancelled && (info?.isWireless == false || isPresent() == had) { try? await Task.sleep(for: .milliseconds(250)) }
        }
    }

    /// Connects if needed, and notices when the phone has been unplugged or locked.
    func check() async {
        let hasCable = isPresent(), isBusy = isCopying
        let isPluggedIn = hasCable && !hadCable
        if !(isPluggedIn && isBusy) { hadCable = hasCable }
        if info?.isWireless == true, isPluggedIn || cableOnly(), !isBusy { await reconnect() }
        if !hasCable, info?.isWireless != true {
            await files.phone.disconnect()
            // Otherwise the hint to turn on Files on the phone would keep blinking.
            if !(status == .notAllowed && companion.isLinked) || cableOnly() { lost(.notFound) }
        }
        guard let info else {
            if hasCable { await connectByCable() }
            // Also when the cable doesn't work out, for example because the phone is locked.
            if self.info == nil, companion.isLinked, !cableOnly() { await connect(wireless: true) }
            return
        }
        // A copy finds out for itself.
        guard !isBusy else { return }
        // Every question wakes the phone, so ask rarely over Wi-Fi while the other connection watches over it too.
        // The phone hangs up after three minutes without a question.
        if info.isWireless {
            guard lastWirelessCheck.duration(to: .now) > .seconds(companion.isConnected ? 120 : 15) else { return }
            lastWirelessCheck = .now
        }
        do {
            let storages = try await files.phone.check(info.connection)
            if self.info?.connection == info.connection, storages.map(\.free) != info.storages.map(\.free) { self.info?.storages = storages }
        } catch PhoneError.response, PhoneError.stale {} catch { lost(error as? PhoneError ?? .disconnected) }
    }

    var isCopying: Bool { queue.isRunning || queue.isPlanning }
    /// Something is waiting for an answer from the user.
    var needsAnswer: Bool { conflict != nil || message != nil }
    /// Its name, also while it is away.
    var title: String { details?.name ?? knownName ?? info?.name ?? "Phone" }
    var phoneName: String? { info.map { details?.name ?? $0.name } }

    /// Keeps the phone's battery level and other details up to date while it is connected.
    func followDetails() async {
        details = nil
        while !Task.isCancelled, let connection = info?.connection {
            if let latest = try? await files.phone.details(connection), !Task.isCancelled { details = latest }
            try? await Task.sleep(for: .seconds(info?.isWireless == true ? 120 : 30))
        }
    }

    private func connectByCable() async {
        await connect()
        if status == .heldByMacOS, self.info == nil, hadPhone || UserDefaults.standard.bool(forKey: Self.alwaysTakeOver) {
            await connect(takingOver: true)
        }
    }

    /// Whether the phone is on Wi-Fi although a cable is there, for example after it was unlocked.
    var canUseCable: Bool { info?.isWireless == true && isPresent() }

    /// Switches a phone that only charges to File transfer, until the cable is pulled. Needs USB debugging.
    func turnOnFiles(_ adb: Adb? = Adb.find()) async {
        guard let adb, let serial = cable.serial, (try? await adb.devices())?.contains(where: { $0.id == serial && $0.state == .ready }) == true else {
            return message = "This needs USB debugging, and your phone hasn't allowed it for this Mac. On the phone, tap the USB notification and choose File transfer instead."
        }
        // The phone hangs up while it switches, so an error says nothing.
        _ = try? await adb.run(["-s", serial, "shell", "svc usb setFunctions mtp"], timeout: 8)
    }

    func useCable() async {
        guard !queue.isRunning, !queue.isPlanning else { return message = "Wait until the current copy has finished." }
        await reconnect()
        await connectByCable()
        remindOfFiles()
    }

    /// The phone has to be set to File transfer by hand, which is easily forgotten.
    var remindsOfFiles = false
    func remindOfFiles() { remindsOfFiles = info?.isWireless != false }

    var isPluggedIn: Bool { isPresent() }

    func copyPhoneApp() {
        guard let storage = info?.storages.first, let app = PhoneApp.file.flatMap(FileEntry.init) else { return }
        Task {
            do {
                page = .files
                phone.show(try await trail(["Download"], in: storage))
                copy([app], to: phone)
            } catch { await report(error) }
        }
    }

    /// Copies Mac files to the phone's Download folder.
    func send(_ urls: [URL]) {
        guard let storage = info?.storages.first else { return }
        Task {
            do { copy(urls.compactMap { FileEntry($0) }, to: try await trail(["Download"], in: storage).last!.location) } catch { await report(error) }
        }
    }

    private var startKey: String { "newPhotosSince " + (info?.name ?? "") }

    /// Copies photos and videos that aren't on this Mac yet to the open Mac folder. `start` is only needed the first time.
    func getNewPhotos(since start: Date? = nil) {
        guard let info, let target = mac.location, !isLookingForPhotos, !queue.isRunning, !queue.isPlanning else { return }
        if let start { UserDefaults.standard.set(start, forKey: startKey) }
        guard let start = UserDefaults.standard.object(forKey: startKey) as? Date else { return asksForStart = true }
        (isLookingForPhotos, photosNote) = (true, nil)
        Task {
            defer { isLookingForPhotos = false }
            do {
                let there = Set(try await files.list(target).map(CopiedPhotos.key))
                let new = try await gallery.everything(info).filter { $0.sortDate >= start && !copied.contains($0) && !there.contains(CopiedPhotos.key($0)) }
                photosNote = new.isEmpty ? "Nothing new" : new.count == 1 ? "1 new" : "\(new.count.formatted()) new"
                copy(new, to: target)
            } catch { await report(error) }
        }
    }

    private func lost(_ reason: PhoneError) {
        status = reason
        guard info != nil else { return }
        place = phone.crumbs.dropFirst().map(\.name)
        info = nil
        phone.show([])
        gallery.clear()
        (viewer, photosNote) = (nil, nil)
    }

    /// Whether to take the phone from macOS's photo import service without asking.
    nonisolated static let alwaysTakeOver = "alwaysTakeOver"

    func connect(takingOver: Bool = false, wireless: Bool = false) async {
        if takingOver { hadPhone = true }
        // The other states are quick to check again, and showing that every two seconds would flicker.
        isConnecting = takingOver || (!wireless && [.notFound, .disconnected].contains(status))
        defer { isConnecting = false }
        do {
            let info = try await files.phone.connect(takingOver: takingOver, wireless: wireless)
            self.info = info
            // Allowing Wi-Fi isn't allowing to take the cable from macOS.
            if wireless { lastWirelessCheck = .now } else { hadPhone = true }
            if let storage = info.storages.first { phone.show((try? await trail(place, in: storage)) ?? [crumb(storage)]) }
        } catch {
            // Not finding it on Wi-Fi either says nothing new about the cable.
            if !wireless || error as? PhoneError == .notAllowed { status = error as? PhoneError ?? .disconnected }
        }
    }

    /// Drops the connection so that `watch` makes a fresh one.
    func reconnect() async {
        await files.phone.disconnect()
        lost(.disconnected)
    }

    func crumb(_ storage: PhoneStorage) -> Pane.Crumb {
        .init(name: storage.name, location: .phone(connection: info?.connection ?? 0, storage: storage.id, folder: MTPSession.root))
    }

    /// Opens a well-known folder such as DCIM/Camera, stopping at the deepest part that exists.
    func openPhoneFolder(_ path: [String]) async {
        guard let storage = info?.storages.first else { return }
        do {
            let crumbs = try await trail(path, in: storage)
            if crumbs.count == 1 { message = "This phone has no \(path.last!) folder." } else { phone.show(crumbs) }
        } catch { await report(error) }
    }

    /// Opens the first of the place's folders that this phone has, and tells whether there was one.
    @discardableResult func open(_ place: PhonePlace) async -> Bool {
        guard let storage = info?.storages.first else { return false }
        do {
            for path in place.paths {
                let crumbs = try await trail(path, in: storage)
                if crumbs.count == path.count + 1 { phone.show(crumbs); return true }
            }
            message = "This phone has no \(place.name) folder."
        } catch { await report(error) }
        return false
    }

    private func trail(_ path: [String], in storage: PhoneStorage) async throws -> [Pane.Crumb] {
        var crumbs = [crumb(storage)]
        for name in path {
            guard let next = try await files.list(crumbs.last!.location, fresh: false)
                .first(where: { $0.isFolder && FileName.key($0.name) == FileName.key(name) }) else { break }
            crumbs.append(.init(name: next.name, location: next.location))
        }
        return crumbs
    }

    func refresh(fresh: Bool = false) async {
        mac.reload()
        guard let connection = info?.connection else { return }
        phone.reload(fresh: fresh)
        if fresh { gallery.refresh() }
        do { info?.storages = try await files.phone.storages(connection) } catch { await report(error) }
    }

    private func report(_ error: Error) async {
        if [.disconnected, .stale].contains(error as? PhoneError) { return await reconnect() }
        message = error.localizedDescription
    }

    // MARK: Actions

    func other(_ pane: Pane) -> Pane { pane.isPhone ? mac : phone }

    func copy(_ entries: [FileEntry], to pane: Pane) {
        if let location = pane.location { copy(entries, to: location) }
    }

    private func copy(_ entries: [FileEntry], to location: Location) {
        guard !entries.isEmpty, entries.allSatisfy({ $0.location.isPhone != location.isPhone }) else { return }
        if info?.isWireless == true, cableOnly() { return message = "“USB Cable Only” is on. Plug in the USB cable, then copy again." }
        Task {
            do {
                try await queue.add(entries, to: location) { conflicts in
                    await withCheckedContinuation { continuation in
                        self.conflict = Conflict(entries: conflicts) { continuation.resume(returning: $0) }
                    }
                }
            } catch { await report(error) }
        }
    }

    func answer(_ choice: ConflictChoice?) {
        conflict?.answer(choice)
        conflict = nil
    }

    func change(_ pane: Pane, _ body: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await body() } catch { await report(error) }
            pane.reload()
        }
    }

    /// Deletes photos from the phone, for good.
    func delete(_ entries: [FileEntry]) {
        guard !isDeleting else { return }
        isDeleting = true
        Task {
            var gone: Set<FileEntry.ID> = [], problem: Error?
            for entry in entries {
                do { try await files.delete(entry); gone.insert(entry.id) } catch { problem = error; break }
            }
            gallery.remove(gone)
            if let viewer, let index = viewer.list.firstIndex(where: { $0.id == viewer.entry.id }), gone.contains(viewer.entry.id) {
                let left = viewer.list.filter { !gone.contains($0.id) }
                self.viewer = left.isEmpty ? nil : .init(entry: left[min(index, left.count - 1)], list: left, origin: viewer.origin)
            }
            isDeleting = false
            if let problem {
                await report(problem)
                message = "\(gone.count) of \(entries.count) deleted. \(problem.localizedDescription)"
            }
            await refresh()
        }
    }

    func showPreview(_ entry: FileEntry) {
        switch entry.source {
        case .mac(let url): preview = url
        case .phone(let file, let connection):
            guard file.size < 500_000_000 else { return message = "“\(file.name)” is too large to preview. Copy it to your Mac to open it." }
            previewFlag?.cancel()
            let flag = CancelFlag()
            previewFlag = flag
            loadingPreview = file.name
            Task {
                do {
                    let url = try await fetch(file, connection, flag)
                    if previewFlag === flag { preview = url }
                } catch is CancellationError {} catch { await report(error) }
                if previewFlag === flag { loadingPreview = nil }
            }
        }
    }

    /// A temporary copy of a phone file on this Mac.
    private func fetch(_ file: PhoneFile, _ connection: Int, _ flag: CancelFlag) async throws -> URL {
        let folder = previews.appending(path: "\(connection)-\(file.handle)", directoryHint: .isDirectory)
        let target = folder.appending(path: FileName.safe(file.name, onPhone: false))
        if FileManager.default.fileExists(atPath: target.path) { return target }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let partial = folder.appending(path: UUID().uuidString)
        try await files.phone.download(connection, file, to: partial, flag: flag) { _ in }
        // Another request for the same file may have been faster.
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: partial) } else {
            try FileManager.default.moveItem(at: partial, to: target)
        }
        return target
    }

    /// The whole photo, sharp enough to fill the window. Nil if it can't be read as a picture.
    func photo(_ entry: FileEntry) async throws -> NSImage? {
        guard case .phone(let file, let connection) = entry.source else { return nil }
        let flag = CancelFlag()
        let url = try await withTaskCancellationHandler { try await fetch(file, connection, flag) } onCancel: { flag.cancel() }
        return await Self.decode(url).map { NSImage(cgImage: $0, size: .zero) }
    }

    @concurrent private static func decode(_ url: URL) async -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 3200,
        ] as CFDictionary)
    }

    func thumbnail(_ entry: FileEntry) async -> NSImage? {
        guard !entry.isFolder, let type = UTType(filenameExtension: (entry.name as NSString).pathExtension),
              type.conforms(to: .image) || type.conforms(to: .audiovisualContent) || (!entry.location.isPhone && type.conforms(to: .pdf))
        else { return nil }
        let key = "\(entry.source)" as NSString
        if let known = thumbnails.object(forKey: key) { return known }
        let image: NSImage?
        switch entry.source {
        case .mac(let url):
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 128, height: 128), scale: 2, representationTypes: .thumbnail)
            image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
        case .phone(let file, let connection):
            image = (try? await files.phone.thumbnail(connection, file.handle)).flatMap(NSImage.init(data:))
        }
        if let image {
            let bytes = image.representations.map { $0.pixelsWide * $0.pixelsHigh * 4 }.max() ?? 0
            thumbnails.setObject(image, forKey: key, cost: bytes)
        }
        return image
    }
}
