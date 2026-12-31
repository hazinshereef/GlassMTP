import Foundation
import Observation
import Security
import UserNotifications

struct PhoneNotification: Decodable, Identifiable, Equatable {
    var id: String, app: String, title: String, text: String, time: Double
    var canReply: Bool, canDismiss: Bool
    /// Its buttons. Nil for a phone app from before these could be pressed.
    var actions: [String]? = nil
}

struct Conversation: Decodable, Identifiable, Equatable {
    var thread: Int64, address: String, name: String, text: String, time: Double, unread: Int
    /// The SIM of the newest message. Nil for a phone app from before SIMs could be chosen.
    var sim: Sim.ID? = nil
    var id: Int64 { thread }
}

/// A SIM card that is on in the phone.
struct Sim: Decodable, Identifiable, Equatable {
    var id: Int, slot: Int, name: String, carrier: String, hasService: Bool
    /// Signal from 0 to 4.
    var level: Int
    /// Such as "5G", or empty.
    var network: String
    var roaming: Bool
    /// Sends text messages unless another is chosen.
    var isDefault: Bool

    var title: String { "SIM \(slot)" }
    /// The name given to it on the phone.
    var label: String { name.isEmpty ? carrier : name }
    var status: String { hasService ? [label, network, roaming ? "Roaming" : ""].filter { !$0.isEmpty }.joined(separator: " · ") : "No service" }
}

struct TextMessage: Decodable, Identifiable, Equatable {
    var id: Int64, text: String, time: Double, mine: Bool, failed: Bool
}

struct Contact: Decodable, Identifiable, Equatable {
    struct Way: Decodable, Hashable {
        var label: String, value: String
        /// Contacts are only data: nothing in one may add recipients or text to the email.
        var mail: URL? { value.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "@.-_"))).flatMap { URL(string: "mailto:" + $0) } }
    }
    var id: Int64, name: String, phones: [Way], emails: [Way]

    func matches(_ search: String) -> Bool {
        let digits = PhoneNumber.digits(search)
        return search.isEmpty || name.localizedStandardContains(search) || emails.contains { $0.value.localizedStandardContains(search) }
            || (!digits.isEmpty && !search.contains(where: \.isLetter) && phones.contains { PhoneNumber.digits($0.value).contains(digits) })
    }
}

/// A contact's number that a new message can go to.
struct Recipient: Identifiable, Equatable {
    var contact: Contact, phone: Contact.Way
    var id: String { "\(contact.id) \(phone.value)" }

    /// Names with a word that starts with the search come first.
    static func matching(_ search: String, in contacts: [Contact]) -> [Recipient] {
        func startsWord(_ contact: Contact) -> Bool {
            contact.name.split(separator: " ").contains { $0.range(of: search, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil }
        }
        let found = contacts.filter { $0.matches(search) }
        return (found.filter(startsWord) + found.filter { !startsWord($0) }).flatMap { contact in
            // The same number is often saved twice, with and without the country code.
            contact.phones.reduce(into: [Contact.Way]()) { kept, phone in
                if !kept.contains(where: { PhoneNumber.isSame($0.value, phone.value) }) { kept.append(phone) }
            }.map { Recipient(contact: contact, phone: $0) }
        }
    }
}

enum PhoneNumber {
    /// Whether a message can be sent to it, unlike to a name.
    static func isNumber(_ text: String) -> Bool { !digits(text).isEmpty && !text.contains(where: \.isLetter) }
    static func digits(_ number: String) -> String { number.filter { $0.isASCII && $0.isNumber } }

    /// Whether two ways of writing a number, such as with and without the country code, are the same.
    static func isSame(_ a: String, _ b: String) -> Bool {
        let (x, y) = (digits(a), digits(b))
        guard min(x.count, y.count) >= 8, !(a + b).contains(where: \.isLetter) else { return a == b }
        return x.suffix(9) == y.suffix(9)
    }
}

extension Date {
    /// Android counts in milliseconds.
    init(phone time: Double) { self.init(timeIntervalSince1970: time / 1000) }
}

/// Notifications and text messages from the phone app, while it is linked and nearby.
@MainActor @Observable final class Companion {
    struct Allowed: Decodable, Equatable { var files = false, notifications = false, messages = false
        /// Nil for a phone app from before there was a Contacts page.
        var contacts: Bool?
        /// Nil for a phone app from before messages could be marked as read.
        var editMessages: Bool?
        var editContacts: Bool?
        /// Nil for a phone app from before it reported SIMs.
        var sims: Bool?
        /// Whether it may turn Wireless debugging on and off. Nil for a phone app that can't.
        var wifiDebugging: Bool?
    }

