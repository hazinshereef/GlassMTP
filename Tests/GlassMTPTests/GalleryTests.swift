import AppKit
import Testing
@testable import GlassMTP

@MainActor @Suite struct GalleryTests {
    let fake = FakePhone()

    private func add(_ name: String, in folder: UInt32, date: String) {
        let handle = fake.add(name, in: folder)
        fake.items[handle]?.date = date
    }

    @Test func showsMediaNewestFirstByDay() async throws {
        let camera = fake.add("Camera", in: fake.add("DCIM", folder: true), folder: true)
        add("old.jpg", in: camera, date: "20260101T100000")
        add("clip.mp4", in: camera, date: "20260202T100000")
        add("new.heic", in: fake.add("Edits", in: camera, folder: true), date: "20260202T120000")
        add("notes.txt", in: camera, date: "20260303T100000")
        add("small.jpg", in: fake.add(".thumbnails", in: camera, folder: true), date: "20260303T100000")
        add("elsewhere.jpg", in: fake.add("Download", folder: true), date: "20260303T100000")

        let phone = Phone { [fake] in fake }, info = try await phone.connect()
        let gallery = Gallery(files: Files(phone: phone))
        await gallery.load(info)
        #expect(gallery.periods.map { $0.entries.map(\.name) } == [["new.heic", "clip.mp4"], ["old.jpg"]])
        #expect(!gallery.isLoading && gallery.error == nil)

        gallery.selection = Set(gallery.visible.map(\.id))
        gallery.kind = .videos
        #expect(gallery.selected.map(\.name) == ["clip.mp4"])
        gallery.kind = .photos
        #expect(gallery.visible.map(\.name) == ["new.heic", "old.jpg"] && gallery.selected.isEmpty)
    }

    @Test func albumsAreFoldersAndSurviveReconnecting() async throws {
        let dcim = fake.add("DCIM", folder: true), camera = fake.add("Camera", in: dcim, folder: true)
        add("a.jpg", in: camera, date: "20260101T100000")
        add("b.mp4", in: camera, date: "20260102T100000")
        add("shot.png", in: fake.add("Screenshots", in: dcim, folder: true), date: "20260303T100000")

        let phone = Phone { [fake] in fake }, gallery = Gallery(files: Files(phone: phone))
        await gallery.load(try await phone.connect())
        gallery.selection = Set(gallery.visible.map(\.id))
        gallery.arrangement = .albums
        #expect(gallery.albums.map(\.folder.name) == ["Screenshots", "Camera"])
        #expect(gallery.isChoosingAlbum && gallery.selected.isEmpty && gallery.selection.isEmpty)

        gallery.openAlbum = gallery.albums[1].id
        #expect(gallery.visible.map(\.name) == ["b.mp4", "a.jpg"])
        gallery.clear()
        await gallery.load(try await phone.connect())
        #expect(gallery.album?.folder.name == "Camera" && gallery.visible.count == 2)

        gallery.openAlbum = nil
        gallery.kind = .videos
        #expect(gallery.albums.map(\.folder.name) == ["Camera"])
        gallery.arrangement = .months
        #expect(gallery.visible.map(\.name) == ["b.mp4"])
        gallery.kind = .all
        #expect(gallery.periods.map { $0.entries.map(\.name) } == [["shot.png"], ["b.mp4", "a.jpg"]])
        #expect(gallery.recent.count == 3)
    }

    /// `count` photos, one a day, the first added being the oldest unless shuffled.
    private func fill(_ folder: UInt32, _ count: Int, prefix: String, shuffled: Bool = false) {
        for index in 0..<count {
            let day = shuffled ? index * 7919 % count : index
            let date = Calendar.current.date(byAdding: .day, value: day, to: Date(timeIntervalSince1970: 1_600_000_000))!
            add("\(prefix)\(1000 + day).jpg", in: folder, date: MTPDate.format(date))
        }
    }

    private func settle(_ gallery: Gallery) async throws {
        for _ in 0..<1000 where gallery.isLoadingMore { try await Task.sleep(for: .milliseconds(2)) }
    }

