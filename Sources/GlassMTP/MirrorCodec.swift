import CoreMedia
import Foundation

// The messages of scrcpy 5.2's phone part. They change between its versions, so both sides must be updated together.

/// A place on the phone's screen. The phone ignores places that belong to a picture of another size.
struct MirrorPoint: Equatable {
    var x: Int32, y: Int32, width: UInt16, height: UInt16

    /// Where the phone's picture is drawn, as large as fits.
    static func frame(of video: CGSize, in view: CGSize) -> CGRect {
        guard video.width > 0, video.height > 0, view.width > 0, view.height > 0 else { return .zero }
        let scale = min(view.width / video.width, view.height / video.height)
        let size = CGSize(width: video.width * scale, height: video.height * scale)
        return CGRect(origin: CGPoint(x: (view.width - size.width) / 2, y: (view.height - size.height) / 2), size: size)
    }

    /// Nil beside the picture, unless `clamped` moves the place to its edge.
    init?(click: CGPoint, in view: CGSize, video: CGSize, clamped: Bool = false) {
        let frame = Self.frame(of: video, in: view)
        guard !frame.isEmpty, video.width <= 0xFFFF, video.height <= 0xFFFF else { return nil }
        let x = ((click.x - frame.minX) / frame.width * video.width).rounded(.down)
        let y = ((click.y - frame.minY) / frame.height * video.height).rounded(.down)
        guard clamped || (0..<video.width).contains(x) && (0..<video.height).contains(y) else { return nil }
        (width, height) = (UInt16(video.width), UInt16(video.height))
        (self.x, self.y) = (Int32(min(max(x, 0), video.width - 1)), Int32(min(max(y, 0), video.height - 1)))
    }
}

enum MirrorInput: Equatable {
    enum Phase: UInt8 { case down = 0, up = 1, move = 2 }
    enum CopyKey: UInt8 { case none = 0, copy = 1, cut = 2 }

    case key(isDown: Bool, code: Int32, repeats: Int32 = 0, meta: Int32 = 0)
    case text(String)
    case touch(Phase, at: MirrorPoint)
    /// From -16 to 16.
    case scroll(at: MirrorPoint, x: Float, y: Float)
    /// Also wakes the phone.
    case back(isDown: Bool)
    case askClipboard(CopyKey)
    case setClipboard(String, paste: Bool)
    case screen(isOn: Bool)
    case startApp(String)
    /// Starts the video again with a complete picture.
    case newPicture

    static let mostText = 300, mostClipboard = (1 << 18) - 14

    var data: Data {
        var data = Data()
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }
        func put(_ point: MirrorPoint) { put(point.x); put(point.y); put(point.width); put(point.height) }
        func put(_ text: String, most: Int) {
            let text = Self.cut(text, to: most)
            put(UInt32(text.count))
            data.append(text)
        }
        switch self {
        case .key(let isDown, let code, let repeats, let meta): put(UInt8(0)); put(UInt8(isDown ? 0 : 1)); put(code); put(repeats); put(meta)
        case .text(let text): put(UInt8(1)); put(text, most: Self.mostText)
        case .touch(let phase, let point):
            put(UInt8(2)); put(phase.rawValue)
            put(Int64(-2)) // a finger
            put(point)
            put(UInt16(phase == .up ? 0 : 0xFFFF)) // pressure
            put(UInt64(0)) // no mouse buttons
        case .scroll(let point, let x, let y):
            func fixed(_ value: Float) -> Int16 { Int16(min(max(value / 16, -1) * 32768, 32767)) }
            put(UInt8(3)); put(point); put(fixed(x)); put(fixed(y)); put(UInt32(0))
        case .back(let isDown): put(UInt8(4)); put(UInt8(isDown ? 0 : 1))
        case .askClipboard(let key): put(UInt8(8)); put(key.rawValue)
        case .setClipboard(let text, let paste): put(UInt8(9)); put(UInt64(0)); put(UInt8(paste ? 1 : 0)); put(text, most: Self.mostClipboard)
        case .screen(let isOn): put(UInt8(10)); put(UInt8(isOn ? 1 : 0))
        case .startApp(let app):
            let name = Self.cut(app, to: 255)
            put(UInt8(16)); put(UInt8(name.count)); data.append(name)
        case .newPicture: put(UInt8(17))
        }
        return data
    }

    /// Never ends inside a character.
    static func cut(_ text: String, to most: Int) -> Data {
        guard text.utf8.count > most else { return Data(text.utf8) }
        var end = text.utf8.index(text.startIndex, offsetBy: most)
        while String.Index(end, within: text) == nil { end = text.utf8.index(before: end) }
        return Data(text[..<end].utf8)
    }
}

