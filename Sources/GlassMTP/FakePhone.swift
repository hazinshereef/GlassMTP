#if DEBUG
import Foundation

/// An in-memory phone that answers MTP over simulated USB packets. Used by the tests and by demo mode.
final class FakePhone: Transport, @unchecked Sendable {
    struct Item { var parent: UInt32, name: String, folder: Bool, data: Data, date = "20260314T092653" }

    static let storage: UInt32 = 0x10001
    let maxPacket = 512
    var items: [UInt32: Item] = [:]
    var locked = false
    var unplugged = false
    /// Takes nothing until it is reset.
    var stuck = false
    /// Takes nothing until what it wants to send has been read.
    var undelivered = false
    var operations: [UInt16] = [0x1001, 0x1007, 0x95C1, 0x9804, 0x9805]
    var breaksFastListing = false
    /// How many whole-folder requests it is still too busy for.
    var busyListings = 0
    /// Answers with the number of an earlier request.
    var repliesLate = false
    var listsOnePropertyAtATime = false
    /// Sends everything when asked for folders only.
    var ignoresFormat = false
    /// Overrides the reported size of every file, to stand in for ones too big to hold in memory.
    var hugeSize: UInt64?
    var log: [UInt16] = []
    private(set) var cancelled = false
    private var nextHandle: UInt32 = 1
    private var outgoing: [Data] = []
    private var pending: (op: UInt16, params: [UInt32], transaction: UInt32)?
    private var incoming = Data()
    private var expecting = 0
    private var announced: UInt32 = 0

    var model = "Pixel Demo"
    var name = "Demo phone"

    @discardableResult
    func add(_ name: String, in parent: UInt32 = 0xFFFF_FFFF, folder: Bool = false, data: Data = Data()) -> UInt32 {
        defer { nextHandle += 1 }
        items[nextHandle] = Item(parent: parent, name: name, folder: folder, data: data)
        return nextHandle
    }

    func named(_ name: String) -> Item? { items.values.first { $0.name == name } }

    func write(_ data: Data) throws {
        if unplugged || stuck || undelivered { throw PhoneError.disconnected }
        if let request = pending {
            if incoming.isEmpty {
                guard !data.isEmpty else { return }
                var header = ByteReader(data)
                expecting = Int(try header.int(UInt32.self))
            }
            incoming.append(data)
            if incoming.count >= expecting {
                let payload = Data(incoming.dropFirst(12))
                pending = nil
                incoming = Data()
                receive(request.op, request.params, payload, request.transaction)
            }
            return
        }
        guard !data.isEmpty else { return }
        var reader = ByteReader(data)
        try reader.skip(6)
        let op: UInt16 = try reader.int(), transaction: UInt32 = try reader.int()
        let params: [UInt32] = try (0..<(data.count - 12) / 4).map { _ in try reader.int() }
        log.append(op)
        if [0x100C, 0x100D, 0x9804].contains(op) { pending = (op, params, transaction) } else { answer(op, params, transaction) }
    }

    func read(max: Int) throws -> Data {
        if unplugged || outgoing.isEmpty { throw PhoneError.disconnected }
        let next = outgoing.removeFirst()
        if next.count > max {
            outgoing.insert(Data(next.dropFirst(max)), at: 0)
            return Data(next.prefix(max))
        }
        // A full final packet is followed by an empty one, as real phones do.
        if next.count == max { outgoing.insert(Data(), at: 0) }
        return next
    }

    func reset() { stuck = false }
    func drain() { undelivered = false }

    func cancel(transaction: UInt32) {
        cancelled = true
        pending = nil
        incoming = Data()
        reply(0x201F, transaction)
    }

    func close() { outgoing = []; pending = nil; incoming = Data() }

    private func reply(_ code: UInt16, _ transaction: UInt32, _ params: [UInt32] = [], data: Data? = nil, op: UInt16 = 0) {
        if let data { outgoing.append(.container(type: 2, code: op, transaction: transaction, payload: data)) }
        var payload = Data()
        params.forEach { payload.put($0) }
        outgoing.append(.container(type: 3, code: code, transaction: repliesLate ? transaction - 1 : transaction, payload: payload))
    }