    /// A phone number or email address to add (`old` is empty), change or remove (`new` is empty).
    struct Change: Equatable { var old: String, new: String }

    private(set) var isLinked: Bool
    private(set) var isConnected = false
    private(set) var allowed = Allowed()
    private(set) var notifications: [PhoneNotification] = []
    private(set) var conversations: [Conversation] = []
    private(set) var messages: [TextMessage] = []
    private(set) var hasMore = false
    private(set) var contacts: [Contact] = []
    private(set) var sims: [Sim] = []
    var unread: [Conversation] { conversations.filter { $0.unread > 0 } }
    /// Conversations that the phone couldn't mark as read.
    private(set) var stillUnread: Set<Conversation.ID> = []
    /// The number a new message is being written to.
    var composing: String?
    var thread: Conversation.ID? {
        didSet { if thread != oldValue { (messages, hasMore, limit) = ([], false, 200); loadMessages() } }
    }
    /// The window for linking a phone is open.
    var showsLinking = false
    /// Something the user should hear about.
    var problem: String?
    /// The phone's name on notifications, when there are several phones.
    @ObservationIgnored var label: String?
    /// Nil unless linked.
    var phoneID: String? { isLinked ? finder.phone?.id.map { String(format: "%02x", $0) }.joined() : nil }

    /// Where to look for the phone. Shared with the file connection.
    @ObservationIgnored let finder = PhoneFinder()
    @ObservationIgnored private let connect: @Sendable () throws -> SecureLink
    @ObservationIgnored private var link: SecureLink?
    @ObservationIgnored private var limit = 200
    /// Whether a link from before the phone's certificate was kept may still be completed.
    @ObservationIgnored private var canComplete: Bool
    @ObservationIgnored private var isCaughtUp = false

    init(phone: LinkedPhone? = nil, connect: (@Sendable () throws -> SecureLink)? = nil) {
        isLinked = phone != nil
        finder.phone = phone
        canComplete = connect == nil
        self.connect = connect ?? { [finder] in try finder.open(.events) }
    }

    // MARK: Linking

    func pair(_ typed: String) async throws {
        guard let code = LinkedPhone.code(typed) else { throw LinkError.badCode }
        finder.start()
        let name = Host.current().localizedName ?? "Mac", finder = finder
        let phone = try await Task.detached {
            // Finding the phone takes a moment, and macOS may first ask whether GlassMTP may use the local network.
            for attempt in 0..<8 {
                do { return try finder.pair(code, name: name) } catch is SecureLink.NotLinked { throw LinkError.wrongCode } catch is SecureLink.Declined {
                    throw LinkError.declined
                } catch {
                    if attempt < 7 { try await Task.sleep(for: .seconds(1)) }
                }
            }
            throw LinkError.notFound
        }.value
        try use(phone)
    }

    /// A code on this Mac's screen, and when the next one replaces it.
    struct ShownCode: Equatable { var text: String, ends: Date }

    /// Shows changing QR codes until a phone has scanned one. Returns false if none did before time ran out.
    func waitForScan(show: (ShownCode?) -> Void) async throws -> Bool {
        finder.start()
        let name = Host.current().localizedName ?? "Mac", finder = finder
        let phone = try await Self.showCodes(show: show) { code in
            // Until the phone has scanned it, it doesn't know the code either.
            try? await Task.detached { try finder.pair(LinkedPhone(oneTime: code), name: name) }.value
        }
        guard let phone else { return false }
        try use(phone)
        return true
    }

    /// A replaced code still works for `grace` seconds, for a phone that scanned it just before.
    static func showCodes(life: Double = 60, count: Int = 5, grace: Double = 15, pause: Double = 1,
                          show: (ShownCode?) -> Void, pair: (String) async -> LinkedPhone?) async throws -> LinkedPhone? {
        var last: String?
        for round in 0...count {
            // The extra round only waits for a phone that scanned the last code.
            let code = round < count ? LinkedPhone.newCode() : nil, start = Date.now
            let ends = start + (code == nil ? grace : life)
            show(code.map { ShownCode(text: $0, ends: ends) })
            while Date.now < ends {
                if let code, let phone = await pair(code) { return phone }
                if let last, Date.now < start + grace, let phone = await pair(last) { return phone }
                try await Task.sleep(for: .seconds(pause))
            }
            last = code
        }
        return nil
    }

