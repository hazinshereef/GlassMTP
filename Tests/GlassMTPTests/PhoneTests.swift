import Foundation
import Synchronization
import Testing
@testable import GlassMTP

private let root = MTPSession.root, storage = FakePhone.storage

private func temporary(_ data: Data? = nil) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "GlassMTPTests-\(UUID().uuidString)")
    try data?.write(to: url)
    return url
}

private func bytes(_ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) }) }

private func connected(_ fake: FakePhone) async throws -> (Phone, Int) {
    let phone = Phone { fake }
    return (phone, try await phone.connect().connection)
}

@Suite struct PhoneTests {
    @Test func connectReportsPhoneAndStorage() async throws {
        let info = try await Phone { FakePhone() }.connect()
        #expect(info.name == "Pixel Demo")
        #expect(info.storages.map(\.free) == [46_000_000_000])
    }

    @Test func lockedPhoneAsksToUnlock() async {
        let fake = FakePhone()
        fake.locked = true
        await #expect(throws: PhoneError.locked) { try await Phone { fake }.connect() }
    }

    @Test(arguments: [(false, false), (true, false), (false, true)]) func listsFolder(broken: Bool, single: Bool) async throws {
        let fake = FakePhone()
        fake.breaksFastListing = broken
        fake.listsOnePropertyAtATime = single
        let camera = fake.add("Camera", folder: true)
        for index in 0..<40 { fake.add("é\(index).jpg", in: camera, data: bytes(index)) }
        let (phone, id) = try await connected(fake)
        let files = try await phone.list(id, storage: storage, folder: camera)
        #expect(files.count == 40)
        #expect(files.first { $0.name == "é7.jpg" }?.size == 7)
        #expect(files.first?.modified != nil)
        // The fast path must not ask about files one by one.
        #expect(fake.log.filter { $0 == 0x1008 }.count == (broken ? 40 : 0))
    }

    @Test func largeFolderArrivesInBatchesAndIsRemembered() async throws {
        let fake = FakePhone()
        let camera = fake.add("Camera", folder: true)
        let first = fake.add("0.jpg", in: camera)
        for index in 1..<250 { fake.add("\(index).jpg", in: camera) }
        let (phone, id) = try await connected(fake), sizes = Mutex<[Int]>([])
        _ = try await phone.list(id, storage: storage, folder: camera) { batch in sizes.withLock { $0.append(batch.count) } }
        #expect(sizes.withLock { $0 } == [100, 100, 50])
        #expect(!fake.log.contains(0x9805))

        fake.log = []
        fake.add("new.jpg", in: camera)
        try await phone.rename(id, first, to: "renamed.jpg")
        let again = try await phone.list(id, storage: storage, folder: camera, fresh: false)
        #expect(again.count == 251 && again.contains { $0.name == "renamed.jpg" })
        #expect(fake.log.filter { $0 == 0x1008 }.count == 2)

        fake.items[first]?.name = "changed on phone.jpg"
        #expect(try await phone.list(id, storage: storage, folder: camera).contains { $0.name == "changed on phone.jpg" })
    }

    @Test func busyPhoneIsAskedForWholeFoldersAgain() async throws {
        let fake = FakePhone()
        fake.busyListings = 5 // All of the first try.
        let camera = fake.add("Camera", folder: true)
        for index in 0..<10 { fake.add("\(index).jpg", in: camera) }
        let (phone, id) = try await connected(fake)
        #expect(try await phone.list(id, storage: storage, folder: camera).count == 10)
        (fake.busyListings, fake.log) = (0, [])
        #expect(try await phone.list(id, storage: storage, folder: camera).count == 10)
        #expect(fake.log.contains(0x9805) && !fake.log.contains(0x1008))
    }

    @Test func answerToAnEarlierRequestIsNotUsed() async throws {
        let fake = FakePhone()
        let handle = fake.add("a.jpg")
        let (phone, id) = try await connected(fake)
        fake.repliesLate = true
        await #expect(throws: PhoneError.malformed("old reply")) { try await phone.delete(id, handle) }
        fake.repliesLate = false
        // It starts over with a new connection.
        #expect(try await phone.connect().connection > id)
    }

    @Test func filesOver4GBAreListed() async throws {
        let fake = FakePhone()
        fake.breaksFastListing = true
        fake.hugeSize = 6_000_000_000
        fake.add("film.mkv")
        let (phone, id) = try await connected(fake)
        #expect(try await phone.list(id, storage: storage, folder: root).map(\.size) == [6_000_000_000])
    }

    @Test func downloadUsesCurrentSize() async throws {
        let fake = FakePhone(), target = try temporary()
        let handle = fake.add("a.bin", data: bytes(10))
        let (phone, id) = try await connected(fake)
        let listed = try await phone.list(id, storage: storage, folder: root)[0]
        fake.items[handle]?.data = bytes(5000)
        try await phone.download(id, listed, to: target, flag: CancelFlag()) { _ in }
        #expect(try Data(contentsOf: target) == bytes(5000))
    }

