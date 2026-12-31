import Foundation
import Testing
@testable import GlassMTP

@MainActor @Suite final class DevicesTests {
    private let suite = "test " + UUID().uuidString
    private let store: UserDefaults
    private let mine = LinkedPhone(id: Data(repeating: 1, count: 16), secret: Data(count: 32))
    private let work = LinkedPhone(id: Data(repeating: 2, count: 16), secret: Data(count: 32))
    /// Phones on a cable, by serial number.
    private var fakes: [String: FakePhone] = [:]

    init() { store = UserDefaults(suiteName: suite)! }
    deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

    private func devices(_ phones: [LinkedPhone]) -> Devices {
        for (serial, model) in [("A", "Galaxy"), ("B", "Pixel"), ("C", "Galaxy")] where fakes[serial] == nil {
            fakes[serial] = FakePhone()
            (fakes[serial]!.model, fakes[serial]!.name) = (model, "Phone \(serial)")
        }
        let fakes = fakes
        return Devices(phones: phones, store: store, scan: { [] }) { phone in
            let cable = Cable()
            return AppModel(phone: Phone { if let fake = cable.serial.flatMap({ fakes[$0] }) { fake } else { throw PhoneError.notFound } },
                            companion: Companion(phone: phone) { throw PhoneError.notFound }, cable: cable, isPresent: { cable.serial != nil })
        }
    }

    @Test func keepsTwoCablesApart() async {
        let devices = devices([])
        #expect(devices.shown.count == 1)
        devices.update(plugged: ["A", "B"])
        #expect(devices.shown.count == 2 && devices.current.cable.serial == "A")
        for device in devices.all { await device.check() }
        #expect(devices.all.map { $0.info?.name } == ["Galaxy", "Pixel"])

        // Switching keeps the page and leaves the other one connected.
        devices.current.page = .files
        devices.select(devices.all[1])
        #expect(devices.current.info?.name == "Pixel" && devices.current.page == .files && devices.all[0].info != nil)
        // No linked phone, so there is nothing to ask.
        devices.update(plugged: ["A", "B"])
        #expect(devices.question == nil)
        // The one on screen stays when its cable goes, the other doesn't.
        devices.update(plugged: [])
        #expect(devices.shown.map { $0.cable.serial } == ["B"])
    }

    @Test func aLockedPhoneCanBeMatchedByHand() async {
        let devices = devices([mine, work])
        devices.update(plugged: ["A", "B"])
        devices.select(devices.all[1])
        // Two could be meant.
        #expect(devices.unknownOnCable == nil)
        devices.update(plugged: ["A"])
        #expect(devices.unknownOnCable?.cable.serial == "A")
        await devices.useUnknownForCurrent()
        #expect(devices.current.companion.phoneID == String(repeating: "02", count: 16) && devices.current.cable.serial == "A")
        #expect(devices.unknownOnCable == nil && devices.question == nil)
        #expect(!devices.all.contains { !$0.companion.isLinked && $0.cable.serial == "A" })
    }

    @Test func aClickedNotificationPicksItsPhone() async {
        let devices = devices([mine, work])
        devices.select(devices.all[0])
        devices.open(onMac: "someone else")
        #expect(devices.current === devices.all[0] && devices.current.page != .screen)
        devices.open(onMac: String(repeating: "02", count: 16) + " 0|app.chat|1|a b|10")
        #expect(devices.current === devices.all[1] && devices.current.page == .screen)
        await devices.current.mirror.stop()
    }

    @Test func pairingRefusesAnotherPhone() async throws {
        func adb(_ serial: String) throws -> Adb {
            try fakeAdb("""
                case "$*" in
                pair*) read code; echo "Successfully paired to $2";;
                "mdns services") printf 'adb-x\\t_adb-tls-connect._tcp\\t1.2.3.4:5\\n';;
                *ro.serialno*) echo \(serial);;
                esac
                """)
        }
        let service = Adb.Service(name: "adb-x", isPairing: true, address: "1.2.3.4:99")
        var devices = devices([mine, work])
        devices.select(devices.all[0])
        try await devices.pair(service, code: "123456", with: adb("A"))
        #expect(devices.current.cable.serial == "A")
        await #expect(throws: Devices.PairingProblem.otherPhone) { try await devices.pair(service, code: "123456", with: adb("B")) }
        devices.select(devices.all[1])
        await #expect(throws: Devices.PairingProblem.otherPhone) { try await devices.pair(service, code: "123456", with: adb("A")) }
        #expect(devices.current.cable.serial == nil)
        // Remembered.
        devices = self.devices([mine, work])
        #expect(devices.all.map(\.cable.serial) == ["A", nil])
    }

    @Test func onlyThePhoneOnScreenIsMirrored() async {
        let devices = devices([])
        devices.update(plugged: ["A", "B"])
        let first = devices.current.mirror
        first.showDemo()
        devices.select(devices.all[1])
        for _ in 0..<100 where first.state != .off { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(first.state == .off)
    }

    @Test func asksOnceWhetherACableIsALinkedPhone() async throws {
        var devices = devices([mine, work])
        devices.update(plugged: ["A"])
        let plugged = try #require(devices.all.last)
        #expect(devices.all.count == 3 && devices.current === plugged && devices.question == nil)
        await plugged.check()
        devices.update(plugged: ["A"])
        #expect(devices.question?.candidates.count == 2)
        devices.askLater()
        devices.update(plugged: ["A"])
        #expect(devices.question == nil)

        devices = self.devices([mine, work])
        devices.update(plugged: ["A"])
        await devices.all[2].check()
        devices.update(plugged: ["A"])
        await devices.answer(devices.all[1])
        #expect(devices.all.count == 2 && devices.current === devices.all[1] && devices.all[0].cable.serial == nil)
        await devices.current.check()
        await devices.current.followDetailsOnce()
        devices.remember(devices.current)
        #expect(devices.current.info?.isWireless == false && devices.current.title == "Phone A")

        // Remembered, also while it is away. Another phone of the same model isn't taken for it.
        devices = self.devices([mine, work])
        #expect(devices.all[1].title == "Phone A" && devices.current === devices.all[1])
        devices.update(plugged: ["A", "C"])
        #expect(devices.all.count == 3 && devices.all[1].cable.serial == "A")
        await devices.all[2].check()
        devices.update(plugged: ["A", "C"])
        #expect(devices.question?.candidates.map(\.id) == [devices.all[0].id])
        await devices.answer(nil)
        devices.update(plugged: ["A", "C"])
        #expect(devices.question == nil && devices.shown.count == 3)
    }

    @Test func readsLinksSavedBeforeThereWereSeveral() throws {
        #expect(Keychain.decode(try JSONEncoder().encode(mine)) == [mine])
        #expect(Keychain.decode(try JSONEncoder().encode([mine, work])) == [mine, work])
        #expect(Keychain.decode(Data("?".utf8)) == nil)
    }
}

private extension AppModel {
    func followDetailsOnce() async {
        let work = Task { await followDetails() }
        for _ in 0..<200 where details == nil { try? await Task.sleep(for: .milliseconds(10)) }
        work.cancel()
    }
}
