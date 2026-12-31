import Foundation
import Observation
import Synchronization

/// Which plugged-in phone belongs to a device. Read by the thread that opens the cable.
final class Cable: Sendable {
    private let value: Mutex<String?>
    init(serial: String? = nil) { value = Mutex(serial) }
    var serial: String? {
        get { value.withLock { $0 } }
        set { value.withLock { $0 = newValue } }
    }
}

/// Every phone this Mac is linked to or plugged into, and the one on screen.
/// Each has an `AppModel` of its own, so all of them stay connected and keep copying.
@MainActor @Observable final class Devices {
    /// A plugged-in phone that may be one of the linked ones.
    struct Question { let plugged: AppModel, candidates: [AppModel] }
    private struct Known: Codable { var name: String, model: String }

    /// Set only by the demo outside of here.
    var all: [AppModel]
    private(set) var current: AppModel
    /// A phone that is being linked and isn't in the list yet.
    var adding: AppModel?
    private(set) var question: Question?
    private var plugged: Set<String> = []
    /// Phones not to ask about again until GlassMTP is opened the next time.
    @ObservationIgnored private var postponed: Set<String> = []
    @ObservationIgnored private let make: (LinkedPhone?) -> AppModel
    @ObservationIgnored private let scan: () -> [String]
    @ObservationIgnored private let store: UserDefaults
    /// The linked phone that a USB serial number belongs to, or empty if the user said it is another phone.
    @ObservationIgnored private var owners: [String: String] { didSet { store.set(owners, forKey: "cableOwners") } }
    /// Names of linked phones, for while they are away.
    @ObservationIgnored private var known: [String: Known] { didSet { store.set(try? JSONEncoder().encode(known), forKey: "knownPhones") } }

    init(phones: [LinkedPhone], store: UserDefaults = .standard, scan: @escaping () -> [String] = USBTransport.serials, make: @escaping (LinkedPhone?) -> AppModel) {
        (self.store, self.scan, self.make) = (store, scan, make)
        let owners = store.dictionary(forKey: "cableOwners") as? [String: String] ?? [:]
        let known = store.data(forKey: "knownPhones").flatMap { try? JSONDecoder().decode([String: Known].self, from: $0) } ?? [:]
        (self.owners, self.known) = (owners, known)
        let all = phones.isEmpty ? [make(nil)] : phones.map(make)
        for device in all {
            guard let id = device.companion.phoneID else { continue }
            device.cable.serial = owners.first { $0.value == id }?.key
            device.knownName = known[id]?.name
        }
        self.all = all
        let last = store.string(forKey: "currentPhone")
        current = all.first { $0.companion.phoneID != nil && $0.companion.phoneID == last } ?? all[0]
        labelNotifications()
    }

    /// Phones that were only plugged in disappear with the cable, unless they are on screen or being copied from.
    var shown: [AppModel] { all.filter { $0 === current || $0.companion.isLinked || isPlugged($0) || $0.isCopying } }

    private func isPlugged(_ device: AppModel) -> Bool { device.cable.serial.map(plugged.contains) ?? false }

    /// The phone on the cable, if it may be the linked one on screen. It says too little about itself while it is locked or only charging.
    var unknownOnCable: AppModel? {
        guard current.companion.isLinked, current.cable.serial == nil else { return nil }
        let unknown = all.filter { !$0.companion.isLinked && isPlugged($0) && !$0.isCopying }
        return unknown.count == 1 ? unknown[0] : nil
    }

    func useUnknownForCurrent() async {
        guard let unknownOnCable else { return }
        question = Question(plugged: unknownOnCable, candidates: [current])
        await answer(current)
    }

    func select(_ device: AppModel) {
        guard device !== current else { return }
        device.page = current.page
        current.mirror.leave(after: .zero)
        current = device
        store.set(device.companion.phoneID, forKey: "currentPhone")
    }

    /// A notification that was clicked on the Mac. Its id there starts with the phone's.
    func open(onMac id: String) {
        let parts = id.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, let device = all.first(where: { $0.companion.phoneID == parts[0] }) else { return }
        select(device)
        device.open(parts[1])
    }

    // MARK: Wi-Fi

    enum PairingProblem: Error { case wrongCode, notReached, otherPhone }