    @Test func datesMatchFormatter() {
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        #expect(MTPDate.parse(MTPDate.format(date)) == date)
        #expect(MTPDate.parse("20260314T092653.0Z") != nil)
        #expect(MTPDate.parse("garbage") == nil)
    }

    // Sizes around packet boundaries, where USB transfers end differently.
    @Test(arguments: [0, 1, 499, 500, 501, 512, 1012, 1 << 20, (1 << 20) - 12, 5_000_000], [true, false])
    func roundTrip(size: Int, inPieces: Bool) async throws {
        let fake = FakePhone(), content = bytes(size)
        if !inPieces { fake.operations.removeAll { $0 == 0x95C1 } }
        let (phone, id) = try await connected(fake)
        let source = try temporary(content), target = try temporary()
        try await phone.upload(id, source, name: "a.bin", storage: storage, parent: root, replacing: nil, flag: CancelFlag()) { _ in }
        #expect(fake.named("a.bin")?.data == content)
        let file = try #require(try await phone.list(id, storage: storage, folder: root).first)
        try await phone.download(id, file, to: target, flag: CancelFlag()) { _ in }
        #expect(try Data(contentsOf: target) == content)
        // Still in step with the phone afterwards.
        #expect(try await phone.list(id, storage: storage, folder: root).count == 1)
    }

    @Test func replaceSwapsFile() async throws {
        let fake = FakePhone()
        let old = fake.add("a.txt", data: bytes(10))
        let (phone, id) = try await connected(fake)
        try await phone.upload(id, try temporary(bytes(20)), name: "a.txt", storage: storage, parent: root, replacing: old, flag: CancelFlag()) { _ in }
        #expect(fake.items.count == 1)
        #expect(fake.named("a.txt")?.data == bytes(20))
    }

    @Test func cancelledReplaceKeepsOldFile() async throws {
        let fake = FakePhone(), flag = CancelFlag()
        let old = fake.add("a.bin", data: bytes(10))
        let (phone, id) = try await connected(fake)
        let source = try temporary(bytes(3_000_000))
        await #expect(throws: CancellationError.self) {
            try await phone.upload(id, source, name: "a.bin", storage: storage, parent: root, replacing: old, flag: flag) {
                if $0 > 0 { flag.cancel() }
            }
        }
        #expect(fake.cancelled)
        #expect(fake.items.count == 1)
        #expect(fake.named("a.bin")?.data == bytes(10))
        #expect(try await phone.list(id, storage: storage, folder: root).count == 1)
    }

    @Test(arguments: [true, false]) func cancelledDownloadLeavesNothing(inPieces: Bool) async throws {
        let fake = FakePhone(), flag = CancelFlag(), target = try temporary()
        if !inPieces { fake.operations.removeAll { $0 == 0x95C1 } }
        fake.add("a.bin", data: bytes(9_000_000))
        let (phone, id) = try await connected(fake)
        let file = try await phone.list(id, storage: storage, folder: root)[0]
        await #expect(throws: CancellationError.self) {
            try await phone.download(id, file, to: target, flag: flag) { _ in flag.cancel() }
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    @Test func unpluggingMidDownloadLeavesNothing() async throws {
        let fake = FakePhone(), target = try temporary()
        fake.add("a.bin", data: bytes(9_000_000))
        let (phone, id) = try await connected(fake)
        let file = try await phone.list(id, storage: storage, folder: root)[0]
        await #expect(throws: PhoneError.disconnected) {
            try await phone.download(id, file, to: target, flag: CancelFlag()) { _ in fake.unplugged = true }
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    @Test func downloadNeverOverwrites() async throws {
        let fake = FakePhone(), target = try temporary(bytes(3))
        fake.add("a.bin", data: bytes(10))
        let (phone, id) = try await connected(fake)
        let file = try await phone.list(id, storage: storage, folder: root)[0]
        await #expect(throws: (any Error).self) { try await phone.download(id, file, to: target, flag: CancelFlag()) { _ in } }
        #expect(try Data(contentsOf: target) == bytes(3))
    }

    @Test func oldHandlesAreRefusedAfterReconnect() async throws {
        let fake = FakePhone()
        let handle = fake.add("a.txt")
        let (phone, id) = try await connected(fake)
        _ = try await phone.connect()
        await #expect(throws: PhoneError.stale) { try await phone.delete(id, handle) }
        #expect(fake.items.count == 1)
    }

    @Test func renameFolderAndDelete() async throws {
        let fake = FakePhone()
        let (phone, id) = try await connected(fake)
        let folder = try await phone.makeFolder(id, "New", storage: storage, parent: root)
        try await phone.rename(id, folder, to: "Trips 🏝")
        #expect(fake.named("Trips 🏝")?.folder == true)
        try await phone.delete(id, folder)
        #expect(fake.items.isEmpty)
    }

    @Test func garbageFromPhoneIsRejected() {
        var short = ByteReader(Data([0xFF, 0xFF, 0xFF, 0xFF, 1]))
        #expect(throws: PhoneError.self) { try short.array(UInt32.self) }
        var text = ByteReader(Data([200, 65, 0]))
        #expect(throws: PhoneError.self) { try text.string() }
    }
}
