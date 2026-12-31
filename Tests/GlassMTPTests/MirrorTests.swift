import AppKit
import CryptoKit
import Network
import Synchronization
import Testing
import VideoToolbox
@testable import GlassMTP

private let support = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path: "Support")
private let phonePart = support.appending(path: "scrcpy-server")

private func big<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
private func sizePacket(_ width: UInt32, _ height: UInt32) -> Data { big(UInt32(1) << 31) + big(width) + big(height) }
private func videoPacket(_ data: Data, flag: UInt64) -> Data { big(flag) + big(UInt32(data.count)) + data }

/// One picture made on this Mac: its settings and itself, the way Android writes them.
private func encodedPicture(_ width: Int, _ height: Int) throws -> (config: Data, frame: Data) {
    var session: VTCompressionSession?, pixels: CVPixelBuffer?
    #expect(VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                       imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session) == noErr)
    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixels)
    let result = Mutex<(Data, Data)?>(nil)
    VTCompressionSessionEncodeFrame(try #require(session), imageBuffer: try #require(pixels), presentationTimeStamp: .zero, duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { _, _, sample in
        guard let sample, let format = CMSampleBufferGetFormatDescription(sample), let block = CMSampleBufferGetDataBuffer(sample) else { return }
        var config = Data(), frame = Data()
        for index in 0..<2 {
            var set: UnsafePointer<UInt8>?, size = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &set, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            if let set { config += Data([0, 0, 0, 1]) + Data(bytes: set, count: size) }
        }
        var data = Data(count: CMBlockBufferGetDataLength(block))
        _ = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        while data.count > 4 {
            let size = data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            frame += Data([0, 0, 0, 1]) + data.dropFirst(4).prefix(size)
            data = Data(data.dropFirst(4 + size))
        }
        result.withLock { $0 = (config, frame) }
    }
    VTCompressionSessionCompleteFrames(try #require(session), untilPresentationTimeStamp: .invalid)
    return try #require(result.withLock { $0 })
}

@Suite struct MirrorCodecTests {
    @Test func phonePartIsTheOneWeChecked() throws {
        let data = try Data(contentsOf: phonePart)
        #expect(data.count == 734_678 && SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == Mirror.checksum)
    }

    /// The expected bytes are from scrcpy's own tests, apart from the finger and the pasting number.
    @Test func inputMatchesScrcpy() throws {
        let point = try #require(MirrorPoint(click: CGPoint(x: 100, y: 200), in: CGSize(width: 1080, height: 1920), video: CGSize(width: 1080, height: 1920)))
        #expect(MirrorInput.key(isDown: false, code: 66, repeats: 5, meta: 0x41).data == Data([0, 1, 0, 0, 0, 0x42, 0, 0, 0, 5, 0, 0, 0, 0x41]))
        #expect(MirrorInput.text("hello, world!").data == Data([1, 0, 0, 0, 13]) + Data("hello, world!".utf8))
        #expect(MirrorInput.touch(.down, at: point).data == Data([2, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE, 0, 0, 0, 0x64, 0, 0, 0, 0xC8, 0x04, 0x38, 0x07, 0x80, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0]))
        var other = point
        (other.x, other.y) = (260, 1026)
        #expect(MirrorInput.scroll(at: other, x: 16, y: -16).data == Data([3, 0, 0, 1, 4, 0, 0, 4, 2, 0x04, 0x38, 0x07, 0x80, 0x7F, 0xFF, 0x80, 0, 0, 0, 0, 0]))
        #expect(MirrorInput.back(isDown: false).data == Data([4, 1]))
        #expect(MirrorInput.askClipboard(.copy).data == Data([8, 1]))
        #expect(MirrorInput.setClipboard("hi", paste: true).data == Data([9, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2]) + Data("hi".utf8))
        #expect(MirrorInput.screen(isOn: false).data == Data([10, 0]))
        #expect(MirrorInput.startApp("a.b").data == Data([16, 3]) + Data("a.b".utf8))
        #expect(MirrorInput.newPicture.data == Data([17]))
    }

