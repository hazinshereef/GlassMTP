import Foundation
import os

/// A pair of USB bulk pipes. `read` returns when `max` bytes arrive or the phone ends the transfer early.
protocol Transport: AnyObject {
    var maxPacket: Int { get }
    func write(_ data: Data) throws
    func read(max: Int) throws -> Data
    func cancel(transaction: UInt32)
    /// Reads and discards whatever the phone still wants to send.
    func drain()
    /// Restarts the connection to a phone that has stopped answering.
    func reset()
    func close()
}

struct PhoneFile: Hashable, Sendable {
    var handle: UInt32
    var storage: UInt32
    var name: String
    var isFolder: Bool
    var size: Int64
    var modified: Date?
}

struct PhoneStorage: Hashable, Sendable, Identifiable {
    var id: UInt32
    var name: String
    var capacity: Int64
    var free: Int64
}

struct PhoneDetails: Equatable, Sendable {
    var name: String?
    var maker: String
    var model: String
    var version: String
    var serial: String
    /// Percent. Nil if the phone doesn't tell.
    var battery: Int?
}

/// Speaks MTP over a transport. Not thread-safe: `Phone` serialises access.
final class MTPSession {
    static let root: UInt32 = 0xFFFF_FFFF
    private static let chunk = 1 << 20
    private static let folderFormat: UInt16 = 0x3001
    private static let log = Logger(subsystem: "app.glassmtp", category: "phone")

    private let transport: Transport
    private var transaction: UInt32 = 0
    private var operations: Set<UInt16> = []
    /// Turned off for phones that fail the whole-folder request. `Phone` remembers this across reconnects.
    var fastListing = true
    private(set) var model = ""
    private(set) var maker = ""
    private var version = "", serial = ""
    private var properties: Set<UInt16> = []

    init(transport: Transport) throws {
        self.transport = transport
        do { try open() } catch let error as PhoneError {
            guard error.breaksConversation else { throw error }
            // The phone may still be sending something to an app that was cut off, and takes nothing new until that is read.
            transport.drain()
            do { try open() } catch let error as PhoneError {
                if error.breaksConversation { transport.reset() }
                throw error
            }
        }
        var info = ByteReader(try fetch(.getDeviceInfo))
        try info.skip(8)
        _ = try info.string()
        try info.skip(2)
        operations = Set(try info.array(UInt16.self))
        _ = try info.array(UInt16.self) // events
        properties = Set(try info.array(UInt16.self))
        for _ in 0..<2 { _ = try info.array(UInt16.self) } // file formats
        maker = try info.string()
        model = try info.string()
        version = (try? info.string()) ?? ""
        serial = (try? info.string()) ?? ""
    }

    private func open() throws {
        transaction = 0
        do { try run(.openSession, [1]) } catch PhoneError.response(0x201E) {
            // A previous app left its session open.
            _ = try? run(.closeSession)
            transaction = 0
            try run(.openSession, [1])
        }
    }

    func close() {
        _ = try? run(.closeSession)
        transport.close()
    }

    /// Drops the connection to a phone that has stopped answering, telling it to give up on the request too.
    func abandon() {
        transport.cancel(transaction: transaction)
        transport.close()
    }

    func details() throws -> PhoneDetails {
        func property<T>(_ prop: UInt16, _ read: (inout ByteReader) throws -> T) throws -> T? {
            guard properties.contains(prop) else { return nil }
            do {
                var reply = ByteReader(try fetch(.getDevicePropValue, [UInt32(prop)]))
                return try read(&reply)
            } catch PhoneError.response { return nil }
        }
        let name = try property(Prop.phoneName) { try $0.string() }
        return PhoneDetails(name: name?.isEmpty == false ? name : nil, maker: maker, model: model, version: version, serial: serial,
                            battery: try property(Prop.battery) { min(100, Int(try $0.int(UInt8.self))) })
    }

    // MARK: Browsing

    func storages() throws -> [PhoneStorage] {
        var ids = ByteReader(try fetch(.getStorageIDs))
        return try ids.array(UInt32.self).filter { $0 & 0xFFFF != 0 }.map { id in
            var info = ByteReader(try fetch(.getStorageInfo, [id]))
            try info.skip(6)
            let capacity: UInt64 = try info.int(), free: UInt64 = try info.int()
            try info.skip(4)
            let name = try info.string()
            return PhoneStorage(id: id, name: name.isEmpty ? "Storage" : name,
                                capacity: Int64(clamping: capacity), free: Int64(clamping: free))
        }
    }

    func handles(storage: UInt32, folder: UInt32, onlyFolders: Bool = false) throws -> [UInt32] {
        var reply = ByteReader(try fetch(.getObjectHandles, [storage, onlyFolders ? UInt32(Self.folderFormat) : 0, folder]))
        return try reply.array(UInt32.self)
    }