    private func use(_ phone: LinkedPhone) throws {
        // Linking again replaces the old link.
        let old = finder.phone
        try Keychain.change { phones in phones.removeAll { $0.id == old?.id }; phones.append(phone) }
        finder.phone = phone
        isLinked = true
    }

    func unlink() {
        // The simulated phone isn't in the keychain, and must not remove the real one.
        if let phone = finder.phone {
            do { try Keychain.change { $0.removeAll { $0.id == phone.id } } } catch { return problem = error.localizedDescription }
        }
        finder.phone = nil
        isLinked = false
        link?.close()
    }

    enum LinkError: LocalizedError {
        case badCode, wrongCode, declined, notFound, keychain(OSStatus)
        var errorDescription: String? {
            switch self {
            case .badCode: "The code has 16 letters and numbers."
            case .wrongCode: "The phone didn't accept this code. Codes work once, for five minutes. Tap Type a code instead on the phone for a new one."
            case .declined: "The link wasn't confirmed on the phone. Get a new code there and try again."
            case .notFound: "Your phone wasn't found. Check that both are on the same Wi-Fi, or that this Mac has joined the phone's hotspot. In System Settings, Privacy & Security, Local Network, GlassMTP must be on."
            case .keychain(let code): "The link couldn't be saved in your keychain (\(code))."
            }
        }
    }

    // MARK: Connection

    /// Stays connected whenever the phone is linked and nearby.
    func run() async {
        while !Task.isCancelled {
            if finder.phone != nil {
                finder.start()
                if let link = try? await Task.detached(operation: { [connect] in try connect() }).value { await follow(link) }
            }
            try? await Task.sleep(for: .seconds(isLinked ? 4 : 1))
        }
        link?.close()
    }

    /// Keeps the phone's certificate, so that from now on nobody else is even greeted.
    private func complete(_ link: SecureLink) {
        guard canComplete, var phone = finder.phone, phone.certificate == nil else { return }
        // Only once, because macOS may ask the user each time.
        canComplete = false
        phone.certificate = link.certificate
        finder.phone = phone
        try? Keychain.change { phones in for index in phones.indices where phones[index].id == phone.id { phones[index] = phone } }
    }

