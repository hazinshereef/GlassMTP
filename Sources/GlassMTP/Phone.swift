import Foundation
import os
import Synchronization

struct PhoneInfo: Equatable, Sendable {
    var name: String
    var storages: [PhoneStorage]
    /// Changes on every connection. File handles from an older connection may point at different files.
    var connection: Int
    var isWireless = false
}

final class CancelFlag: Sendable {
    private let flag = Atomic(false)
    func cancel() { flag.store(true, ordering: .relaxed) }
    func check() throws { if flag.load(ordering: .relaxed) { throw CancellationError() } }
}

/// The one owner of the file connection, by cable or Wi-Fi. Blocking calls run on its own queue.
actor Phone {
    private let queue = DispatchSerialQueue(label: "GlassMTP.phone")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let open: @Sendable () throws -> any Transport
    private var session: MTPSession?
    private var connection = 0
    private var isWireless = false
    private var slowListing: Set<String> = []
    private var cache: [UInt32: PhoneFile] = [:]

    private let takeOver: @Sendable () throws -> any Transport
    private let wireless: @Sendable () throws -> any Transport
    /// A connection to a locked phone, kept so that macOS can't take the phone before it is unlocked.
    private var waiting: MTPSession?

    init(open: @escaping @Sendable () throws -> any Transport = { throw PhoneError.notFound },
         takeOver: @escaping @Sendable () throws -> any Transport = { throw PhoneError.notFound },
         wireless: @escaping @Sendable () throws -> any Transport = { throw PhoneError.notFound }) {
        (self.open, self.takeOver, self.wireless) = (open, takeOver, wireless)
    }

    func connect(takingOver: Bool = false, wireless isWireless: Bool = false) throws -> PhoneInfo {
        let session: MTPSession
        if let waiting, !isWireless { session = waiting } else {
            // While Wi-Fi is only being tried, a locked phone keeps its place on the cable.
            if !isWireless { disconnect() }
            let transport = isWireless ? try wireless() : takingOver ? try takeOver() : try open()
            do { session = try MTPSession(transport: transport) } catch {
                transport.close()
                throw error
            }
            if slowListing.contains(session.model) { session.fastListing = false }
        }
        if !isWireless { waiting = nil }
        do {
            // A locked phone, or one set to charge only, connects but shows no storage.
            let storages: [PhoneStorage]
            do { storages = try session.storages() } catch PhoneError.response { storages = [] }
            guard !storages.isEmpty else {
                if isWireless { throw PhoneError.notAllowed }
                waiting = session
                throw PhoneError.locked
            }
            if isWireless { disconnect() }
            (self.session, self.isWireless) = (session, isWireless)
            connection += 1
            cache = [:]
            let name = session.model.isEmpty ? session.maker : session.model
            return PhoneInfo(name: name.isEmpty ? "Android phone" : name, storages: storages, connection: connection, isWireless: isWireless)
        } catch {
            if waiting !== session { session.close() }
            throw error
        }
    }

    func disconnect() {
        session?.close()
        waiting?.close()
        (session, waiting) = (nil, nil)
    }

    /// Checks on the phone. Once it is locked, the connection waits for the next `connect`.
    func check(_ connection: Int) throws -> [PhoneStorage] {
        let storages: [PhoneStorage]
        do { storages = try use(connection) { try $0.storages() } } catch PhoneError.response(let code) {
            if code == 0x2019 { throw PhoneError.response(code) } // busy, not locked
            storages = []
        }
        guard !storages.isEmpty else {
            (waiting, session) = (session, nil)
            throw PhoneError.locked
        }
        return storages
    }

    private func use<T>(_ expected: Int, _ body: (MTPSession) throws -> T) throws -> T {
        guard let session else { throw PhoneError.disconnected }
        guard expected == connection else { throw PhoneError.stale }
        defer { if !session.fastListing { slowListing.insert(session.model) } }
        do { return try body(session) } catch let error as PhoneError {
            switch error {
            case .disconnected, .malformed:
                // Both sides may disagree about where they are in the conversation, so start over.
                session.abandon()
                self.session = nil
            default: break
            }
            throw error
        }
    }

    func details(_ connection: Int) throws -> PhoneDetails { try use(connection) { try $0.details() } }

    func storages(_ connection: Int) throws -> [PhoneStorage] { try use(connection) { try $0.storages() } }

    /// Lists a folder, handing over files in batches as they arrive. Unless `fresh`, files seen before aren't asked about again.
    func list(_ connection: Int, storage: UInt32, folder: UInt32, fresh: Bool = true,
              found: @Sendable ([PhoneFile]) -> Void = { _ in }) async throws -> [PhoneFile] {
        let start = ContinuousClock.now
        let handles = try handles(connection, storage: storage, folder: folder, fresh: fresh)
        var files: [PhoneFile] = []
        for start in stride(from: 0, to: handles.count, by: 100) {
            try Task.checkCancellation()
            let batch = try describe(connection, Array(handles[start..<min(start + 100, handles.count)]))
            files += batch
            found(batch)
            // Lets thumbnails, previews and copies in between batches.
            await Task.yield()
        }
        Logger(subsystem: "app.glassmtp", category: "phone").notice("Listed \(files.count) items in \(start.duration(to: .now).description, privacy: .public)")
        return files
    }

    /// What is in a folder. Also looks up the files themselves where the phone can do that in one go.
    private func handles(_ connection: Int, storage: UInt32, folder: UInt32, fresh: Bool) throws -> [UInt32] {
        let handles = try use(connection) { try $0.handles(storage: storage, folder: folder) }
        if fresh { handles.forEach { cache[$0] = nil } }
        // By cable only for small folders: a Samsung S23 Ultra never answers for a camera folder with thousands of photos,
        // and the timeout costs the connection. GlassMTP Link answers for any folder.
        if handles.count <= 100 || isWireless, handles.count(where: { cache[$0] == nil }) > 1 {
            let whole = try use(connection) { try $0.wholeFolder(folder, storage: storage) }
            cache.merge(whole) { $1 }
        }
        return handles
    }

    /// Looks files up one by one, except those already known. Leaves out files that are gone.
    func describe(_ connection: Int, _ handles: [UInt32]) throws -> [PhoneFile] {
        try use(connection) { session in
            try handles.compactMap { handle in
                if let known = cache[handle] { return known }
                do {
                    let file = try session.info(handle)
                    cache[handle] = file
                    return file
                } catch PhoneError.response { return nil }
            }
        }
    }

    /// A folder of which only a part has been looked up.
    struct Outline { var files: [PhoneFile], rest: [UInt32] = [], isNewestFirst = true }

    /// Everything in a folder if that is quick. Otherwise its subfolders, and what is left to `describe`, newest first if possible.
    func outline(_ connection: Int, storage: UInt32, folder: UInt32, fresh: Bool) throws -> Outline {
        let all = try handles(connection, storage: storage, folder: folder, fresh: fresh)
        guard all.count(where: { cache[$0] == nil }) > 100 else { return Outline(files: try describe(connection, all)) }
        var folders: [UInt32] = []
        do { folders = try use(connection) { try $0.handles(storage: storage, folder: folder, onlyFolders: true) } } catch PhoneError.response {}
        // Some phones ignore the question and send everything.
        if folders.count == all.count { folders = [] }
        let known = Set(folders)
        var rest = all.filter { !known.contains($0) }.sorted(by: >)
        // Many phones number files in the order they were added, but not all. A few dates from all over the folder tell.
        let sample = (0..<20).map { rest[$0 * (rest.count - 1) / 19] }
        let dates = try describe(connection, sample).filter { !$0.isFolder }.compactMap(\.modified)
        let falling = zip(dates, dates.dropFirst()).count { $0 > $1 }, rising = zip(dates, dates.dropFirst()).count { $0 < $1 }
        let isRising = dates.count > 9 && rising >= dates.count - 3
        if isRising { rest.reverse() }
        return Outline(files: try describe(connection, folders), rest: rest,
                       isNewestFirst: isRising || (dates.count > 9 && falling >= dates.count - 3))
    }

    func thumbnail(_ connection: Int, _ handle: UInt32) throws -> Data {
        // Skips thumbnails that scrolled out of view while waiting.
        try Task.checkCancellation()
        return try use(connection) { try $0.thumbnail(handle) }
    }

    func delete(_ connection: Int, _ handle: UInt32) throws { try use(connection) { try $0.delete(handle) } }

    func rename(_ connection: Int, _ handle: UInt32, to name: String) throws {
        cache[handle] = nil
        try use(connection) { try $0.rename(handle, to: name) }
    }

    func makeFolder(_ connection: Int, _ name: String, storage: UInt32, parent: UInt32) throws -> UInt32 {
        try use(connection) { try $0.makeFolder(name, storage: storage, parent: parent) }
    }

    /// Copies a file to `url`, which must not exist yet. Leaves nothing behind on failure.
    func download(_ connection: Int, _ listed: PhoneFile, to url: URL, flag: CancelFlag,
                  progress: @Sendable (Int64) -> Void) async throws {
        // The file may have changed since it was listed.
        let file = try use(connection) { try $0.info(listed.handle) }
        guard file.name == listed.name else { throw PhoneError.response(0x2009) }
        try Data().write(to: url, options: .withoutOverwriting)
        do {
            let output = try FileHandle(forWritingTo: url)
            defer { try? output.close() }
            var done: Int64 = 0
            if try use(connection, { $0.canReadInPieces }) {
                while done < file.size {
                    try flag.check()
                    let data = try use(connection) {
                        try $0.read(file, offset: done, count: Int(min(file.size - done, 4 << 20)))
                    }
                    guard !data.isEmpty else { break }
                    try output.write(contentsOf: data)
                    done += Int64(data.count)
                    progress(done)
                    // Lets browsing and previews in between pieces.
                    await Task.yield()
                }
            } else {
                do {
                    try use(connection) { session in
                        try session.readWhole(file) { data in
                            try flag.check()
                            try output.write(contentsOf: data)
                            done += Int64(data.count)
                            progress(done)
                        }
                    }
                } catch where !(error is PhoneError) {
                    // Stopped partway through a reply this phone can't resume, so drop the connection.
                    session?.abandon()
                    session = nil
                    throw error
                }
            }
            guard done == file.size else { throw PhoneError.malformed("file is incomplete") }
            if let modified = file.modified {
                try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Copies a file to the phone. With `replacing`, the old file is only deleted once the new one has fully arrived.
    func upload(_ connection: Int, _ url: URL, name: String, storage: UInt32, parent: UInt32, replacing old: UInt32?,
                flag: CancelFlag, progress: @Sendable (Int64) -> Void) throws {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let values = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (values[.size] as? NSNumber)?.int64Value ?? 0
        let modified = values[.modificationDate] as? Date ?? .now
        let sentName = old == nil ? name : "incoming-\(UUID().uuidString.prefix(8))-\(name)"
        try use(connection) { session in
            var done: Int64 = 0
            let handle = try session.send(sentName, size: size, modified: modified, storage: storage, parent: parent) { count in
                try flag.check()
                progress(done)
                let data = try input.read(upToCount: count) ?? Data()
                done += Int64(data.count)
                return data
            }
            guard try session.info(handle).size == size else {
                try? session.delete(handle)
                throw PhoneError.response(0x2002)
            }
            if let old {
                do { try session.delete(old) } catch {
                    try? session.delete(handle)
                    throw error
                }
                try session.rename(handle, to: name)
            }
            progress(size)
        }
    }
}
