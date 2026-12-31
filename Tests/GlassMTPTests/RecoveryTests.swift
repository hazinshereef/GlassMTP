import Foundation
import Synchronization
import Testing
@testable import GlassMTP

@MainActor @Suite struct RecoveryTests {
    let fake = FakePhone()

    init() {
        let photos = fake.add("DCIM", folder: true)
        fake.add("a.jpg", in: fake.add("Camera", in: photos, folder: true))
    }

    @Test func takesPhoneBackOnlyAfterBeingAllowedOnce() async {
        let taken = Mutex(0)
        let phone = Phone(open: { throw PhoneError.heldByMacOS }, takeOver: { [fake] in taken.withLock { $0 += 1 }; return fake })
        let model = AppModel(phone: phone, isPresent: { true })
        if !UserDefaults.standard.bool(forKey: AppModel.alwaysTakeOver) {
            await model.check()
            #expect(model.info == nil && model.status == .heldByMacOS && taken.withLock { $0 } == 0)
        }
        await model.connect(takingOver: true)
        await model.openPhoneFolder(["DCIM", "Camera"])

        fake.unplugged = true
        await model.check()
        #expect(model.info == nil)
        fake.unplugged = false
        await model.check()
        #expect(model.info != nil && taken.withLock { $0 } == 2)
        #expect(model.phone.crumbs.map(\.name).suffix(2) == ["DCIM", "Camera"])
    }

    @Test func opensAPlaceWhereverTheBrandKeepsIt() async throws {
        let model = AppModel(phone: Phone { [fake] in fake }, isPresent: { true })
        let screenshots = try #require(PhonePlace.all.first { $0.name == "Screenshots" })
        fake.add("Screenshots", in: fake.add("Pictures", folder: true), folder: true)
        await model.check()
        // DCIM exists here, but without screenshots in it.
        #expect(await model.open(screenshots))
        #expect(model.phone.crumbs.map(\.name).suffix(2) == ["Pictures", "Screenshots"])

        let documents = try #require(PhonePlace.all.first { $0.name == "Documents" })
        #expect(await !model.open(documents))
        #expect(model.message != nil && model.phone.crumbs.last?.name == "Screenshots")
    }

    @Test func readsWhatACutOffAppLeftBehind() async throws {
        fake.undelivered = true
        _ = try await Phone { [fake] in fake }.connect()
    }

    @Test func resetsPhoneThatStoppedAnswering() async {
        let phone = Phone(open: { throw PhoneError.heldByMacOS }, takeOver: { [fake] in fake })
        let model = AppModel(phone: phone, isPresent: { true })
        fake.stuck = true
        await model.connect(takingOver: true)
        #expect(model.info == nil)
        await model.check()
        #expect(model.info != nil)
    }

    @Test func usesWiFiOnlyWhileTheCableCannot() async {
        let nearby = FakePhone(), opened = Mutex(0), hasWiFi = Mutex(false), hasCable = Mutex(true)
        nearby.add("Wireless", folder: true)
        let phone = Phone(open: { [fake] in opened.withLock { $0 += 1 }; return fake },
                          wireless: { if hasWiFi.withLock({ $0 }) { return nearby } else { throw PhoneError.notFound } })
        let linked = Companion(phone: LinkedPhone(id: Data(count: 16), secret: Data(count: 32))) { throw PhoneError.notFound }
        let model = AppModel(phone: phone, companion: linked, isPresent: { hasCable.withLock { $0 } })
        await model.check()
        #expect(model.info?.isWireless == false)

        // Locked, and not on Wi-Fi either: the cable connection must survive, or macOS takes the phone.
        fake.locked = true
        for _ in 0..<3 { await model.check() }
        #expect(model.info == nil && model.status == .locked && opened.withLock { $0 } == 1)
        hasWiFi.withLock { $0 = true }
        await model.check()
        #expect(model.info?.isWireless == true && model.canUseCable)
        fake.locked = false
        await model.useCable()
        #expect(model.info?.isWireless == false)

        hasCable.withLock { $0 = false }
        await model.check()
        #expect(model.info?.isWireless == true && !model.canUseCable)
        // Plugging in moves to the faster cable.
        hasCable.withLock { $0 = true }
        await model.check()
        #expect(model.info?.isWireless == false)

        hasCable.withLock { $0 = false }
        nearby.locked = true
        await model.check()
        #expect(model.info == nil && model.status == .notAllowed)
    }

