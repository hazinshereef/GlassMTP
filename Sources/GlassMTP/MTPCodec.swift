import Foundation

enum PhoneError: LocalizedError, Equatable {
    case notFound, busy, heldByMacOS, locked, disconnected, stale, notAllowed
    case response(UInt16)
    case malformed(String)

    /// Both sides may disagree about where they are in the conversation.
    var breaksConversation: Bool {
        switch self {
        case .disconnected, .malformed: true
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .notFound: "No phone found."
        case .busy: "Another app is using the phone. Quit OpenMTP, Image Capture or Android File Transfer, then reconnect the cable."
        case .heldByMacOS: "macOS is holding the phone so Photos and Image Capture can import from it. GlassMTP can take over. Those apps won't see the phone until you quit GlassMTP and reconnect the cable."
        case .locked: "The phone is locked or only charging. Unlock it. If your files don't come back, tap the USB notification on the phone and choose File transfer."
        case .notAllowed: "Open GlassMTP Link on your phone and turn on Files."
        case .disconnected: "The connection to the phone was lost."
        case .stale: "The phone was reconnected since this was listed. Copy it again."
        case .response(0x200C): "The phone's storage is full."
        case .response(0x200D), .response(0x200E), .response(0x200F): "The phone doesn't allow changes to this item."
        case .response(0x2009): "This item is no longer on the phone."
        case .response(0x2013): "The phone's storage isn't available. Unlock the phone and try again."
        case .response(0x2019): "The phone is busy. Try again in a moment."
        case .response(let code): "The phone refused the request (code 0x\(String(code, radix: 16)))."
        case .malformed(let what): "The phone sent an unexpected reply (\(what))."
        }
    }
}

enum Op: UInt16 {
    case getDeviceInfo = 0x1001, openSession, closeSession, getStorageIDs, getStorageInfo
    case getObjectHandles = 0x1007, getObjectInfo, getObject, getThumb, deleteObject, sendObjectInfo, sendObject
    case getDevicePropValue = 0x1015
    case getPartialObject = 0x101B
    case getPartialObject64 = 0x95C1
    case getObjectPropValue = 0x9803, setObjectPropValue, getObjectPropList
}

enum Prop {
    static let storage: UInt16 = 0xDC01, format: UInt16 = 0xDC02, size: UInt16 = 0xDC04
    static let fileName: UInt16 = 0xDC07, modified: UInt16 = 0xDC09
    /// Properties of the phone itself.
    static let battery: UInt16 = 0x5001, phoneName: UInt16 = 0xD402
}

/// Little-endian reader. Every read is bounds-checked because the bytes come from the device.
struct ByteReader {
    private let bytes: [UInt8]
    private var at = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    mutating func skip(_ count: Int) throws {
        guard count >= 0, count <= bytes.count - at else { throw PhoneError.malformed("truncated data") }
        at += count
    }

    mutating func int<T: FixedWidthInteger & UnsignedInteger>(_: T.Type = T.self) throws -> T {
        let start = at
        try skip(MemoryLayout<T>.size)
        return bytes[start..<at].reversed().reduce(T(0)) { ($0 << 8) | T($1) }
    }

    mutating func string() throws -> String {
        let count = Int(try int(UInt8.self))
        var units: [UInt16] = []
        for _ in 0..<count { units.append(try int()) }
        if units.last == 0 { units.removeLast() }
        return String(decoding: units, as: UTF16.self)
    }

    mutating func array<T: FixedWidthInteger & UnsignedInteger>(_: T.Type = T.self) throws -> [T] {
        let count = Int(try int(UInt32.self))
        guard count <= (bytes.count - at) / MemoryLayout<T>.size else { throw PhoneError.malformed("bad list length") }
        return try (0..<count).map { _ in try int() }
    }

    /// A property value of the given MTP data type: an integer, a string, or nil for types we don't use.
    mutating func value(type: UInt16) throws -> (number: UInt64?, text: String?) {
        switch type {
        case 1, 2: return (UInt64(try int(UInt8.self)), nil)
        case 3, 4: return (UInt64(try int(UInt16.self)), nil)
        case 5, 6: return (UInt64(try int(UInt32.self)), nil)
        case 7, 8: return (try int(UInt64.self), nil)
        case 9, 10: try skip(16); return (nil, nil)
        case 0xFFFF: return (nil, try string())
        case 0x4001...0x400A:
            let width = 1 << ((Int(type & 0xFF) - 1) / 2)
            let count = Int(try int(UInt32.self))
            try skip(count * width)
            return (nil, nil)
        default: throw PhoneError.malformed("unknown data type")
        }
    }
}

extension Data {
    mutating func put<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    mutating func put(string: String) {
        guard !string.isEmpty else { return append(0) }
        let units = Array(string.utf16.prefix(254)) + [0]
        append(UInt8(units.count))
        units.forEach { put($0) }
    }

    static func container(type: UInt16, code: UInt16, transaction: UInt32, length: UInt32? = nil, payload: Data = Data()) -> Data {
        var data = Data()
        data.put(length ?? UInt32(12 + payload.count))
        data.put(type)
        data.put(code)
        data.put(transaction)
        data.append(payload)
        return data
    }
}

enum MTPDate {
    static func parse(_ text: String) -> Date? {
        // By hand, because a formatter took a fifth of the time to open a big folder.
        let digits = Array(text.utf8.prefix(15))
        guard digits.count == 15, digits[8] == UInt8(ascii: "T") else { return nil }
        func number(_ range: Range<Int>) -> Int? { Int(String(decoding: digits[range], as: UTF8.self)) }
        guard let year = number(0..<4), let month = number(4..<6), let day = number(6..<8),
              let hour = number(9..<11), let minute = number(11..<13), let second = number(13..<15) else { return nil }
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))
    }

    private static let calendar = Calendar(identifier: .gregorian)

    static func format(_ date: Date) -> String { formatter().string(from: date) }

    private static func formatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        return formatter
    }
}