    /// Pairs the phone that shows a code, so that its screen also comes over Wi-Fi. It has to be the phone on screen.
    func pair(_ service: Adb.Service, code: String, with adb: Adb) async throws {
        let device = current
        do { try await adb.pair(service.address, code: code) } catch { throw PairingProblem.wrongCode }
        var serial = ""
        for _ in 0..<10 where serial.isEmpty {
            for found in (try? await adb.services()) ?? [] where !found.isPairing && found.host == service.host {
                // adb often connects by itself, and then calls the phone by its name.
                let own = try? await adb.devices().first { $0.isWireless && $0.state == .ready && $0.id.hasPrefix(found.name) }
                if own == nil { try? await adb.connect(found.address) }
                serial = (try? await adb.serial(of: own?.id ?? found.address)) ?? ""
            }
            if serial.isEmpty { try? await Task.sleep(for: .seconds(1)) }
        }
        guard !serial.isEmpty else { throw PairingProblem.notReached }
        guard serial == device.cable.serial ?? serial, !all.contains(where: { $0 !== device && $0.cable.serial == serial }) else { throw PairingProblem.otherPhone }
        if let id = device.companion.phoneID { owners[serial] = id }
        device.cable.serial = serial
    }

    // MARK: Cables

    func watch() async {
        while !Task.isCancelled {
            update(plugged: scan())
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func update(plugged serials: [String]) {
        if plugged != Set(serials) { plugged = Set(serials) }
        for serial in serials where !all.contains(where: { $0.cable.serial == serial }) {
            // At first there is one device that stands for whichever phone comes.
            let empty = all.first { !$0.companion.isLinked && $0.cable.serial == nil }, device = empty ?? make(nil)
            device.cable.serial = serial
            if empty == nil { all.append(device) }
            if current.info == nil, !current.companion.isConnected, !isPlugged(current) { select(device) }
        }
        for device in all { ask(about: device) }
    }

    /// Cable and Wi-Fi can't tell that they lead to the same phone, and guessing could mix two phones up.
    private func ask(about device: AppModel) {
        guard question == nil, adding == nil, !device.companion.isLinked, !device.isCopying, let info = device.info,
              let serial = device.cable.serial, owners[serial] == nil, !postponed.contains(serial) else { return }
        let candidates = all.filter { other in
            guard let id = other.companion.phoneID, other.cable.serial == nil, !other.isCopying else { return false }
            return known[id].map { $0.model == info.name } ?? true
        }
        if !candidates.isEmpty { question = Question(plugged: device, candidates: candidates) }
    }

    func askLater() {
        if let serial = question?.plugged.cable.serial { postponed.insert(serial) }
        question = nil
    }

    /// Nil if the plugged-in phone is none of the linked ones.
    func answer(_ phone: AppModel?) async {
        guard let device = question?.plugged, let serial = device.cable.serial else { return question = nil }
        owners[serial] = phone?.companion.phoneID ?? ""
        question = nil
        guard let phone else { return }
        all.removeAll { $0 === device }
        if current === device { select(phone) }
        // Only one can have the cable open at a time.
        device.cable.serial = nil
        await device.files.phone.disconnect()
        phone.hadPhone = true
        phone.cable.serial = serial
    }

    // MARK: Linking

    func add() {
        // The phone on the cable is the likely one, and it can be given the phone app.
        if let device = shown.first(where: { !$0.companion.isLinked && ($0.info != nil || $0.cable.serial == nil) }) {
            select(device)
            device.companion.showsLinking = true
        } else { adding = make(nil) }
    }

    /// `adding` has been linked.
    func added(_ device: AppModel) {
        all.append(device)
        select(device)
        linkChanged(device)
    }

    /// A phone was linked or unlinked.
    func linkChanged(_ device: AppModel) {
        let linked = Set(all.compactMap { $0.companion.phoneID })
        owners = owners.filter { $0.value.isEmpty || linked.contains($0.value) }
        known = known.filter { linked.contains($0.key) }
        if let id = device.companion.phoneID {
            if let serial = device.cable.serial { owners[serial] = id }
            if current === device { store.set(id, forKey: "currentPhone") }
            remember(device)
        } else {
            device.knownName = nil
            if !isPlugged(device) {
                device.cable.serial = nil
                if all.count > 1 { all.removeAll { $0 === device } }
                if current === device, let next = shown.first ?? all.first { select(next) }
            }
        }
        labelNotifications()
    }

    /// Keeps the name of a linked phone, for while it is away.
    func remember(_ device: AppModel) {
        guard let id = device.companion.phoneID, let info = device.info, let details = device.details else { return }
        known[id] = Known(name: details.name ?? info.name, model: info.name)
        device.knownName = known[id]?.name
        labelNotifications()
    }

    /// With several phones, notifications on the Mac say which one they are from.
    private func labelNotifications() {
        let linked = all.filter(\.companion.isLinked)
        for device in linked { device.companion.label = linked.count > 1 ? device.title : nil }
    }
}