    /// Describes a whole folder in one to four requests, where the phone supports it. May leave files out.
    func wholeFolder(_ folder: UInt32, storage: UInt32) throws -> [UInt32: PhoneFile] {
        guard fastListing, folder != Self.root, operations.contains(Op.getObjectPropList.rawValue) else { return [:] }
        do {
            do { return try properties([nil], folder: folder, storage: storage) } catch PhoneError.response(let code) {
                Self.log.notice("Whole-folder request refused: 0x\(String(code, radix: 16), privacy: .public)")
                // Some phones only answer for one property at a time.
                return try properties([Prop.format, Prop.size, Prop.fileName, Prop.modified], folder: folder, storage: storage)
            }
        } catch let error as PhoneError {
            Self.log.notice("Listing files one by one: \(String(describing: error), privacy: .public)")
            // A busy phone may well answer the next time.
            if error != .response(0x2019) { fastListing = false }
            if error == .disconnected { throw error }
            return [:]
        }
    }

    private func properties(_ props: [UInt16?], folder: UInt32, storage: UInt32) throws -> [UInt32: PhoneFile] {
        var numbers: [UInt32: [UInt16: UInt64]] = [:], texts: [UInt32: [UInt16: String]] = [:]
        for prop in props {
            var reply = ByteReader(try fetch(.getObjectPropList, [folder, 0, prop.map(UInt32.init) ?? 0xFFFF_FFFF, 0, 1]))
            for _ in 0..<(try reply.int(UInt32.self)) {
                let handle: UInt32 = try reply.int(), prop: UInt16 = try reply.int(), type: UInt16 = try reply.int()
                let value = try reply.value(type: type)
                if let number = value.number { numbers[handle, default: [:]][prop] = number }
                if let text = value.text { texts[handle, default: [:]][prop] = text }
            }
        }
        return numbers.reduce(into: [:]) { files, item in
            let (handle, number) = item, text = texts[handle] ?? [:]
            guard let format = number[Prop.format], let size = number[Prop.size],
                  let name = text[Prop.fileName], !name.isEmpty else { return }
            let isFolder = format == UInt64(Self.folderFormat)
            files[handle] = PhoneFile(handle: handle, storage: storage, name: name, isFolder: isFolder,
                                      size: isFolder ? 0 : Int64(clamping: size),
                                      modified: text[Prop.modified].flatMap(MTPDate.parse))
        }
    }

    func info(_ handle: UInt32) throws -> PhoneFile {
        var reply = ByteReader(try fetch(.getObjectInfo, [handle]))
        let storage: UInt32 = try reply.int(), format: UInt16 = try reply.int()
        try reply.skip(2)
        var size = Int64(try reply.int(UInt32.self))
        try reply.skip(40)
        let name = try reply.string()
        _ = try reply.string()
        let modified = MTPDate.parse(try reply.string())
        if size == 0xFFFF_FFFF { size = try largeSize(handle) }
        let isFolder = format == Self.folderFormat
        return PhoneFile(handle: handle, storage: storage, name: name, isFolder: isFolder,
                         size: isFolder ? 0 : size, modified: modified)
    }

    /// The basic info reply can't hold sizes of 4 GB and up.
    private func largeSize(_ handle: UInt32) throws -> Int64 {
        var reply = ByteReader(try fetch(.getObjectPropValue, [handle, UInt32(Prop.size)]))
        return Int64(clamping: try reply.int(UInt64.self))
    }

    func thumbnail(_ handle: UInt32) throws -> Data { try fetch(.getThumb, [handle]) }

    // MARK: Changes

    func delete(_ handle: UInt32) throws { try run(.deleteObject, [handle, 0]) }

    func rename(_ handle: UInt32, to name: String) throws {
        var value = Data()
        value.put(string: name)
        try run(.setObjectPropValue, [handle, UInt32(Prop.fileName)], sending: value)
    }

    func makeFolder(_ name: String, storage: UInt32, parent: UInt32) throws -> UInt32 {
        try announce(name, format: Self.folderFormat, size: 0, modified: .now, storage: storage, parent: parent)
    }

    private func announce(_ name: String, format: UInt16, size: Int64, modified: Date,
                          storage: UInt32, parent: UInt32) throws -> UInt32 {
        var info = Data()
        info.put(storage)
        info.put(format)
        info.put(UInt16(0))
        info.put(UInt32(clamping: size))
        info.append(Data(count: 26))
        info.put(parent)
        info.put(UInt16(format == Self.folderFormat ? 1 : 0))
        info.append(Data(count: 8))
        info.put(string: name)
        info.put(string: "")
        info.put(string: MTPDate.format(modified))
        info.put(string: "")
        let reply = try run(.sendObjectInfo, [storage, parent], sending: info)
        guard reply.count >= 3 else { throw PhoneError.malformed("no handle for new item") }
        return reply[2]
    }

    // MARK: File contents

    var canReadInPieces: Bool { operations.contains(Op.getPartialObject64.rawValue) }

    func read(_ file: PhoneFile, offset: Int64, count: Int) throws -> Data {
        try fetch(.getPartialObject64, [file.handle, UInt32(truncatingIfNeeded: offset),
                                        UInt32(truncatingIfNeeded: offset >> 32), UInt32(count)])
    }

