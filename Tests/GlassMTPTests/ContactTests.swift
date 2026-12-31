import Foundation
import Testing
@testable import GlassMTP

@MainActor @Suite struct ContactTests {
    let sam = Contact(id: 1, name: "Sam van Sample", phones: [.init(label: "Mobile", value: "+971 50 555 0100")], emails: [.init(label: "Work", value: "sam@example.com")])

    @Test func findsByNameNumberAndEmail() {
        for search in ["", "sample", "50555", "(050) 555-0100".replacingOccurrences(of: "(0", with: "("), "SAM@"] { #expect(sam.matches(search), "\(search)") }
        for search in ["alex", "999", "sam50"] { #expect(!sam.matches(search), "\(search)") }
        #expect(Avatar.initials(sam.name) == "SS" && Avatar.initials("+1 555") == "#")
    }

    @Test func recognisesTheSameNumber() {
        #expect(PhoneNumber.isSame("+971 50 555 0100", "050-555-0100"))
        #expect(!PhoneNumber.isSame("+971505550100", "+971505550101"))
        #expect(!PhoneNumber.isSame("1234", "91234"))
        #expect(!PhoneNumber.isSame("BANK12345678", "SHOP12345678"))
    }

    @Test func messageButtonOpensTheRightConversation() {
        let companion = Companion.demo()
        companion.compose(to: "+1 (555) 0101")
        #expect(companion.thread == 2 && companion.composing == nil)
        companion.compose(to: "+1 555 0177")
        #expect(companion.thread == nil && companion.composing == "+1 555 0177")
    }

    @Test func suggestsNumbersForANewMessage() {
        let khalid = Contact(id: 2, name: "Khalid Asam", phones: [.init(label: "Mobile", value: "+971 50 555 0111"), .init(label: "Mobile", value: "0505550111"), .init(label: "Work", value: "+971 4 555 0112")], emails: [])
        let none = Contact(id: 3, name: "Sam Nophone", phones: [], emails: [])
        #expect(Recipient.matching("sam", in: [khalid, sam, none]).map(\.phone.value) == ["+971 50 555 0100", "+971 50 555 0111", "+971 4 555 0112"])
        #expect(Recipient.matching("", in: [khalid, sam]).count == 3)
        #expect(PhoneNumber.isNumber("+971 (50) 555-0100") && !PhoneNumber.isNumber("Sam 2") && !PhoneNumber.isNumber(""))
    }

    @Test func emailLinksCarryOnlyTheAddress() {
        #expect(sam.emails[0].mail?.absoluteString == "mailto:sam@example.com")
        #expect(Contact.Way(label: "", value: "a@b.example?bcc=x@y.example").mail?.query() == nil)
    }

    @Test func olderPhoneAppStillWorks() throws {
        let hello = #"{"type":"hello","files":true,"notifications":true,"messages":true}"#
        let allowed = try JSONDecoder().decode(Companion.Allowed.self, from: Data(hello.utf8))
        #expect(allowed.messages && allowed.contacts == nil && allowed.editMessages == nil && allowed.editContacts == nil && allowed.sims == nil)
    }
}
