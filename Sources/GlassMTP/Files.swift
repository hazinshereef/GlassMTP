import Foundation

enum Location: Hashable, Sendable {
    case mac(URL)
    case phone(connection: Int, storage: UInt32, folder: UInt32)

    var isPhone: Bool { if case .phone = self { true } else { false } }
}

struct FileEntry: Identifiable, Hashable, Sendable {
    enum Source: Hashable, Sendable {
        case mac(URL)
        case phone(PhoneFile, connection: Int)
    }

    var source: Source
    var name: String
    var isFolder: Bool
    var size: Int64
    var modified: Date?

    var id: Source { source }
    var isHidden: Bool { name.hasPrefix(".") }
    var sortDate: Date { modified ?? .distantPast }

    init(_ file: PhoneFile, connection: Int) {
        source = .phone(file, connection: connection)
        (name, isFolder, size, modified) = (file.name, file.isFolder, file.size, file.modified)
    }

    /// Nil for anything but plain files and folders.
    /// shortcut: symbolic links are left out, follow them if someone needs to copy linked folders.
    init?(_ url: URL) {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let values = try? url.resourceValues(forKeys: keys),
              values.isDirectory == true || values.isRegularFile == true else { return nil }
        source = .mac(url.standardizedFileURL)
        name = url.lastPathComponent
        isFolder = values.isDirectory == true
        size = isFolder ? 0 : Int64(values.fileSize ?? 0)
        modified = values.contentModificationDate
    }

    /// Where this folder's contents are.
    var location: Location {
        switch source {
        case .mac(let url): .mac(url)
        case .phone(let file, let connection): .phone(connection: connection, storage: file.storage, folder: file.handle)
        }
    }
}

enum FileName {
    /// Phone and Mac disks both treat names differing only in case as the same.
    static func key(_ name: String) -> String { name.precomposedStringWithCanonicalMapping.lowercased() }

    /// A name safe to create on the other side. Names from a phone are untrusted and must not escape the folder.
    static func safe(_ name: String, onPhone: Bool) -> String {
        let banned: Set<Character> = onPhone ? ["/", "\\", ":", "*", "?", "\"", "<", ">", "|", "\0"] : ["/", ":", "\0"]
        let clean = String(name.precomposedStringWithCanonicalMapping.map { banned.contains($0) ? "_" : $0 })
        return ["", ".", ".."].contains(clean) ? "_" : clean
    }

    static func unused(_ name: String, taken: Set<String>) -> String {
        guard taken.contains(key(name)) else { return name }
        let ext = (name as NSString).pathExtension, base = (name as NSString).deletingPathExtension
        return (2...).lazy.map { ext.isEmpty ? "\(base) \($0)" : "\(base) \($0).\(ext)" }.first { !taken.contains(key($0)) }!
    }
}

struct Files: Sendable {
    let phone: Phone

    func list(_ location: Location, fresh: Bool = true, found: @escaping @Sendable ([FileEntry]) -> Void = { _ in }) async throws -> [FileEntry] {
        switch location {
        case .mac(let url):
            let entries = try await Self.listMac(url)
            found(entries)
            return entries
        case .phone(let connection, let storage, let folder):
            return try await phone.list(connection, storage: storage, folder: folder, fresh: fresh) { files in
                found(files.map { FileEntry($0, connection: connection) })
            }.map { FileEntry($0, connection: connection) }
        }
    }

    /// The same listing, a batch at a time.
    func batches(_ location: Location, fresh: Bool) -> AsyncThrowingStream<[FileEntry], Error> {
        AsyncThrowingStream { stream in
            let task = Task {
                do {
                    _ = try await list(location, fresh: fresh) { stream.yield($0) }
                    stream.finish()
                } catch { stream.finish(throwing: error) }
            }
            stream.onTermination = { _ in task.cancel() }
        }
    }

    @concurrent private static func listMac(_ url: URL) async throws -> [FileEntry] {
        try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [
            .isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey,
        ]).compactMap { FileEntry($0) }
    }

    func makeFolder(_ name: String, in location: Location) async throws -> Location {
        let name = FileName.safe(name, onPhone: location.isPhone)
        switch location {
        case .mac(let url):
            let folder = url.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            return .mac(folder)
        case .phone(let connection, let storage, let parent):
            let handle = try await phone.makeFolder(connection, name, storage: storage, parent: parent)
            return .phone(connection: connection, storage: storage, folder: handle)
        }
    }

    func rename(_ entry: FileEntry, to name: String) async throws {
        switch entry.source {
        case .mac(let url):
            let target = url.deletingLastPathComponent().appending(path: FileName.safe(name, onPhone: false))
            try FileManager.default.moveItem(at: url, to: target)
        case .phone(let file, let connection):
            try await phone.rename(connection, file.handle, to: FileName.safe(name, onPhone: true))
        }
    }

    /// Mac files go to the Trash. Phones have none, so there it is permanent.
    func delete(_ entry: FileEntry) async throws {
        switch entry.source {
        case .mac(let url): try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        case .phone(let file, let connection): try await phone.delete(connection, file.handle)
        }
    }
}
