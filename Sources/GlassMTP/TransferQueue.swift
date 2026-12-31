import Foundation
import Observation

enum ConflictChoice { case replace, keepBoth, skip }

/// A destination folder that may not exist until the first file needs it.
@MainActor final class TargetFolder {
    private(set) var location: Location?
    private let parent: TargetFolder?
    private let name: String
    var existing: [String: FileEntry]
    var taken: Set<String>

    init(location: Location?, parent: TargetFolder?, name: String, contents: [FileEntry]) {
        (self.location, self.parent, self.name) = (location, parent, name)
        existing = Dictionary(contents.map { (FileName.key($0.name), $0) }, uniquingKeysWith: { first, _ in first })
        taken = Set(existing.keys)
    }

    func create(_ files: Files) async throws -> Location {
        if let location { return location }
        guard let parent else { throw PhoneError.stale }
        let place = try await parent.create(files)
        // An earlier batch may have made it since this one was planned.
        let made = try await files.list(place).first { $0.isFolder && FileName.key($0.name) == FileName.key(name) }
        let created: Location
        if let made { created = made.location } else { created = try await files.makeFolder(name, in: place) }
        location = created
        return created
    }
}

@MainActor @Observable final class Transfer: Identifiable {
    enum State: Equatable { case waiting, running, done, cancelled, failed(String) }

    let entry: FileEntry
    let folder: TargetFolder
    fileprivate(set) var name: String
    fileprivate(set) var replacing: FileEntry?
    fileprivate(set) var state = State.waiting
    fileprivate(set) var sent: Int64 = 0
    fileprivate var flag = CancelFlag()
    let toPhone: Bool

    init(entry: FileEntry, folder: TargetFolder, name: String, replacing: FileEntry?, toPhone: Bool) {
        (self.entry, self.folder, self.name, self.replacing, self.toPhone) = (entry, folder, name, replacing, toPhone)
    }

    var isActive: Bool { state == .waiting || state == .running }
    var isFailed: Bool { if case .failed = state { true } else { false } }
}

@MainActor @Observable final class TransferQueue {
    private(set) var transfers: [Transfer] = []
    private(set) var speed: Double = 0
    private(set) var isPlanning = false
    @ObservationIgnored private var samples: [(at: Date, bytes: Int64)] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored var onCopied: @MainActor (Transfer) -> Void = { _ in }
    @ObservationIgnored var onFinish: @MainActor () async -> Void = {}
    private let files: Files

    init(files: Files) { self.files = files }

    var isRunning: Bool { transfers.contains(where: \.isActive) }
    var totalBytes: Int64 { counted.reduce(0) { $0 + $1.entry.size } }
    var sentBytes: Int64 { counted.reduce(0) { $0 + ($1.state == .done ? $1.entry.size : $1.sent) } }
    var secondsLeft: Double? { speed > 0 ? Double(totalBytes - sentBytes) / speed : nil }
    private var counted: [Transfer] { transfers.filter { $0.isActive || $0.state == .done } }

    /// Copies entries into a folder on the other device. `resolve` is asked once if files with the same names exist there.
    func add(_ entries: [FileEntry], to location: Location,
             resolve: @MainActor ([FileEntry]) async -> ConflictChoice?) async throws {
        isPlanning = true
        defer { isPlanning = false }
        let target = TargetFolder(location: location, parent: nil, name: "", contents: try await files.list(location))
        var planned: [Transfer] = []
        try await plan(entries, into: target, toPhone: location.isPhone, planned: &planned)
        let conflicts = planned.filter { $0.replacing != nil }
        if !conflicts.isEmpty {
            guard let choice = await resolve(conflicts.map(\.entry)) else { return }
            switch choice {
            case .replace: break
            case .skip: planned.removeAll { $0.replacing != nil }
            case .keepBoth:
                for transfer in conflicts {
                    transfer.name = FileName.unused(transfer.name, taken: transfer.folder.taken)
                    transfer.folder.taken.insert(FileName.key(transfer.name))
                    transfer.replacing = nil
                }
            }
        }
        if !isRunning { transfers.removeAll { $0.state == .done || $0.state == .cancelled } }
        transfers += planned
        start()
    }