    private func follow(_ link: SecureLink) async {
        complete(link)
        self.link = link
        let ping = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                if !Task.isCancelled { post(["type": "ping"]) }
            }
        }
        for await line in Self.lines(link) { receive(line) }
        ping.cancel()
        link.close()
        self.link = nil
        (isConnected, isCaughtUp, allowed) = (false, false, Allowed())
        (notifications, conversations, messages, contacts, sims, stillUnread) = ([], [], [], [], [], [])
    }

    private nonisolated static func lines(_ link: SecureLink) -> AsyncStream<Data> {
        AsyncStream { continuation in
            continuation.onTermination = { _ in link.close() }
            // Reading blocks, so it gets a thread of its own.
            Thread.detachNewThread {
                var buffer = Data()
                while let more = try? link.read(max: 1 << 16, timeout: 150), buffer.count < 1 << 26 {
                    // What was there already has no line end.
                    var start = 0, unread = buffer.count
                    buffer += more
                    while let end = buffer[unread...].firstIndex(of: 10) {
                        continuation.yield(Data(buffer[start..<end]))
                        (start, unread) = (end + 1, end + 1)
                    }
                    if start > 0 { buffer = Data(buffer[start...]) }
                }
                continuation.finish()
            }
        }
    }

    @discardableResult private func post(_ request: [String: Any]) -> Bool {
        guard let link, isConnected, let line = try? JSONSerialization.data(withJSONObject: request, options: .sortedKeys) else { return false }
        link.post(line + Data([10]))
        return true
    }

    private func receive(_ line: Data) {
        struct Kind: Decodable { var type: String, id: String?, text: String?, thread: Int64? }
        struct Conversations: Decodable { var list: [Conversation] }
        struct Contacts: Decodable { var list: [Contact] }
        struct Sims: Decodable { var list: [Sim] }
        struct Messages: Decodable { var thread: Int64, list: [TextMessage], more: Bool }
        func read<T: Decodable>(_ type: T.Type) -> T? { try? JSONDecoder().decode(type, from: line) }
        guard let event = read(Kind.self) else { return }
        switch event.type {
        case "hello":
            isConnected = true
            allowed = read(Allowed.self) ?? Allowed()
            loadConversations()
            loadContacts()
        case "ready": isCaughtUp = true
        case "notification":
            guard let new = read(PhoneNotification.self) else { return }
            // Android reports the same notification again when anything about it changes.
            let isNews = !notifications.contains { $0.id == new.id && $0.title == new.title && $0.text == new.text }
            notifications.removeAll { $0.id == new.id }
            notifications.insert(new, at: notifications.firstIndex { $0.time <= new.time } ?? notifications.endIndex)
            if isCaughtUp, isNews { showOnMac(new) }
        case "removed":
            notifications.removeAll { $0.id == event.id }
            if let id = event.id, UserDefaults.standard.bool(forKey: Self.showsOnMac) {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [onMac(id)])
            }
        case "conversations": conversations = read(Conversations.self)?.list ?? []
        case "contacts": contacts = (read(Contacts.self)?.list ?? []).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case "sims": sims = (read(Sims.self)?.list ?? []).sorted { $0.slot < $1.slot }
        case "messages":
            if let loaded = read(Messages.self), loaded.thread == thread { (messages, hasMore) = (loaded.list, loaded.more) }
        case "messagesChanged": loadConversations(); loadMessages()
        case "readFailed": if let thread = event.thread { stillUnread.insert(thread) }
        case "error": problem = event.text
        default: break
        }
    }

    // MARK: Requests

    /// False if the phone can't do it, so that nobody waits for it.
    @discardableResult func setWiFiDebugging(_ isOn: Bool) -> Bool { allowed.wifiDebugging == true && post(["type": "wifiDebugging", "isOn": isOn]) }
    /// Asks what is allowed now.
    func askAllowed() { post(["type": "hello"]) }

    private func loadConversations() { if allowed.messages { post(["type": "conversations"]) } }
    func loadContacts() { if allowed.contacts == true { post(["type": "contacts"]) } }
    private func loadMessages() { if let thread { post(["type": "messages", "thread": thread, "limit": limit]) } }
    func loadEarlier() { limit += 400; loadMessages() }

    /// Opens the conversation with this number, or starts one.
    func compose(to number: String) {
        thread = conversations.first { PhoneNumber.isSame($0.address, number) }?.id
        composing = thread == nil ? number : nil
    }

    /// Marks the open conversation as read, here and on the phone.
    func markRead() {
        guard allowed.editMessages != nil, let index = conversations.firstIndex(where: { $0.id == thread }), conversations[index].unread > 0,
              post(["type": "read", "thread": conversations[index].thread]) else { return }
        conversations[index].unread = 0
        stillUnread.remove(conversations[index].id)
    }

    /// Without a message, deletes the whole conversation.
    func delete(_ message: TextMessage?, in thread: Conversation.ID) { post(["type": "deleteMessages", "thread": thread, "message": message?.id ?? 0]) }

    /// Without a contact, adds a new one. False if the phone isn't connected.
    func save(_ contact: Contact?, name: String, phones: [Change], emails: [Change]) -> Bool {
        func list(_ changes: [Change]) -> [[String: String]] { changes.map { ["old": $0.old, "new": $0.new] } }
        return post(["type": "saveContact", "id": contact?.id ?? 0, "was": contact?.name ?? "", "name": name, "phones": list(phones), "emails": list(emails)])
    }
    func delete(_ contact: Contact) { post(["type": "deleteContact", "id": contact.id, "was": contact.name]) }

    /// The picked SIM, or else the one last used in this conversation, or else the phone's usual one.
    func sim(picked: Sim.ID?, for conversation: Conversation?) -> Sim? {
        [picked, conversation?.sim].lazy.compactMap { id in self.sims.first { $0.id == id } }.first ?? sims.first(where: \.isDefault) ?? sims.first
    }

    /// False if the phone isn't connected, so that what was typed can be kept.
    func send(_ text: String, to number: String, from sim: Sim? = nil) -> Bool {
        post(["type": "send", "to": number, "text": text].merging(sim.map { ["sim": $0.id] } ?? [:]) { $1 })
    }
    func reply(_ text: String, to notification: PhoneNotification) -> Bool { post(["type": "reply", "id": notification.id, "text": text]) }
    func press(_ action: String, on notification: PhoneNotification) { post(["type": "press", "id": notification.id, "action": action]) }
    func snooze(_ notification: PhoneNotification, minutes: Int) { post(["type": "snooze", "id": notification.id, "minutes": minutes]) }
    func dismissAll() { post(["type": "dismissAll"]) }
    func dismiss(_ notification: PhoneNotification) { post(["type": "dismiss", "id": notification.id]) }

    // MARK: Notifications on the Mac

    static let showsOnMac = "showsPhoneNotifications"

    func allowOnMac() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    /// Two phones may use the same id.
    private func onMac(_ id: String) -> String { (phoneID ?? "") + " " + id }

    private func showOnMac(_ notification: PhoneNotification) {
        guard UserDefaults.standard.bool(forKey: Self.showsOnMac) else { return }
        let content = UNMutableNotificationContent()
        content.title = notification.title.isEmpty ? notification.app : notification.title
        content.subtitle = [content.title == notification.app ? nil : notification.app, label].compactMap(\.self).joined(separator: " · ")
        content.body = notification.text
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: onMac(notification.id), content: content, trigger: nil))
    }

    #if DEBUG
    static func demo() -> Companion {
        let demo = Companion()
        let now = Date.now.timeIntervalSince1970 * 1000
        (demo.isLinked, demo.isConnected, demo.allowed) = (true, true, Allowed(files: true, notifications: true, messages: true, contacts: true, editMessages: true, editContacts: true, sims: true))
        demo.notifications = [
            .init(id: "1", app: "Chat", title: "Sam", text: "Are we still on for lunch?", time: now - 60_000, canReply: true, canDismiss: true, actions: ["Mark as read", "Mute"]),
            .init(id: "2", app: "Calendar", title: "Team meeting", text: "In 30 minutes", time: now - 600_000, canReply: false, canDismiss: true, actions: []),
        ]
        demo.conversations = [
            .init(thread: 1, address: "+15550100", name: "Alex Example", text: "See you there!", time: now - 120_000, unread: 1),
            .init(thread: 2, address: "+15550101", name: "+15550101", text: "Your parcel has arrived.", time: now - 90_000_000, unread: 0, sim: 2),
            .init(thread: 3, address: "MYBANK", name: "MYBANK", text: "Your login code is 482913.", time: now - 260_000_000, unread: 2),
        ]
        demo.sims = [
            .init(id: 1, slot: 1, name: "Personal", carrier: "Carrier A", hasService: true, level: 3, network: "5G", roaming: false, isDefault: true),
            .init(id: 2, slot: 2, name: "Work", carrier: "Carrier B", hasService: true, level: 1, network: "4G", roaming: false, isDefault: false),
        ]
        demo.contacts = [
            .init(id: 1, name: "Alex Example", phones: [.init(label: "Mobile", value: "+1 555 0100")], emails: [.init(label: "Home", value: "alex@example.com")]),
            .init(id: 2, name: "Sam Sample", phones: [.init(label: "Mobile", value: "+1 555 0177"), .init(label: "Work", value: "+1 555 0178")], emails: []),
        ]
        demo.thread = 1
        demo.messages = [
            .init(id: 4, text: "Here's the place: example.com/map", time: now - 90_000_000, mine: false, failed: false),
            .init(id: 5, text: "Looks great", time: now - 89_900_000, mine: true, failed: false),
            .init(id: 6, text: "I'm in", time: now - 89_880_000, mine: true, failed: true),
            .init(id: 7, text: "The door code is 482913", time: now - 420_000, mine: false, failed: false),
            .init(id: 1, text: "Hi! Want to join us on Friday?", time: now - 400_000, mine: false, failed: false),
            .init(id: 2, text: "Yes, what time?", time: now - 300_000, mine: true, failed: false),
            .init(id: 3, text: "Around seven. See you there!", time: now - 120_000, mine: false, failed: false),
        ]
        return demo
    }
    #endif
}

/// Keeps the secrets of all links in the login keychain, as one item so that macOS asks only once.
enum Keychain {
    private static var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "GlassMTP phone link", kSecAttrAccount: "phone"]
    }

    static func load() throws -> [LinkedPhone] {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(item.merging([kSecReturnData: true]) { $1 } as CFDictionary, &found)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = found as? Data, let phones = decode(data) else {
            throw Companion.LinkError.keychain(status == errSecSuccess ? errSecDecode : status)
        }
        return phones
    }

    /// Before there could be several phones, only one was saved.
    static func decode(_ data: Data) -> [LinkedPhone]? {
        (try? JSONDecoder().decode([LinkedPhone].self, from: data)) ?? (try? JSONDecoder().decode(LinkedPhone.self, from: data)).map { [$0] }
    }

    /// Throws instead of losing the other links when they can't be read.
    static func change(_ body: (inout [LinkedPhone]) -> Void) throws {
        var phones = try load()
        body(&phones)
        let data = [kSecValueData: try JSONEncoder().encode(phones)]
        var status = SecItemUpdate(item as CFDictionary, data as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(item.merging(data) { $1 } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw Companion.LinkError.keychain(status) }
    }
}
