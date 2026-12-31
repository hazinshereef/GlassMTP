import SwiftUI
import UniformTypeIdentifiers

/// The photos and videos in the phone's usual picture folders, newest first. Big folders are read bit by bit.
@MainActor @Observable final class Gallery {
    enum Kind: String, CaseIterable { case all = "All", photos = "Photos", videos = "Videos" }
    enum Arrangement: String, CaseIterable { case days = "Days", months = "Months", albums = "Albums" }
    /// The photos of one day or month. The id is its start.
    struct Period: Identifiable { let id: Date, entries: [FileEntry] }
    /// One phone folder with photos or videos directly inside. The id is its path, which stays the same across connections.
    struct Album: Identifiable {
        let id: String, folder: FileEntry, entries: [FileEntry]
        /// How many files haven't been read yet.
        let unread: Int
    }

    /// A phone folder and how much of it has been read.
    @MainActor private final class Source {
        let path: String, folder: FileEntry, isNewestFirst: Bool
        var media: [FileEntry] = [], rest: [UInt32]
        /// Everything newer than this has been read. Means nothing if the phone's order is unknown.
        var edge: Date

        init(path: String, folder: FileEntry, outline: Phone.Outline) {
            (self.path, self.folder, rest, isNewestFirst) = (path, folder, outline.rest, outline.isNewestFirst)
            edge = isNewestFirst ? .distantFuture : .distantPast
        }

        func add(_ entries: [FileEntry]) {
            let new = entries.filter { !$0.isFolder && !$0.isHidden && Gallery.isMedia($0) }
            media = Gallery.newestFirst(media + new)
            // Not simply the oldest, because a few files may be out of order.
            if isNewestFirst, let last = new.suffix(10).map(\.sortDate).max() { edge = min(edge, last) }
        }
    }

    /// shortcut: only the standard folders, add app folders such as WhatsApp's if someone misses them.
    private static let folders: Set<String> = ["dcim", "pictures", "movies"]

    private let files: Files
    private var sources: [Source] = []
    private(set) var albums: [Album] = []
    private(set) var periods: [Period] = []
    /// The newest photos and videos, whatever is being shown.
    private(set) var recent: [FileEntry] = []
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    private(set) var error: String?
    /// Goes up when the user asks for a refresh.
    private(set) var refreshes = 0
    @ObservationIgnored private var seenRefreshes = 0
    var kind = Kind.all { didSet { group() } }
    var arrangement = Arrangement.days { didSet { openAlbum = nil } }
    var openAlbum: Album.ID? { didSet { group() } }
    var selection: Set<FileEntry.ID> = []

    init(files: Files) { self.files = files }

    var album: Album? { albums.first { $0.id == openAlbum } }
    /// The list of albums is showing, rather than photos.
    var isChoosingAlbum: Bool { arrangement == .albums && album == nil }
    var isEmpty: Bool { isChoosingAlbum ? albums.isEmpty : periods.isEmpty }
    var visible: [FileEntry] { periods.flatMap(\.entries) }
    var count: Int { periods.reduce(0) { $0 + $1.entries.count } }
    var selected: [FileEntry] { selection.isEmpty ? [] : visible.filter { selection.contains($0.id) } }
    /// Whether scrolling down brings up more.
    var hasMore: Bool { !isChoosingAlbum && next(in: shownSources) != nil }

    static func isMedia(_ entry: FileEntry) -> Bool { type(entry)?.conforms(to: .image) == true || isVideo(entry) }
    static func isVideo(_ entry: FileEntry) -> Bool { type(entry)?.conforms(to: .movie) == true }
    private static func type(_ entry: FileEntry) -> UTType? { UTType(filenameExtension: (entry.name as NSString).pathExtension) }

    func refresh() { refreshes += 1 }

    func clear() {
        (sources, albums, periods, recent, selection, error) = ([], [], [], [], [], nil)
    }

    /// Takes photos away that were deleted from the phone.
    func remove(_ gone: Set<FileEntry.ID>) {
        for source in sources { source.media.removeAll { gone.contains($0.id) } }
        group()
    }

