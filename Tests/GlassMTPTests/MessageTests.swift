import Foundation
import Testing
@testable import GlassMTP

@Suite struct MessageTests {
    @Test(arguments: [
        ("Your login code is 482913.", "482913"), ("482913 is your OTP. Do not share it.", "482913"), ("رمز التحقق 7741", "7741"),
        ("AED 5000 paid with card ending 1234. Your OTP is 99812", "99812"),
        ("Purchase of AED 5000 with card ending 1234. Never share your PIN.", nil),
        ("Call 0501234567 for your code", nil), ("Meet at 1830", nil), ("Use code at example.com/123456", nil), ("Your code expires 12/2026", nil),
    ] as [(String, String?)])
    func findsCodes(text: String, code: String?) { #expect(MessageText.code(in: text) == code) }

    @Test func groupsMessages() {
        let day = Calendar.current.startOfDay(for: .now).timeIntervalSince1970 * 1000, minute = 60_000.0
        func message(_ id: Int64, _ time: Double, _ mine: Bool) -> TextMessage { .init(id: id, text: "", time: day + time * minute, mine: mine, failed: false) }
        let rows = MessageRow.rows([message(1, -1, false), message(2, 1, false), message(3, 3, false), message(4, 4, true), message(5, 30, true)])
        #expect(rows.map(\.startsDay) == [true, true, false, false, false])
        #expect(rows.map(\.endsGroup) == [true, false, true, true, true])
    }

    @Test func linksOnlyWebAddresses() {
        func links(_ text: String) -> [URL] { MessageText.linked(text).runs.compactMap(\.link) }
        #expect(links("See 😀 https://example.com/a and mail me@example.com") == [URL(string: "https://example.com/a")!])
        #expect(String(MessageText.linked("See example.com").characters) == "See example.com")
    }

    @Test func searchesConversations() {
        let chat = Conversation(thread: 1, address: "+971 50 123 4567", name: "Alex", text: "See you", time: 0, unread: 0)
        #expect(["", "ale", "501234", "see"].allSatisfy(chat.matches))
        #expect(!chat.matches("Sam") && !chat.matches("999") && !chat.isBusiness)
    }
}