    private func answer(_ op: UInt16, _ params: [UInt32], _ transaction: UInt32) {
        var data = Data()
        func list<T: FixedWidthInteger>(_ values: [T]) { data.put(UInt32(values.count)); values.forEach { data.put($0) } }
        func send() { reply(0x2001, transaction, data: data, op: op) }
        switch op {
        case 0x1001:
            data.put(UInt16(100)); data.put(UInt32(6)); data.put(UInt16(100))
            data.put(string: "microsoft.com: 1.0; android.com: 1.0;")
            data.put(UInt16(0))
            list(operations)
            list([UInt16]()); list([0x5001, 0xD402] as [UInt16]); list([UInt16]()); list([UInt16]())
            ["Google", model, "1.0", "SERIAL"].forEach { data.put(string: $0) }
            send()
        case 0x1015:
            if params[0] == 0x5001 { data.put(UInt8(82)) } else { data.put(string: name) }
            send()
        case 0x1004: list(locked ? [] : [Self.storage]); send()
        case 0x1005:
            data.put(UInt16(3)); data.put(UInt16(2)); data.put(UInt16(0))
            data.put(UInt64(128_000_000_000)); data.put(UInt64(46_000_000_000)); data.put(UInt32(0))
            data.put(string: "Internal shared storage"); data.put(string: "")
            send()
        case 0x1007: list(items.filter { $0.value.parent == params[2] && (params[1] == 0 || ignoresFormat || $0.value.folder) }.keys.sorted()); send()
        case 0x1008:
            guard let item = items[params[0]] else { return reply(0x2009, transaction) }
            data.put(Self.storage); data.put(UInt16(item.folder ? 0x3001 : 0x3000)); data.put(UInt16(0))
            data.put(hugeSize == nil ? UInt32(item.data.count) : 0xFFFF_FFFF); data.append(Data(count: 26)); data.put(item.parent); data.append(Data(count: 10))
            data.put(string: item.name); data.put(string: ""); data.put(string: item.date); data.put(string: "")
            send()
        case 0x1009:
            guard let item = items[params[0]] else { return reply(0x2009, transaction) }
            data = item.data
            send()
        case 0x100A:
            guard let item = items[params[0]], !item.data.isEmpty else { return reply(0x2010, transaction) }
            data = item.data
            send()
        case 0x100B:
            guard items[params[0]] != nil else { return reply(0x2009, transaction) }
            remove(params[0])
            reply(0x2001, transaction)
        case 0x95C1:
            guard let item = items[params[0]] else { return reply(0x2009, transaction) }
            data = Data(item.data.dropFirst(Int(params[1])).prefix(Int(params[3])))
            send()
        case 0x9803:
            data.put(hugeSize ?? UInt64(items[params[0]]?.data.count ?? 0))
            send()
        case 0x9805:
            if busyListings > 0 { busyListings -= 1; return reply(0x2019, transaction) }
            if breaksFastListing || (listsOnePropertyAtATime && params[2] == 0xFFFF_FFFF) { return reply(0x2002, transaction) }
            // Like Android, includes the folder itself.
            let found = items.filter { $0.key == params[0] || $0.value.parent == params[0] }
            var count: UInt32 = 0, list = Data()
            for (handle, item) in found {
                func add(_ prop: UInt16, _ type: UInt16, _ value: (inout Data) -> Void) {
                    guard params[2] == 0xFFFF_FFFF || params[2] == UInt32(prop) else { return }
                    count += 1
                    list.put(handle); list.put(prop); list.put(type); value(&list)
                }
                add(0xDC02, 4) { $0.put(UInt16(item.folder ? 0x3001 : 0x3000)) }
                add(0xDC04, 8) { $0.put(UInt64(item.data.count)) }
                add(0xDC07, 0xFFFF) { $0.put(string: item.name) }
                add(0xDC09, 0xFFFF) { $0.put(string: item.date) }
                add(0xDC41, 10) { $0.append(Data(count: 16)) }
            }
            data.put(count)
            data.append(list)
            send()
        default: reply(0x2001, transaction)
        }
    }

    private func remove(_ handle: UInt32) {
        items.filter { $0.value.parent == handle }.keys.forEach(remove)
        items[handle] = nil
    }

    private func receive(_ op: UInt16, _ params: [UInt32], _ payload: Data, _ transaction: UInt32) {
        var reader = ByteReader(payload)
        switch op {
        case 0x100C:
            guard (try? reader.skip(4)) != nil, let format = try? reader.int(UInt16.self),
                  (try? reader.skip(46)) != nil, let name = try? reader.string(),
                  (try? reader.string()) != nil, let date = try? reader.string() else { return reply(0x2002, transaction) }
            // Android refuses a second item with the same name.
            if items.values.contains(where: { $0.parent == params[1] && $0.name.lowercased() == name.lowercased() }) {
                return reply(0x2002, transaction)
            }
            announced = add(name, in: params[1], folder: format == 0x3001)
            items[announced]?.date = date
            reply(0x2001, transaction, [params[0], params[1], announced])
        case 0x100D:
            items[announced]?.data = payload
            reply(0x2001, transaction)
        default:
            if let name = try? reader.string() { items[params[0]]?.name = name }
            reply(0x2001, transaction)
        }
    }
}
#endif
