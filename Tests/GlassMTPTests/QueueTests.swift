import Foundation
import Testing
@testable import GlassMTP

@MainActor @Suite struct QueueTests {
    let fake = FakePhone()
    let mac = FileManager.default.temporaryDirectory.appending(path: "GlassMTPQueue-\(UUID().uuidString)", directoryHint: .isDirectory)

    private func start() async throws -> (Files, TransferQueue, Location) {
        try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
        let phone = Phone { [fake] in fake }
        let info = try await phone.connect()
        let files = Files(phone: phone)
        return (files, TransferQueue(files: files), .phone(connection: info.connection, storage: FakePhone.storage, folder: MTPSession.root))
    }

    private func finish(_ queue: TransferQueue) async throws {
        for _ in 0..<1000 where queue.isRunning { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!queue.isRunning)
    }

    private func write(_ path: String, _ text: String) throws {
        let url = mac.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ path: String) -> String? { (try? Data(contentsOf: mac.appending(path: path))).map { String(decoding: $0, as: UTF8.self) } }

    @Test func copiesNestedFoldersBothWays() async throws {
        let (files, queue, root) = try await start()
        try write("Trip/day1/a.txt", "one")
        try write("Trip/b.txt", "two")
        try FileManager.default.createDirectory(at: mac.appending(path: "Trip/empty"), withIntermediateDirectories: true)
        try await queue.add(try await files.list(.mac(mac)), to: root) { _ in nil }
        try await finish(queue)
        #expect(Set(fake.items.values.map(\.name)) == ["Trip", "day1", "a.txt", "b.txt", "empty"])

        let back = mac.appending(path: "back", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: back, withIntermediateDirectories: true)
        try await queue.add(try await files.list(root), to: .mac(back)) { _ in nil }
        try await finish(queue)
        #expect(read("back/Trip/day1/a.txt") == "one")
        #expect(read("back/Trip/b.txt") == "two")
        #expect(FileManager.default.fileExists(atPath: back.appending(path: "Trip/empty").path))
    }

    @Test(arguments: [ConflictChoice.replace, .keepBoth, .skip]) func conflictOnMac(choice: ConflictChoice) async throws {
        let (files, queue, root) = try await start()
        try write("Photo.JPG", "old")
        fake.add("photo.jpg", data: Data("new".utf8))
        try await queue.add(try await files.list(root), to: .mac(mac)) { #expect($0.count == 1); return choice }
        try await finish(queue)
        #expect(read("Photo.JPG") == (choice == .replace ? "new" : "old"))
        #expect(read("photo 2.jpg") == (choice == .keepBoth ? "new" : nil))
        #expect(try FileManager.default.contentsOfDirectory(atPath: mac.path).count == (choice == .keepBoth ? 2 : 1))
    }

    @Test(arguments: [ConflictChoice.replace, .keepBoth, .skip]) func conflictOnPhone(choice: ConflictChoice) async throws {
        let (files, queue, root) = try await start()
        try write("a.txt", "new")
        fake.add("a.txt", data: Data("old".utf8))
        try await queue.add(try await files.list(.mac(mac)), to: root) { _ in choice }
        try await finish(queue)
        #expect(fake.named("a.txt")?.data == Data((choice == .replace ? "new" : "old").utf8))
        #expect(fake.items.count == (choice == .keepBoth ? 2 : 1))
    }

    // OpenMTP's engine deletes the folder in this case.
    @Test func fileNeverReplacesFolder() async throws {
        let (files, queue, root) = try await start()
        try write("Music", "a file")
        let folder = fake.add("Music", folder: true)
        fake.add("song.mp3", in: folder)
        try await queue.add(try await files.list(.mac(mac)), to: root) { _ in .replace }
        try await finish(queue)
        #expect(fake.named("song.mp3") != nil)
        #expect(fake.named("Music 2")?.data == Data("a file".utf8))
    }

    @Test func sameNameFromTwoFoldersKeepsBoth() async throws {
        let (files, queue, root) = try await start()
        for folder in ["x", "y"] { fake.add("same.txt", in: fake.add(folder, folder: true), data: Data(folder.utf8)) }
        var found: [FileEntry] = []
        for folder in try await files.list(root) { found += try await files.list(folder.location) }
        try await queue.add(found, to: .mac(mac)) { _ in nil }
        try await finish(queue)
        #expect(Set([read("same.txt"), read("same 2.txt")]) == ["x", "y"])
    }

    @Test func hostileNamesStayInsideFolder() async throws {
        let (files, queue, root) = try await start()
        fake.add("../../escaped.txt", data: Data("x".utf8))
        fake.add("..", data: Data("y".utf8))
        try await queue.add(try await files.list(root), to: .mac(mac)) { _ in nil }
        try await finish(queue)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: mac.path)) == [".._.._escaped.txt", "_"])
    }

    @Test func unpluggingFailsThenReportsStale() async throws {
        let (files, queue, root) = try await start()
        fake.add("a.txt", data: Data("a".utf8))
        let entries = try await files.list(root)
        fake.unplugged = true
        try await queue.add(entries, to: .mac(mac)) { _ in nil }
        try await finish(queue)
        #expect(queue.transfers.count { $0.isFailed } == 1)
        fake.unplugged = false
        _ = try await files.phone.connect()
        queue.retryFailed()
        try await finish(queue)
        #expect(queue.transfers.first?.state == .failed(PhoneError.stale.localizedDescription))
        #expect(try FileManager.default.contentsOfDirectory(atPath: mac.path).isEmpty)
    }
}