    @Test func keepsFilesOffWiFiIfOnlyTheCableMayBeUsed() async throws {
        let hasCable = Mutex(false), isOn = Mutex(false), nearby = FakePhone()
        let linked = Companion(phone: LinkedPhone(id: Data(count: 16), secret: Data(count: 32))) { throw PhoneError.notFound }
        let model = AppModel(phone: Phone(open: { [fake] in fake }, wireless: { nearby }), companion: linked, isPresent: { hasCable.withLock { $0 } })
        model.cableOnly = { isOn.withLock { $0 } }
        await model.check()
        #expect(model.info?.isWireless == true)

        // Nothing new is copied over Wi-Fi from the moment it is on, and then the connection goes too.
        isOn.withLock { $0 = true }
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data("a".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        model.copy([try #require(FileEntry(file))], to: model.phone)
        #expect(model.message != nil && !model.isCopying)
        for _ in 0..<2 {
            await model.check()
            #expect(model.info == nil && model.status == .notFound)
        }
        hasCable.withLock { $0 = true }
        await model.check()
        #expect(model.info?.isWireless == false)
        hasCable.withLock { $0 = false }
        await model.check()
        #expect(model.info == nil)
        isOn.withLock { $0 = false }
        await model.check()
        #expect(model.info?.isWireless == true)
    }

    @Test func reachesThePhoneAsSoonAsItIsPluggedIn() async {
        let hasCable = Mutex(false)
        let model = AppModel(phone: Phone(open: { [fake] in fake }), isPresent: { hasCable.withLock { $0 } })
        let watching = Task { await model.watch() }
        defer { watching.cancel() }
        try? await Task.sleep(for: .milliseconds(600))
        hasCable.withLock { $0 = true }
        let began = ContinuousClock.now
        while model.info == nil, began.duration(to: .now) < .seconds(4) { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(began.duration(to: .now) < .seconds(1))
    }

    @Test func remindsOfFileTransferUnlessTheCableWorks() async {
        let away = AppModel(phone: Phone(), isPresent: { true })
        await away.useCable()
        #expect(away.remindsOfFiles)
        let connected = AppModel(phone: Phone(open: { [fake] in fake }), isPresent: { true })
        await connected.check()
        connected.remindOfFiles()
        #expect(connected.info != nil && !connected.remindsOfFiles)
    }

    @Test func turnsOnFilesOnlyOnAPhoneThatAllowsIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (state, isAllowed) in [("device", true), ("unauthorized", false)] {
            // It fails like a phone that hangs up.
            let adb = try fakeAdb("""
                case "$*" in
                devices) printf 'List of devices attached\\nA\\t\(state)\\n';;
                *) echo "$@" >> '\(folder.path)/\(state)'; exit 1;;
                esac
                """)
            let model = AppModel(phone: Phone(), cable: Cable(serial: "A"), isPresent: { true })
            await model.turnOnFiles(adb)
            let log = try? String(contentsOf: folder.appending(path: state), encoding: .utf8)
            #expect(log == (isAllowed ? "-s A shell svc usb setFunctions mtp\n" : nil) && (model.message == nil) == isAllowed)
        }
    }

    @Test func waitsForUnlockOnTheSameConnection() async {
        let opened = Mutex(0)
        let model = AppModel(phone: Phone(open: { [fake] in opened.withLock { $0 += 1 }; return fake }), isPresent: { true })
        await model.check()
        await model.openPhoneFolder(["DCIM", "Camera"])

        fake.locked = true
        for _ in 0..<3 {
            await model.check()
            #expect(model.info == nil && model.status == .locked)
        }
        fake.locked = false
        await model.check()
        #expect(model.info != nil && opened.withLock { $0 } == 1)
        #expect(model.phone.crumbs.map(\.name).suffix(2) == ["DCIM", "Camera"])
    }
}