    @Test func readsHeadersAndRefusesHugeOnes() throws {
        #expect(try MirrorHeader(sizePacket(894, 1920)).packet(Data()) == .size(width: 894, height: 1920))
        let config = try MirrorHeader(big(UInt64(1) << 62) + big(UInt32(3))), key = try MirrorHeader(big(UInt64(1) << 61 | 99) + big(UInt32(3))), next = try MirrorHeader(big(UInt64(99)) + big(UInt32(3)))
        #expect(config.length == 3 && config.packet(Data([1])) == .config(Data([1])))
        #expect(key.packet(Data([1])) == .frame(Data([1]), isKey: true) && next.packet(Data([1])) == .frame(Data([1]), isKey: false))
        #expect(throws: PhoneError.self) { try MirrorHeader(big(UInt64(1)) + big(UInt32.max)) }
        #expect(throws: PhoneError.self) { try MirrorHeader(sizePacket(0, 1920)) }
        #expect(throws: PhoneError.self) { try MirrorHeader(Data([1])) }
    }

    @Test func cutsTextBetweenCharacters() {
        #expect(MirrorInput.cut("ab👍🏽", to: 9) == Data("ab".utf8) && MirrorInput.cut("ab👍🏽", to: 10) == Data("ab👍🏽".utf8))
        let data = MirrorInput.setClipboard(String(repeating: "മ", count: 200_000), paste: false).data
        #expect(data.count <= 1 << 18 && String(data: data.dropFirst(14), encoding: .utf8) != nil)
    }

    @Test func mapsClicks() {
        let tall = CGSize(width: 894, height: 1920), wide = CGSize(width: 1920, height: 894), view = CGSize(width: 1000, height: 960)
        // The tall picture is 447 wide in the middle.
        #expect(MirrorPoint(click: CGPoint(x: 100, y: 100), in: view, video: tall) == nil)
        #expect(MirrorPoint(click: CGPoint(x: 100, y: 100), in: view, video: tall, clamped: true)?.x == 0)
        let first = MirrorPoint(click: CGPoint(x: 276.5, y: 0), in: view, video: tall), last = MirrorPoint(click: CGPoint(x: 723.4, y: 959.9), in: view, video: tall)
        #expect(first?.x == 0 && first?.y == 0 && last?.x == 893 && last?.y == 1919)
        let middle = MirrorPoint(click: CGPoint(x: 500, y: 480), in: view, video: wide)
        #expect(middle?.x == 960 && middle?.y == 447 && middle?.width == 1920)
        #expect(MirrorPoint(click: .zero, in: .zero, video: tall) == nil && MirrorPoint(click: .zero, in: view, video: .zero) == nil)
    }

    @Test func turnsAndroidPicturesIntoTheMacs() throws {
        let (config, frame) = try encodedPicture(320, 640)
        let format = try H264.format(config), sample = try H264.sample(frame, format)
        #expect(CMVideoFormatDescriptionGetDimensions(format).height == 640)
        var session: VTDecompressionSession?
        VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session)
        let shown = Mutex(0)
        VTDecompressionSessionDecodeFrame(try #require(session), sampleBuffer: sample, flags: [], infoFlagsOut: nil) { _, _, image, _, _ in
            if let image { shown.withLock { $0 = CVPixelBufferGetHeight(image) } }
        }
        VTDecompressionSessionWaitForAsynchronousFrames(try #require(session))
        #expect(shown.withLock { $0 } == 640)
        #expect(throws: PhoneError.self) { try H264.format(Data([0, 0, 0, 1, 0x67])) }
        #expect(throws: PhoneError.self) { try H264.sample(Data(), format) }
        #expect(H264.parts(Data([0, 0, 0, 1, 5, 0, 0, 3, 1, 0, 0, 1, 6, 0])) == [Data([5, 0, 0, 3, 1]), Data([6])])
    }
}

/// Plays the phone: a stand-in for adb, and scrcpy's phone part behind its port.
private final class FakeMirrorPhone: Sendable {
    let adb: Adb, folder: URL
    private let listener: NWListener
    private struct Inside { var refusals = 0, wires: [NWConnection] = [], received = Data(), video = Data() }
    private let inside = Mutex(Inside())