    @Test(arguments: [false, true]) func readsBigFoldersBitByBit(ignoresFormat: Bool) async throws {
        fake.ignoresFormat = ignoresFormat
        let dcim = fake.add("DCIM", folder: true), camera = fake.add("Camera", in: dcim, folder: true)
        add("trip.jpg", in: fake.add("Trip", in: camera, folder: true), date: "20190101T100000")
        fill(camera, 600, prefix: "c")
        // Its photos are as old as the camera's oldest, so they come last.
        fill(fake.add("Edits", in: dcim, folder: true), 300, prefix: "e")

        let phone = Phone { [fake] in fake }, info = try await phone.connect(), gallery = Gallery(files: Files(phone: phone))
        await gallery.load(info)
        #expect(gallery.recent.count >= 100 && gallery.recent.count < 200)
        #expect(gallery.recent.prefix(100).map(\.name) == (0..<100).map { "c\(1599 - $0).jpg" })
        #expect(gallery.hasMore)
        // 120 or so photos, 20 of the other album, and the samples.
        #expect(fake.log.count { $0 == 0x1008 } < 250)

        gallery.arrangement = .albums
        let edits = try #require(gallery.albums.first { $0.folder.name == "Edits" })
        #expect((10...20).contains(edits.entries.count) && edits.entries.count + edits.unread == 300)
        #expect(ignoresFormat || gallery.albums.contains { $0.folder.name == "Trip" })
        gallery.loadMore() // Nothing to read on in while albums are showing.
        #expect(!gallery.isLoadingMore)
        gallery.openAlbum = edits.id
        let before = gallery.count
        gallery.loadMore()
        try await settle(gallery)
        #expect(gallery.count >= before + 100 && gallery.visible.allSatisfy { $0.name.hasPrefix("e") })

        gallery.arrangement = .days
        for _ in 0..<20 where gallery.hasMore {
            gallery.loadMore()
            try await settle(gallery)
            // Older photos only ever join at the end.
            #expect(gallery.visible.map(\.sortDate) == gallery.visible.map(\.sortDate).sorted(by: >))
        }
        #expect(!gallery.hasMore && gallery.count == 901)
        #expect(try await gallery.everything(info).count == 901)
    }

    @Test func readsEverythingIfTheOrderIsUnknown() async throws {
        fill(fake.add("Camera", in: fake.add("DCIM", folder: true), folder: true), 600, prefix: "c", shuffled: true)
        let phone = Phone { [fake] in fake }, gallery = Gallery(files: Files(phone: phone))
        await gallery.load(try await phone.connect())
        #expect(!gallery.hasMore && gallery.recent.map(\.name) == (0..<600).map { "c\(1599 - $0).jpg" })
    }