enum MirrorPacket: Equatable { case size(width: Int, height: Int), config(Data), frame(Data, isKey: Bool) }

/// The twelve bytes before everything on the video connection.
struct MirrorHeader {
    static let size = 12
    private let flags: UInt64
    /// How many bytes follow.
    let length: Int

    init(_ bytes: Data) throws {
        guard bytes.count == Self.size else { throw PhoneError.malformed("short video header") }
        flags = bytes.prefix(8).reduce(0) { $0 << 8 | UInt64($1) }
        last = Int(bytes.suffix(4).reduce(0) { $0 << 8 | UInt32($1) })
        length = flags >> 63 == 1 ? 0 : last
        if flags >> 63 == 1 {
            guard (1...0xFFFF).contains(Int(flags & 0xFFFF_FFFF)), (1...0xFFFF).contains(last) else { throw PhoneError.malformed("picture size") }
        } else { guard length <= 16 << 20 else { throw PhoneError.malformed("huge picture") } }
    }
    private let last: Int

    func packet(_ body: Data) -> MirrorPacket {
        if flags >> 63 == 1 { return .size(width: Int(flags & 0xFFFF_FFFF), height: last) }
        return flags >> 62 & 1 == 1 ? .config(body) : .frame(body, isKey: flags >> 61 & 1 == 1)
    }
}

enum H264 {
    /// The parts of a picture, which are separated by 00 00 01.
    static func parts(_ data: Data) -> [Data] {
        data.withUnsafeBytes { bytes in
            var found: [Range<Int>] = [], start: Int?, at = 0
            func close(_ end: Int) {
                guard var end = Optional(end), let start else { return }
                while end > start, bytes[end - 1] == 0 { end -= 1 }
                if end > start { found.append(start..<end) }
            }
            while at + 2 < bytes.count {
                if bytes[at + 2] > 1 { at += 3 } else if bytes[at] == 0, bytes[at + 1] == 0, bytes[at + 2] == 1 {
                    close(at)
                    at += 3
                    start = at
                } else { at += 1 }
            }
            close(bytes.count)
            return found.map { Data(bytes[$0]) }
        }
    }

    static func format(_ config: Data) throws -> CMVideoFormatDescription {
        let sets = parts(config).filter { [7, 8].contains($0[0] & 0x1F) }.map { $0 as NSData }
        var format: CMVideoFormatDescription?
        guard sets.count >= 2, CMVideoFormatDescriptionCreateFromH264ParameterSets(
            allocator: nil, parameterSetCount: sets.count, parameterSetPointers: sets.map { $0.bytes.assumingMemoryBound(to: UInt8.self) },
            parameterSetSizes: sets.map(\.length), nalUnitHeaderLength: 4, formatDescriptionOut: &format) == noErr, let format
        else { throw PhoneError.malformed("video settings") }
        return withExtendedLifetime(sets) { format }
    }

    /// A picture to show as soon as it arrives.
    static func sample(_ frame: Data, _ format: CMVideoFormatDescription) throws -> CMSampleBuffer {
        var data = Data(capacity: frame.count + 16)
        for part in parts(frame) {
            withUnsafeBytes(of: UInt32(part.count).bigEndian) { data.append(contentsOf: $0) }
            data.append(part)
        }
        var block: CMBlockBuffer?, sample: CMSampleBuffer?, size = data.count
        guard size > 0, CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil,
                                                           offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block,
              data.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: size) }) == noErr,
              CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample
        else { throw PhoneError.malformed("picture") }
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            list.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        return sample
    }
}