    private func plan(_ entries: [FileEntry], into folder: TargetFolder, toPhone: Bool, planned: inout [Transfer]) async throws {
        var claimed: Set<String> = []
        for entry in entries where entry.name != ".DS_Store" {
            var name = FileName.safe(entry.name, onPhone: toPhone)
            var match = folder.existing[FileName.key(name)]
            // Never swap a file for a folder, and never let two files in one batch land on the same name.
            if (match.map { $0.isFolder != entry.isFolder } ?? false) || claimed.contains(FileName.key(name)) {
                name = FileName.unused(name, taken: folder.taken)
                match = nil
            }
            claimed.insert(FileName.key(name))
            folder.taken.insert(FileName.key(name))
            guard entry.isFolder else {
                planned.append(Transfer(entry: entry, folder: folder, name: name, replacing: match, toPhone: toPhone))
                continue
            }
            let inside = TargetFolder(location: match?.location, parent: folder, name: name,
                                      contents: match == nil ? [] : try await files.list(match!.location))
            let contents = try await files.list(entry.location)
            if contents.isEmpty, match == nil {
                planned.append(Transfer(entry: entry, folder: inside, name: name, replacing: nil, toPhone: toPhone))
            }
            try await plan(contents, into: inside, toPhone: toPhone, planned: &planned)
        }
    }

    func cancel(_ transfer: Transfer) {
        transfer.flag.cancel()
        if transfer.state == .waiting { transfer.state = .cancelled }
    }

    func cancelAll() { transfers.filter(\.isActive).forEach(cancel) }

    func retryFailed() {
        for transfer in transfers where transfer.isFailed {
            transfer.flag = CancelFlag()
            transfer.sent = 0
            transfer.state = .waiting
        }
        start()
    }

    func clearFinished() { transfers.removeAll { !$0.isActive } }

    private func start() {
        guard worker == nil, isRunning else { return }
        worker = Task {
            let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Copying files")
            while let next = transfers.first(where: { $0.state == .waiting }) { await run(next) }
            ProcessInfo.processInfo.endActivity(awake)
            worker = nil
            samples = []
            speed = 0
            await onFinish()
        }
    }

    private func run(_ transfer: Transfer) async {
        transfer.state = .running
        do {
            let place = try await transfer.folder.create(files)
            if !transfer.entry.isFolder { try await copy(transfer, to: place) }
            transfer.state = .done
            onCopied(transfer)
        } catch is CancellationError {
            transfer.state = .cancelled
        } catch {
            transfer.state = .failed(error.localizedDescription)
        }
    }

    private func copy(_ transfer: Transfer, to place: Location) async throws {
        let progress: @Sendable (Int64) -> Void = { bytes in
            Task { @MainActor in self.record(bytes, for: transfer) }
        }
        switch (transfer.entry.source, place) {
        case (.phone(let file, let connection), .mac(let folder)):
            let target = folder.appending(path: transfer.name)
            let partial = folder.appending(path: ".GlassMTP-\(UUID().uuidString).partial")
            try await files.phone.download(connection, file, to: partial, flag: transfer.flag, progress: progress)
            do {
                if transfer.replacing != nil, FileManager.default.fileExists(atPath: target.path) {
                    _ = try FileManager.default.replaceItemAt(target, withItemAt: partial)
                } else {
                    try FileManager.default.moveItem(at: partial, to: target)
                }
            } catch {
                try? FileManager.default.removeItem(at: partial)
                throw error
            }
        case (.mac(let url), .phone(let connection, let storage, let folder)):
            var old: UInt32?
            if case .phone(let file, _) = transfer.replacing?.source { old = file.handle }
            try await files.phone.upload(connection, url, name: transfer.name, storage: storage, parent: folder,
                                         replacing: old, flag: transfer.flag, progress: progress)
        default: throw CocoaError(.featureUnsupported)
        }
    }

    private func record(_ bytes: Int64, for transfer: Transfer) {
        guard transfer.state == .running else { return }
        transfer.sent = max(transfer.sent, bytes)
        let now = Date.now
        samples.append((now, sentBytes))
        samples.removeAll { now.timeIntervalSince($0.at) > 5 }
        if let first = samples.first, now.timeIntervalSince(first.at) > 0.3 {
            speed = max(0, Double(sentBytes - first.bytes) / now.timeIntervalSince(first.at))
        }
    }
}