    @Test func getsOnlyNewPhotos() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "GlassMTPNew-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func names() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) }
        let record = folder.deletingLastPathComponent().appending(path: "\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: record) }

        let camera = fake.add("Camera", in: fake.add("DCIM", folder: true), folder: true)
        fake.model = "Test \(UUID().uuidString)"
        func take(_ name: String, _ date: String) { fake.items[fake.add(name, in: camera, data: Data(name.utf8))]?.date = date }
        take("old.jpg", "20260101T100000")
        take("one.jpg", "20260301T100000")
        take("there.jpg", "20260301T110000")
        try Data("there.jpg".utf8).write(to: folder.appending(path: "there.jpg"))

        let model = AppModel(phone: Phone { [fake] in fake }, copied: CopiedPhotos(file: record), isPresent: { true })
        model.mac.show(Pane.trail(folder))
        await model.connect()
        func get(since start: Date? = nil) async throws {
            model.getNewPhotos(since: start)
            for _ in 0..<1000 where model.isLookingForPhotos || model.queue.isPlanning || model.queue.isRunning { try await Task.sleep(for: .milliseconds(5)) }
            // The copy starts a moment after the search ends.
            try await Task.sleep(for: .milliseconds(100))
            for _ in 0..<1000 where model.queue.isPlanning || model.queue.isRunning { try await Task.sleep(for: .milliseconds(5)) }
            #expect(model.message == nil && model.conflict == nil)
        }
        let key = "newPhotosSince \(try #require(model.info).name)"
        defer { UserDefaults.standard.removeObject(forKey: key) }

        model.getNewPhotos()
        #expect(model.asksForStart && !model.isLookingForPhotos)
        try await get(since: Calendar.current.date(from: DateComponents(year: 2026, month: 2, day: 1)))
        #expect(try names() == ["one.jpg", "there.jpg"])

        // Moved away on the Mac: still copied once, also after the app was opened again.
        try FileManager.default.removeItem(at: folder.appending(path: "one.jpg"))
        take("two.jpg", "20260302T100000")
        try await get()
        #expect(try names() == ["there.jpg", "two.jpg"])
        let photos = try await model.gallery.everything(try #require(model.info))
        let one = try #require(photos.first { $0.name == "one.jpg" })
        #expect(CopiedPhotos(file: record).contains(one))
        try await get()
        #expect(model.photosNote == "Nothing new")
    }

    @Test func deletesPhotos() async throws {
        let camera = fake.add("Camera", in: fake.add("DCIM", folder: true), folder: true)
        for day in 1...4 { add("\(day).jpg", in: camera, date: "2026010\(day)T100000") }
        let model = AppModel(phone: Phone { [fake] in fake }, isPresent: { true })
        await model.connect()
        await model.gallery.load(try #require(model.info))
        func settle() async throws { for _ in 0..<1000 where model.isDeleting { try await Task.sleep(for: .milliseconds(5)) } }

        // The viewer moves on to the next photo.
        let photos = model.gallery.visible
        model.viewer = .init(entry: photos[1], list: photos)
        model.delete([photos[1]])
        try await settle()
        #expect(fake.named("3.jpg") == nil && model.gallery.visible.map(\.name) == ["4.jpg", "2.jpg", "1.jpg"])
        #expect(model.viewer?.entry.name == "2.jpg" && model.viewer?.list.count == 3)

        // What fails stays, and is reported.
        fake.items = fake.items.filter { $0.value.name != "2.jpg" }
        model.delete([photos[0], photos[2], photos[3]])
        try await settle()
        #expect(model.gallery.visible.map(\.name) == ["2.jpg", "1.jpg"] && fake.named("1.jpg") != nil)
        for _ in 0..<200 where model.message == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.message?.hasPrefix("1 of 3 deleted.") == true)
    }

    @Test func ticksSelect() {
        let entries = (1...5).map { FileEntry(PhoneFile(handle: $0, storage: 1, name: "\($0)", isFolder: false, size: 0), connection: 1) }
        let one = Set<FileEntry.ID>().ticking(entries[1], after: nil, in: entries, isRange: false)
        #expect(one == [entries[1].id])
        #expect(one.ticking(entries[3], after: entries[1].id, in: entries, isRange: true) == Set(entries[1...3].map(\.id)))
        #expect(one.ticking(entries[1], after: nil, in: entries, isRange: false).isEmpty)
        let two = one.ticking(entries[3], after: entries[1].id, in: entries, isRange: false)
        #expect(two == [entries[1].id, entries[3].id])
        // Only from the last tick on, and photos ticked before stay.
        #expect(two.ticking(entries[4], after: entries[3].id, in: entries, isRange: true) == [entries[1].id, entries[3].id, entries[4].id])
        #expect(Set<FileEntry.ID>().ticking(entries[4], after: entries[1].id, in: entries, isRange: true) == [entries[4].id])
    }

    @Test func readsPhoneDetails() async throws {
        let phone = Phone { [fake] in fake }, info = try await phone.connect()
        #expect(try await phone.details(info.connection) == PhoneDetails(
            name: "Demo phone", maker: "Google", model: "Pixel Demo", version: "1.0", serial: "SERIAL", battery: 82))
    }
}