    func readWhole(_ file: PhoneFile, receive: (Data) throws -> Void) throws {
        try exchange(.getObject, [file.handle], expected: file.size, receive: receive)
    }

    /// Sends a file and returns its handle. `next` supplies up to the asked number of bytes; throwing from it cancels.
    func send(_ name: String, size: Int64, modified: Date, storage: UInt32, parent: UInt32,
              next: (Int) throws -> Data) throws -> UInt32 {
        let handle = try announce(name, format: 0x3000, size: size, modified: modified, storage: storage, parent: parent)
        do {
            try command(.sendObject, [])
            let total = size + 12
            var buffer = Data.container(type: 2, code: Op.sendObject.rawValue, transaction: transaction,
                                        length: UInt32(clamping: total))
            var left = size
            repeat {
                let piece = try next(Int(min(left, Int64(Self.chunk - buffer.count))))
                guard !piece.isEmpty || left == 0 else { throw PhoneError.malformed("file changed while copying") }
                buffer.append(piece)
                left -= Int64(piece.count)
                // Only the last write may end off a packet boundary, or the phone sees an early end.
                if left == 0 || buffer.count == Self.chunk {
                    try transport.write(buffer)
                    buffer = Data()
                }
            } while left > 0
            if total % Int64(transport.maxPacket) == 0 { try transport.write(Data()) }
            try response()
        } catch {
            switch error {
            case PhoneError.disconnected: throw error
            case PhoneError.response: break
            default:
                // Stopping mid-file: tell the phone, then make sure both sides agree the transfer is over.
                transport.cancel(transaction: transaction)
                do { try response() } catch PhoneError.response {} catch { throw PhoneError.disconnected }
            }
            try? delete(handle)
            throw error
        }
        return handle
    }

    // MARK: Protocol

    private func fetch(_ op: Op, _ params: [UInt32] = []) throws -> Data {
        var data = Data()
        try exchange(op, params) { data.append($0) }
        return data
    }

    @discardableResult
    private func run(_ op: Op, _ params: [UInt32] = [], sending payload: Data? = nil) throws -> [UInt32] {
        try command(op, params)
        if let payload {
            let data = Data.container(type: 2, code: op.rawValue, transaction: transaction, payload: payload)
            try transport.write(data)
            if data.count % transport.maxPacket == 0 { try transport.write(Data()) }
        }
        return try response()
    }

    private func command(_ op: Op, _ params: [UInt32]) throws {
        if op != .openSession { transaction += 1 }
        var payload = Data()
        params.forEach { payload.put($0) }
        try transport.write(.container(type: 1, code: op.rawValue, transaction: transaction, payload: payload))
    }

    private func exchange(_ op: Op, _ params: [UInt32], expected: Int64? = nil, receive: (Data) throws -> Void) throws {
        try command(op, params)
        let first = try packet()
        if first.type == 3 { try check(first); throw PhoneError.malformed("no data") }
        guard first.type == 2 else { throw PhoneError.malformed("wrong reply type") }
        var left = first.length == 0xFFFF_FFFF ? (expected ?? 0) : Int64(first.length) - 12
        left -= Int64(first.payload.count)
        try receive(first.payload)
        while left > 0 {
            // Never ask past the data, so the reply that follows can't land in the same buffer.
            let packets = (left + Int64(transport.maxPacket) - 1) / Int64(transport.maxPacket) * Int64(transport.maxPacket)
            let data = try transport.read(max: Int(min(packets, Int64(Self.chunk))))
            guard !data.isEmpty else { throw PhoneError.malformed("data ended early") }
            left -= Int64(data.count)
            try receive(data)
        }
        try response()
    }

    private struct Packet { var length: UInt32, type: UInt16, code: UInt16, transaction: UInt32, payload: Data }

    private func packet() throws -> Packet {
        var data = try transport.read(max: transport.maxPacket)
        // An empty packet only marks the end of the previous data.
        if data.isEmpty { data = try transport.read(max: transport.maxPacket) }
        var reader = ByteReader(data)
        let packet = Packet(length: try reader.int(), type: try reader.int(), code: try reader.int(),
                            transaction: try reader.int(), payload: Data(data.dropFirst(12)))
        // Only what is clearly the answer to an earlier request, in case some phone doesn't number its answers properly.
        guard packet.transaction == 0 || packet.transaction >= transaction else { throw PhoneError.malformed("old reply") }
        return packet
    }

    @discardableResult
    private func response() throws -> [UInt32] {
        let reply = try packet()
        guard reply.type == 3 else { throw PhoneError.malformed("wrong reply type") }
        return try check(reply)
    }

    @discardableResult
    private func check(_ reply: Packet) throws -> [UInt32] {
        guard reply.code == 0x2001 else { throw PhoneError.response(reply.code) }
        var reader = ByteReader(reply.payload)
        return try (0..<reply.payload.count / 4).map { _ in try reader.int() }
    }
}