    /// Reads the first 20 of every album, then the newest 100 overall. The rest follows with `loadMore`.
    func load(_ info: PhoneInfo) async {
        let fresh = refreshes != seenRefreshes
        seenRefreshes = refreshes
        (isLoading, error) = (true, nil)
        defer { if !Task.isCancelled { isLoading = false } }
        do {
            let isFirst = sources.isEmpty
            var loaded: [Source] = []
            try await walk(try await roots(info, fresh: fresh), fresh: fresh) {
                loaded.append($0)
                if isFirst { sources.append($0); group() }
            }
            if !isFirst { sources = loaded; group() }
            while recent.count < 100, let source = next(in: sources) { try await read(source, 50) }
            // Without a known order, only reading everything shows which are the newest.
            while let source = sources.first(where: { !$0.isNewestFirst && !$0.rest.isEmpty }) { try await read(source, 50) }
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    /// Reads on until another 100 are showing.
    func loadMore() {
        guard !isLoadingMore, hasMore else { return }
        (isLoadingMore, error) = (true, nil)
        Task {
            defer { isLoadingMore = false }
            let place = (openAlbum, kind, arrangement), goal = count + 100
            do {
                while count < goal, place == (openAlbum, kind, arrangement), !isChoosingAlbum, let source = next(in: shownSources) {
                    try await read(source, 50)
                }
            } catch { if !sources.isEmpty { self.error = error.localizedDescription } }
        }
    }

    /// Every photo and video on the phone, however long that takes. Doesn't change what is shown.
    func everything(_ info: PhoneInfo) async throws -> [FileEntry] {
        var folders = try await roots(info, fresh: false).map(\.entry), media: [FileEntry] = []
        while let folder = folders.popLast() {
            do {
                for entry in try await files.list(folder.location, fresh: false) where !entry.isHidden {
                    if entry.isFolder { folders.append(entry) } else if Self.isMedia(entry) { media.append(entry) }
                }
            } catch PhoneError.response {} // a folder we may not read
        }
        return Self.newestFirst(media)
    }

    // MARK: Reading

    private typealias Folder = (path: String, entry: FileEntry)

    private func roots(_ info: PhoneInfo, fresh: Bool) async throws -> [Folder] {
        var roots: [Folder] = []
        for storage in info.storages {
            roots += try await files.list(.phone(connection: info.connection, storage: storage.id, folder: MTPSession.root), fresh: fresh)
                .filter { $0.isFolder && Self.folders.contains(FileName.key($0.name)) }.map { ("\(storage.id)/\($0.name)", $0) }
        }
        return roots
    }

    /// Reads the start of these folders and all folders inside, the camera's first.
    private func walk(_ folders: [Folder], fresh: Bool, found: (Source) -> Void) async throws {
        var folders = folders
        while let next = folders.firstIndex(where: { FileName.key($0.entry.name) == "camera" })
            ?? folders.firstIndex(where: { FileName.key($0.entry.name) == "dcim" }) ?? folders.indices.last {
            let (path, folder) = folders.remove(at: next)
            guard case .phone(let connection, let storage, let handle) = folder.location else { continue }
            do {
                let outline = try await files.phone.outline(connection, storage: storage, folder: handle, fresh: fresh)
                let source = Source(path: path, folder: folder, outline: outline)
                let entries = outline.files.map { FileEntry($0, connection: connection) }
                source.add(entries)
                folders += Self.subfolders(entries, of: path)
                if !source.rest.isEmpty { folders += try await advance(source, 20) }
                try Task.checkCancellation()
                found(source)
            } catch PhoneError.response {} // a folder we may not read
        }
    }

    private static func subfolders(_ entries: [FileEntry], of path: String) -> [Folder] {
        entries.filter { $0.isFolder && !$0.isHidden }.map { ("\(path)/\($0.name)", $0) }
    }

    /// Reads the next files of a folder. Returns folders that turned up among them.
    private func advance(_ source: Source, _ count: Int) async throws -> [Folder] {
        guard case .phone(let connection, _, _) = source.folder.location else { return [] }
        let handles = Array(source.rest.prefix(count))
        let entries = try await files.phone.describe(connection, handles).map { FileEntry($0, connection: connection) }
        try Task.checkCancellation()
        // Someone else may have read the same files in the meantime.
        guard source.rest.first == handles.first else { return [] }
        source.rest.removeFirst(handles.count)
        source.add(entries)
        return Self.subfolders(entries, of: source.path)
    }

    private func read(_ source: Source, _ count: Int) async throws {
        let folders = try await advance(source, count)
        if !folders.isEmpty { try await walk(folders, fresh: false) { sources.append($0) } }
        group()
    }

    /// The folder to read on in: the one that holds back the others.
    private func next(in sources: [Source]) -> Source? { sources.filter { !$0.rest.isEmpty }.max { $0.edge < $1.edge } }

    private var shownSources: [Source] { openAlbum == nil ? sources : sources.filter { $0.path == openAlbum } }

    /// What has been read of these folders, down to where newer files could still turn up.
    private static func merged(_ sources: [Source]) -> [FileEntry] {
        let edge = sources.filter { !$0.rest.isEmpty }.map(\.edge).max() ?? .distantPast
        return newestFirst(sources.flatMap(\.media).filter { $0.sortDate >= edge })
    }

    private static func newestFirst(_ entries: [FileEntry]) -> [FileEntry] {
        entries.sorted { ($0.sortDate, $0.name) > ($1.sortDate, $1.name) }
    }

    private func matches(_ entry: FileEntry) -> Bool { kind == .all || Self.isVideo(entry) == (kind == .videos) }

    private func group() {
        recent = Self.merged(sources)
        albums = sources.compactMap { source in
            let entries = source.media.filter(matches)
            return entries.isEmpty ? nil : Album(id: source.path, folder: source.folder, entries: entries, unread: source.rest.count)
        }.sorted { $0.entries[0].sortDate > $1.entries[0].sortDate }
        // Photos that aren't on screen can't stay selected.
        let shown = isChoosingAlbum ? [] : (album == nil ? recent : Self.merged(shownSources)).filter(matches)
        let length: Calendar.Component = arrangement == .months ? .month : .day
        periods = Dictionary(grouping: shown) { Calendar.current.dateInterval(of: length, for: $0.sortDate)?.start ?? .distantPast }
            .map { Period(id: $0.key, entries: $0.value) }.sorted { $0.id > $1.id }
        selection.formIntersection(shown.map(\.id))
    }
}

extension Set<FileEntry.ID> {
    /// The selection after a click on a round tick. A range adds everything since the last tick.
    func ticking(_ entry: FileEntry, after last: FileEntry.ID?, in visible: [FileEntry], isRange: Bool) -> Self {
        if isRange, let last, contains(last), let from = visible.firstIndex(where: { $0.id == last }), let to = visible.firstIndex(of: entry) {
            return union(visible[Swift.min(from, to)...Swift.max(from, to)].map(\.id))
        }
        return symmetricDifference([entry.id])
    }
}

/// Remembers which photos have been copied to this Mac, so that "Get New Photos" leaves them out.
@MainActor final class CopiedPhotos {
    private let file: URL
    private lazy var known = Set((try? String(contentsOf: file, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? [])

    init(file: URL = .applicationSupportDirectory.appending(path: "GlassMTP/copied-photos.txt")) { self.file = file }

    /// The same over cable and Wi-Fi, and after the phone has moved the photo to another album.
    static func key(_ entry: FileEntry) -> String { "\(entry.size) \(entry.name.replacing("\n", with: " "))" }

    func contains(_ entry: FileEntry) -> Bool { known.contains(Self.key(entry)) }

    /// Written one by one, so that quitting halfway through a copy loses nothing.
    func add(_ entry: FileEntry) {
        guard known.insert(Self.key(entry)).inserted else { return }
        let line = Data((Self.key(entry) + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? line.write(to: file, options: .withoutOverwriting)
        }
    }
}