    init(refusals: Int = 0, video: Data) async throws {
        folder = URL.temporaryDirectory.appending(path: "GlassMTPTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        listener = try NWListener(using: .tcp, on: .any)
        inside.withLock { $0.refusals = refusals; $0.video = video }
        let (ready, isReady) = AsyncStream.makeStream(of: Void.self)
        listener.stateUpdateHandler = { if case .ready = $0 { isReady.finish() } }
        adb = try fakeAdb("""
            cd '\(folder.path)'; echo "$@" >> log
            case "$*" in
            devices) printf 'List of devices attached\\n'; cat devices;;
            *" push "*) [ ! -f nopush ] || { echo "adb: device 'A' not found"; exit 1; };;
            *"forward tcp:0"*) cat port;;
            *app_process*) echo $$ > server; [ ! -f fails ] || { echo '[server] ERROR: no luck'; exit 1; }; exec sleep 60;;
            *policy*) cat policy;;
            "mdns services") cat services;;
            connect*) printf "$2\\tdevice\\n" >> devices;;
            *ro.serialno*) cat serial;;
            *OpenActivity*) cat open;;
            esac
            """)
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.start(queue: .global())
        for await _ in ready {}
        try write("port", "\(listener.port!.rawValue)\n")
        try write("devices", "A\tdevice\n")
        try write("policy", "showing=false\n")
        try write("open", "Starting: Intent\n")
        try write("services", "")
        try write("serial", "A\n")
        try write("log", "")
    }

    func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: folder.appending(path: name)) }
    var log: [String] { ((try? String(contentsOf: folder.appending(path: "log"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    var received: Data { inside.withLock { $0.received } }
    var isServerRunning: Bool {
        guard let id = (try? String(contentsOf: folder.appending(path: "server"), encoding: .utf8)).flatMap({ pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { return false }
        return kill(id, 0) == 0
    }
    func send(_ data: Data) { inside.withLock { $0.wires.first }?.send(content: data, completion: .idempotent) }
    func sendControl(_ data: Data) { inside.withLock { $0.wires.last }?.send(content: data, completion: .idempotent) }
    func hangUp() { inside.withLock { inside in inside.wires.forEach { $0.cancel() }; inside.wires = [] } }

    private func accept(_ wire: NWConnection) {
        wire.start(queue: .global())
        let hello: Data?? = inside.withLock { inside in
            if inside.refusals > 0 { inside.refusals -= 1; return .none }
            inside.wires.append(wire)
            return .some(inside.wires.count == 1 ? Data([0]) + Data(count: 64) + Data("h264".utf8) + inside.video : nil)
        }
        guard let hello else { return wire.cancel() }
        if let hello { wire.send(content: hello, completion: .idempotent) } else { listen(wire) }
    }

    private func listen(_ wire: NWConnection) {
        wire.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, _, error in
            guard let self, let data, error == nil else { return }
            inside.withLock { $0.received += data }
            listen(wire)
        }
    }
}

@MainActor private func eventually(_ seconds: Double = 8, _ isTrue: () -> Bool) async -> Bool {
    for _ in 0..<Int(seconds * 50) {
        if isTrue() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return isTrue()
}

@MainActor @Suite struct MirrorTests {
    private func picture() throws -> Data {
        let (config, frame) = try encodedPicture(320, 640)
        return sizePacket(320, 640) + videoPacket(config, flag: 1 << 62) + videoPacket(frame, flag: 1 << 61)
    }
    private func mirror(_ phone: FakeMirrorPhone, idle: Duration = .seconds(600)) -> Mirror { Mirror(adb: { phone.adb }, phonePart: phonePart, idleLimit: idle) { "A" } }

    @Test func startsWaitsForThePhoneAndLeavesNothingBehind() async throws {
        let phone = try await FakeMirrorPhone(refusals: 3, video: picture()), mirror = mirror(phone)
        mirror.send(.newPicture) // nothing to send it to yet
        mirror.start()
        #expect(await eventually { mirror.state == .live })
        #expect(mirror.size == CGSize(width: 320, height: 640) && mirror.layer.sampleBufferRenderer.status != .failed)
        // Dark, because it isn't locked.
        #expect(await eventually { phone.received == MirrorInput.screen(isOn: false).data })
        #expect(!mirror.isPhoneScreenOn)
        mirror.press(3)
        #expect(await eventually { phone.received.count == 2 + 28 })

        let steps = phone.log.filter { $0 != "start-server" }.filter { !$0.contains("policy") }
        #expect(steps.count == 5 && steps[0] == "devices" && steps[1].contains("push") && steps[2].contains("forward tcp:0") && steps[3].contains("app_process") && steps[4].contains("--remove"))
        #expect(steps.dropFirst().allSatisfy { $0.hasPrefix("-s A ") })
        #expect(steps[3].contains("Server 5.2 scid=") && !steps[3].contains("stay_awake"))
        await mirror.stop()
        #expect(mirror.state == .off)
        #expect(await eventually { !phone.isServerRunning })
    }

    @Test func stopsAtAnyPointOfStarting() async throws {
        for delay in [0, 20, 60, 150, 300] {
            let phone = try await FakeMirrorPhone(refusals: 1000, video: Data()), mirror = mirror(phone)
            mirror.start()
            try await Task.sleep(for: .milliseconds(delay))
            await mirror.stop()
            #expect(mirror.state == .off)
            #expect(await eventually { !phone.isServerRunning })
            let log = phone.log
            #expect(log.count { $0.contains("forward tcp:0") } == log.count { $0.contains("--remove") })
            #expect(log.count { $0.contains("push") } == log.count { $0.contains("rm -f") })
        }
    }

    @Test func opensTheLatestClickOnceUnlocked() async throws {
        let phone = try await FakeMirrorPhone(video: picture()), mirror = mirror(phone)
        try phone.write("policy", "showing=true\n")
        mirror.open("0|app.old|1|null|10")
        mirror.open("0|app.new|1|it's|10")
        #expect(await eventually { mirror.isLocked })
        #expect(!phone.log.contains { $0.contains("OpenActivity") })
        try phone.write("policy", "showing=false\n")
        #expect(await eventually { phone.log.contains { $0.contains("OpenActivity") } })
        #expect(phone.log.filter { $0.contains("OpenActivity") } == [#"-s A shell am start -n app.glassmtp.link/.OpenActivity --es key '0|app.new|1|it'\''s|10'"#])
        // At once while it is live, and only once.
        mirror.open("0|app.next|1|null|10")
        #expect(await eventually(1.5) { phone.log.count { $0.contains("OpenActivity") } == 2 })
        await mirror.stop()
        #expect(!mirror.cannotOpen)
    }

    @Test func opensTheAppInstead() async throws {
        let phone = try await FakeMirrorPhone(video: picture()), mirror = mirror(phone)
        try phone.write("open", "Error type 3\nError: Activity class does not exist.\n")
        mirror.open("0|app.chat|1|null|10")
        #expect(await eventually { phone.received == MirrorInput.screen(isOn: false).data + MirrorInput.startApp("app.chat").data })
        // The same app of another user isn't the right one.
        mirror.open("150|app.chat|1|null|10")
        #expect(await eventually { mirror.cannotOpen })
        await mirror.stop()
    }

    @Test func usesWiFiWithoutACable() async throws {
        let phone = try await FakeMirrorPhone(video: picture()), adb = phone.adb
        let mirror = Mirror(adb: { adb }, phonePart: phonePart, known: { "A" }) { nil }
        try phone.write("devices", "")
        mirror.start()
        #expect(await eventually { mirror.state == .waiting(.cable) })
        // Its name fits, but it is another phone.
        try phone.write("serial", "Z\n")
        try phone.write("services", "adb-A-x\t_adb-tls-connect._tcp\t1.2.3.4:5\n")
        #expect(await eventually { mirror.state == .waiting(.pairing) })
        #expect(!phone.log.contains { $0.contains("push") })
        try phone.write("serial", "A\n")
        #expect(await eventually { mirror.state == .live })
        #expect(phone.log.contains { $0.hasPrefix("-s 1.2.3.4:5 push") })
        await mirror.stop()
    }

    @Test func hasThePhoneTurnWiFiOnAndOff() async throws {
        let phone = try await FakeMirrorPhone(video: picture()), adb = phone.adb
        var asked: [Bool] = []
        let mirror = Mirror(adb: { adb }, phonePart: phonePart, known: { "A" }, setWiFi: { asked.append($0); return true }) { nil }
        try phone.write("devices", "")
        mirror.start()
        #expect(await eventually { mirror.state == .waiting(.wifi) })
        // Looks again, but only asks once.
        #expect(await eventually { phone.log.count { $0 == "mdns services" } >= 2 })
        #expect(asked == [true] && phone.log.count { $0 == "start-server" } == 1)
        // The adb in the background may have lost sight of the network.
        #expect(await eventually(14) { phone.log.count { $0 == "start-server" } == 2 })
        try phone.write("services", "adb-A-x\t_adb-tls-connect._tcp\t1.2.3.4:5\n")
        #expect(await eventually { mirror.state == .live })
        #expect(!mirror.isOnCable && asked == [true] && phone.log.contains { $0.contains("video_bit_rate=4000000") })
        await mirror.stop()
        #expect(asked == [true, false])

        // Also when it ends by itself.
        try phone.write("services", "")
        try phone.write("devices", "")
        mirror.start()
        #expect(await eventually { mirror.state == .waiting(.wifi) })
        try phone.write("fails", "")
        try phone.write("devices", "1.2.3.4:5\tdevice\n")
        #expect(await eventually(20) { if case .failed = mirror.state { true } else { false } })
        #expect(await eventually(1) { asked == [true, false, true, false] })
    }

    @Test func prefersTheCable() async throws {
        let phone = try await FakeMirrorPhone(video: picture()), adb = phone.adb
        try phone.write("devices", "1.2.3.4:5\tdevice\nA\tdevice\n")
        let mirror = Mirror(adb: { adb }, phonePart: phonePart, known: { "A" }) { "A" }
        mirror.start()
        #expect(await eventually { mirror.state == .live })
        #expect(mirror.isOnCable && !phone.log.contains { $0.contains("1.2.3.4") || $0.contains("mdns") })
        await mirror.stop()
    }

    @Test func startingWhileItStopsStartsAgain() async throws {
        let phone = try await FakeMirrorPhone(video: picture()), mirror = mirror(phone)
        mirror.start()
        #expect(await eventually { mirror.state == .live })
        phone.hangUp()
        // Runs up to the first wait of stop() without a break, so start() always comes second.
        var isStopping = false
        let stopped = Task { isStopping = true; await mirror.stop() }
        while !isStopping { await Task.yield() }
        mirror.start()
        await stopped.value
        #expect(await eventually { mirror.state == .live }, "\(mirror.state)")
        await mirror.stop()
    }

    @Test func comesBackAndDropsInputMeanwhile() async throws {
        let phone = try await FakeMirrorPhone(video: picture()), mirror = mirror(phone)
        mirror.start()
        #expect(await eventually { mirror.state == .live })
        phone.hangUp()
        #expect(await eventually { mirror.state == .starting })
        let before = phone.received.count
        mirror.press(3)
        #expect(await eventually { mirror.state == .live && phone.received.count > before })
        #expect(phone.received.suffix(2) == MirrorInput.screen(isOn: false).data && phone.received.count == before + 2)
        await mirror.stop()
    }

    @Test func saysWhatIsMissing() async throws {
        let phone = try await FakeMirrorPhone(video: picture())
        let none = Mirror(adb: { nil }, phonePart: phonePart) { "A" }, unplugged = Mirror(adb: { phone.adb }, phonePart: phonePart) { nil }
        let other = Mirror(adb: { phone.adb }, phonePart: phonePart) { "B" }, damaged = Mirror(adb: { phone.adb }, phonePart: support.appending(path: "Info.plist")) { "A" }
        [none, unplugged, other, damaged].forEach { $0.start() }
        #expect(await eventually { none.state == .waiting(.adb) && unplugged.state == .waiting(.cable) && other.state == .waiting(.debugging) })
        #expect(await eventually { if case .failed = damaged.state { true } else { false } })
        // A phone that isn't the one on screen is left alone.
        #expect(!phone.log.contains { $0.contains("push") })
        for mirror in [none, unplugged, other, damaged] { await mirror.stop() }

        try phone.write("devices", "A\tunauthorized\n")
        let mirror = mirror(phone)
        mirror.start()
        #expect(await eventually { mirror.state == .waiting(.allow) })
        await mirror.askAgain()
        #expect(phone.log.contains("-s A reconnect"))
        try phone.write("devices", "A\tdevice\n")
        #expect(await eventually { mirror.state == .live })
        await mirror.stop()
    }

    @Test func explainsAPhonePartThatFails() async throws {
        let phone = try await FakeMirrorPhone(refusals: 1000, video: Data()), mirror = mirror(phone)
        try phone.write("fails", "")
        mirror.start()
        #expect(await eventually { if case .failed(let why) = mirror.state { why.contains("no luck") } else { false } })
        await mirror.stop()
    }

    @Test func brokenDataEndsTheSession() async throws {
        let phone = try await FakeMirrorPhone(video: picture()), mirror = mirror(phone)
        mirror.start()
        #expect(await eventually { mirror.state == .live })
        phone.sendControl(Data([0]) + big(UInt32.max))
        #expect(await eventually { mirror.state != .live })
        await mirror.stop()
        #expect(await eventually { !phone.isServerRunning })
    }

    @Test func getsDarkOnlyAfterUnlocking() async throws {
        let phone = try await FakeMirrorPhone(video: picture()), mirror = mirror(phone)
        try phone.write("policy", "showing=true\n")
        mirror.start()
        #expect(await eventually { mirror.state == .live && mirror.isLocked })
        #expect(await eventually { phone.received == MirrorInput.screen(isOn: true).data })
        #expect(mirror.isPhoneScreenOn)
        try phone.write("policy", "showing=false\n")
        #expect(await eventually { phone.received.suffix(2) == MirrorInput.screen(isOn: false).data })
        #expect(!mirror.isLocked)
        await mirror.stop()
    }

    @Test func pausesWhenNobodyUsesIt() async throws {
        let phone = try await FakeMirrorPhone(video: picture()), mirror = mirror(phone, idle: .seconds(1))
        mirror.start()
        #expect(await eventually { mirror.state == .live })
        #expect(await eventually { mirror.state == .paused })
        #expect(await eventually { !phone.isServerRunning })
        phone.hangUp()
        mirror.start()
        #expect(await eventually { mirror.state == .live })
        await mirror.stop()
    }

    @Test func leavingStopsUnlessYouComeBack() async throws {
        let phone = try await FakeMirrorPhone(video: picture()), mirror = mirror(phone)
        mirror.start()
        #expect(await eventually { mirror.state == .live })
        mirror.leave(after: .milliseconds(200))
        mirror.start()
        try await Task.sleep(for: .milliseconds(500))
        #expect(mirror.state == .live)
        mirror.leave(after: .milliseconds(200))
        #expect(await eventually { mirror.state == .off })
    }

    @Test func clipboardFromThePhoneArrives() async throws {
        let phone = try await FakeMirrorPhone(video: picture()), mirror = mirror(phone)
        var text = ""
        mirror.onClipboard = { text = $0 }
        mirror.start()
        #expect(await eventually { mirror.state == .live && !phone.received.isEmpty })
        let copied = Data("മലയാളം 👍".utf8)
        phone.sendControl(Data([1]) + Data(count: 8) + Data([0]) + big(UInt32(copied.count)) + copied)
        #expect(await eventually { text == "മലയാളം 👍" })
        await mirror.stop()
    }
}

@MainActor @Suite struct MirrorSurfaceTests {
    private final class Sent { var all: [MirrorInput] = [] }

    private func surface(_ paste: Duration = .milliseconds(100)) -> (MirrorSurface, Mirror, Sent) {
        let mirror = Mirror { nil }, sent = Sent(), surface = MirrorSurface(mirror: mirror, pasteTime: paste) { sent.all.append($0) }
        surface.frame = NSRect(x: 0, y: 0, width: 447, height: 960)
        surface.pictureChanged(to: CGSize(width: 894, height: 1920))
        _ = surface.becomeFirstResponder()
        return (surface, mirror, sent)
    }
    private func mouse(_ type: NSEvent.EventType, _ x: Double, _ y: Double) -> NSEvent {
        // Without a window, a flipped view takes these as they are.
        NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    private func key(_ type: NSEvent.EventType, _ code: UInt16, _ text: String = "", _ flags: NSEvent.ModifierFlags = [], again: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: again, keyCode: code)!
    }
    private func touches(_ sent: Sent) -> [MirrorInput.Phase] { sent.all.compactMap { if case .touch(let phase, _) = $0 { phase } else { nil } } }

    @Test func tapDragAndEdges() {
        let (surface, _, sent) = surface()
        surface.mouseDown(with: mouse(.leftMouseDown, 100, 100))
        surface.mouseDragged(with: mouse(.leftMouseDragged, 200, 100))
        surface.mouseDragged(with: mouse(.leftMouseDragged, 9000, 100))
        surface.mouseDragged(with: mouse(.leftMouseDragged, 9500, 100))
        surface.mouseUp(with: mouse(.leftMouseUp, 9500, 100))
        #expect(touches(sent) == [.down, .move, .move, .up])
        if case .touch(_, let point)? = sent.all.last { #expect(point.x == 893) }
        surface.rightMouseDown(with: mouse(.rightMouseDown, 10, 10))
        #expect(sent.all.suffix(2) == [.back(isDown: true), .back(isDown: false)])
    }

    @Test func rotatingEndsADrag() {
        let (surface, _, sent) = surface()
        surface.mouseDown(with: mouse(.leftMouseDown, 223.5, 480))
        surface.pictureChanged(to: CGSize(width: 1920, height: 894))
        guard case .touch(.up, let point)? = sent.all.last else { Issue.record("still down"); return }
        #expect(point.width == 1920 && abs(point.x - 960) < 2 && abs(point.y - 447) < 2)
        surface.mouseDragged(with: mouse(.leftMouseDragged, 200, 480))
        surface.mouseUp(with: mouse(.leftMouseUp, 200, 480))
        #expect(sent.all.count == 2)
    }

    @Test func losingFocusReleasesEverything() {
        let (surface, mirror, sent) = surface()
        #expect(mirror.hasKeyboard)
        surface.mouseDown(with: mouse(.leftMouseDown, 100, 100))
        surface.keyDown(with: key(.keyDown, 51))
        surface.keyDown(with: key(.keyDown, 51, again: true))
        _ = surface.resignFirstResponder()
        #expect(touches(sent) == [.down, .up])
        #expect(sent.all.last == .key(isDown: false, code: 67) && sent.all.contains(.key(isDown: true, code: 67, repeats: 1)))
        #expect(!mirror.hasKeyboard)
        surface.keyUp(with: key(.keyUp, 51))
        surface.mouseUp(with: mouse(.leftMouseUp, 100, 100))
        #expect(sent.all.count == 5)
    }

    @Test func commandKeysStayOnTheMac() {
        let (surface, _, sent) = surface()
        for letter in ["q", "w", ",", "1", "r", "h"] { #expect(!surface.performKeyEquivalent(with: key(.keyDown, 0, letter, .command))) }
        surface.keyDown(with: key(.keyDown, 12, "q", .command))
        #expect(sent.all.isEmpty)
        #expect(surface.performKeyEquivalent(with: key(.keyDown, 0, "a", .command)))
        #expect(surface.performKeyEquivalent(with: key(.keyDown, 8, "c", .command)))
        #expect(sent.all == [.key(isDown: true, code: 29, meta: 0x3000), .key(isDown: false, code: 29, meta: 0x3000), .askClipboard(.copy)])
        _ = surface.resignFirstResponder()
        #expect(!surface.performKeyEquivalent(with: key(.keyDown, 8, "c", .command)))
        #expect(sent.all.count == 3)
    }

    @Test func typesEveryLanguageInOrder() async {
        let (surface, _, sent) = surface()
        let none = NSRange(location: NSNotFound, length: 0), long = String(repeating: "a", count: 400)
        surface.insertText("hello", replacementRange: none)
        #expect(sent.all == [.text("hello")])
        // Each paste has to be over before the next input changes the phone's clipboard.
        for text in ["é", "മലയാളം", "b", "👍🏽"] { surface.insertText(text, replacementRange: none) }
        surface.keyDown(with: key(.keyDown, 36))
        surface.insertText(long, replacementRange: none)
        #expect(sent.all.count == 2)
        #expect(await eventually { sent.all.count == 5 })
        #expect(sent.all == [.text("hello"), .setClipboard("é", paste: true), .setClipboard("മലയാളംb👍🏽", paste: true), .key(isDown: true, code: 66), .setClipboard(long, paste: true)])
    }

    @Test func keysGoToTheTextBeingComposed() {
        let (surface, _, sent) = surface()
        surface.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        surface.keyDown(with: key(.keyDown, 125))
        #expect(sent.all.isEmpty)
        surface.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        _ = surface.resignFirstResponder()
        #expect(!surface.hasMarkedText())
    }
}
