import SwiftUI

extension Conversation {
    /// A bank or shop that sends under a name instead of a number.
    var isBusiness: Bool { address.contains(where: \.isLetter) }

    func matches(_ search: String) -> Bool {
        let digits = PhoneNumber.digits(search)
        return search.isEmpty || name.localizedStandardContains(search) || text.localizedStandardContains(search) || address.localizedStandardContains(search)
            || (PhoneNumber.isNumber(search) && PhoneNumber.digits(address).contains(digits))
    }
}

/// A message and its place among those around it.
struct MessageRow: Identifiable {
    let message: TextMessage
    /// The first of its day, which gets a heading.
    var startsDay = true
    /// Messages of one side that follow each other closely share one time.
    var endsGroup = true
    var id: TextMessage.ID { message.id }
    var date: Date { Date(phone: message.time) }

    static func rows(_ messages: [TextMessage], calendar: Calendar = .current) -> [MessageRow] {
        var rows: [MessageRow] = []
        for message in messages {
            var row = MessageRow(message: message)
            if let last = rows.last {
                row.startsDay = !calendar.isDate(last.date, inSameDayAs: row.date)
                rows[rows.count - 1].endsGroup = row.startsDay || last.message.mine != message.mine || abs(message.time - last.message.time) > 300_000
            }
            rows.append(row)
        }
        return rows
    }
}

enum MessageText {
    /// The login or door code in a message, if it says that it has one.
    static func code(in text: String) -> String? {
        let words = text.matches(of: /(?i)\b(code|otp|passcode|pin|password)\b|رمز/).map(\.range)
        guard !words.isEmpty else { return nil }
        var best: (code: String, distance: Int)?
        for number in text.matches(of: /\d{4,8}(?![\p{L}\d\/*_\-]|[.,:]\d)/).map(\.range) {
            let before = text[..<number.lowerBound]
            // Not a part of a longer number, an amount, a date or a link, and not a card.
            if let last = before.last, last.isLetter || last.isNumber || ".,/+#*=_-".contains(last) { continue }
            if before.suffix(20).contains(/(?i)\b(ending|ends|card|account|aed|usd|inr|eur|rs)\P{L}*((in|with|no|number)\P{L}*)?$/) { continue }
            for word in words {
                let distance = word.upperBound <= number.lowerBound
                    ? text.distance(from: word.upperBound, to: number.lowerBound) : text.distance(from: number.upperBound, to: word.lowerBound)
                if distance <= 40, distance < best?.distance ?? .max { best = (String(text[number]), distance) }
            }
        }
        return best?.code
    }

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// The text with its web addresses clickable. They stay readable in full, so that a scam can be recognised.
    static func linked(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        for match in detector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? [] {
            guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased()), let range = Range(match.range, in: text),
                  let start = AttributedString.Index(range.lowerBound, within: result), let end = AttributedString.Index(range.upperBound, within: result) else { continue }
            result[start..<end].link = url
            result[start..<end].underlineStyle = .single
        }
        return result
    }

    /// "14:02", "Yesterday", "Mon" or "3 Mar", as short as it can be told apart.
    static func short(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        return switch days {
        case ...0: date.formatted(date: .omitted, time: .shortened)
        case 1: "Yesterday"
        case 2...6: date.formatted(.dateTime.weekday(.abbreviated))
        default: calendar.isDate(date, equalTo: now, toGranularity: .year) ? date.formatted(.dateTime.day().month(.abbreviated)) : date.formatted(.dateTime.day().month(.abbreviated).year())
        }
    }

    static func day(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
        return calendar.isDate(date, equalTo: now, toGranularity: .year) ? date.formatted(.dateTime.weekday(.wide).day().month(.wide)) : date.formatted(.dateTime.day().month(.wide).year())
    }
}

/// Copies the code from a message.
struct CodeButton: View {
    let code: String
    @State private var copies = 0

    var body: some View {
        Button(copies > 0 ? "Copied" : "Copy \(code)", systemImage: copies > 0 ? "checkmark" : "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
            copies += 1
        }
        .quietButton().controlSize(.small)
        .task(id: copies) {
            guard copies > 0, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            copies = 0
        }
    }
}
