import AppKit
import AVFoundation
import CryptoKit
import Network
import Observation

/// A connection to the phone part, through adb's port on this Mac.
private final class Wire: Sendable {
    private let connection: NWConnection

    init(port: UInt16) {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: nil, tcp: options))
        connection.stateUpdateHandler = { [weak connection] state in
            // Otherwise it would wait for the port to open.
            if case .waiting = state { connection?.cancel() }
        }
        connection.start(queue: .global(qos: .userInteractive))
    }

    func read(_ count: Int) async throws -> Data {
        var data = Data()
        while data.count < count {
            let most = min(count - data.count, 1 << 18)
            data.append(try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { done in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: most) { data, _, _, _ in
                        if let data, !data.isEmpty { done.resume(returning: data) } else { done.resume(throwing: PhoneError.disconnected) }
                    }
                }
            } onCancel: { connection.cancel() })
        }
        return data
    }

    func number(_ bytes: Int) async throws -> Int { try await read(bytes).reduce(0) { $0 << 8 | Int($1) } }
    func send(_ data: Data) { connection.send(content: data, completion: .idempotent) }
    func close() { connection.cancel() }
}

/// Shows and controls a phone's screen. scrcpy's phone part sends the picture and carries out the input.
@MainActor @Observable final class Mirror {
    enum State: Equatable { case off, starting, live, paused, waiting(Need), failed(String) }
    /// What the user has to do first.
    enum Need: Equatable { case adb, cable, debugging, allow, wifi, pairing }

    nonisolated static let version = "5.2", checksum = "24c077cb675b72adfa759e9d46a561585201a999fba172e196de85c71aae7e56"

    private(set) var state = State.off
    /// Of the picture. Changes when the phone turns.
    private(set) var size = CGSize.zero
    private(set) var isLocked = false
    /// Some phones only allow control after one more setting.
    private(set) var refusesInput = false
    /// The notification that was clicked last leads nowhere.
    private(set) var cannotOpen = false
    /// The Mac's keyboard types on the phone.
    var hasKeyboard = false
    private(set) var isPhoneScreenOn = true
    /// The picture comes over the cable.
    private(set) var isOnCable = false
    @ObservationIgnored let layer = AVSampleBufferDisplayLayer()
    @ObservationIgnored var onClipboard: ((String) -> Void)?

    @ObservationIgnored private let adb: () -> Adb?
    /// The phone on the cable.
    @ObservationIgnored private let serial: () -> String?
    /// The phone's serial number, also while there is no cable.
    @ObservationIgnored private let known: () -> String?
    /// Has the phone turn Wireless debugging on or off. False if it can't.
    @ObservationIgnored private let setWiFi: (Bool) -> Bool
    @ObservationIgnored private var askedForWiFi: ContinuousClock.Instant?
    /// How often it looked for the phone on the network in vain.
    @ObservationIgnored private var looks = 0
    @ObservationIgnored private var hasRenewed = false
    /// What adb calls the phone that is on screen.
    @ObservationIgnored private var device: String?
    @ObservationIgnored private let phonePart: URL?
    @ObservationIgnored private let idleLimit: Duration
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var leaving: Task<Void, Never>?
    @ObservationIgnored private var control: Wire?
    @ObservationIgnored private var format: CMVideoFormatDescription?
    @ObservationIgnored private var needsWholePicture = true
    @ObservationIgnored private var askedForPicture = ContinuousClock.now
    @ObservationIgnored private var lastInput = ContinuousClock.now
    @ObservationIgnored private var wasLive = false
    /// The notification to open once the phone is unlocked.
    @ObservationIgnored private var opening: (key: String, clicked: ContinuousClock.Instant)?
    @ObservationIgnored private var isWanted = false
    /// How many pictures were shown.
    @ObservationIgnored private(set) var pictures = 0

    init(adb: @escaping () -> Adb? = Adb.find, phonePart: URL? = Bundle.main.url(forResource: "scrcpy-server", withExtension: nil),
         idleLimit: Duration = .seconds(600), known: @escaping () -> String? = { nil }, setWiFi: @escaping (Bool) -> Bool = { _ in false }, serial: @escaping () -> String?) {
        (self.adb, self.phonePart, self.idleLimit, self.known, self.setWiFi, self.serial) = (adb, phonePart, idleLimit, known, setWiFi, serial)
        layer.videoGravity = .resizeAspect
    }

    // MARK: Starting and stopping

    func start() {
        leaving?.cancel()
        leaving = nil
        #if DEBUG
        if isDemo { return }
        #endif
        isWanted = true
        guard work == nil else { return }
        lastInput = .now
        work = Task {
            await run()
            work = nil
            // However it ended, unless it starts again right away.
            if askedForWiFi != nil, !(Task.isCancelled && isWanted) {
                askedForWiFi = nil
                _ = setWiFi(false)
            }
            // It was started again while it was still stopping.
            if Task.isCancelled, isWanted { start() }
        }
    }

    /// The phone only asks whether to allow this Mac when it is connected anew.
    func askAgain() async {
        guard let adb = adb(), let serial = serial() else { return }
        _ = try? await adb.run(["-s", serial, "reconnect"])
    }

    /// Lets the phone app turn Wireless debugging on and off. Only possible over the cable. False if the phone refuses.
    func allowWiFi() async -> Bool {
        guard let adb = adb(), let serial = serial() else { return false }
        return (try? await adb.run(["-s", serial, "shell", "pm grant app.glassmtp.link android.permission.WRITE_SECURE_SETTINGS"])) != nil
    }

    /// Stops soon, unless it is started again.
    func leave(after delay: Duration = .seconds(30)) {
        leaving?.cancel()
        leaving = Task {
            try? await Task.sleep(for: delay)
            if !Task.isCancelled { await stop() }
        }
    }

    func stop() async {
        isWanted = false
        work?.cancel()
        control?.close()
        await work?.value
        if !isWanted { state = .off }
    }

    private func run() async {
        var failures = 0
        looks = 0
        if !hasRenewed, let adb = adb() {
            hasRenewed = true
            await adb.renew()
        }
        while !Task.isCancelled {
            wasLive = false
            do {
                try await session()
                state = .paused
                return
            } catch {
                if Task.isCancelled { break }
                if wasLive { failures = 0 }
                switch error {
                case let need as Need:
                    state = .waiting(need)
                    try? await Task.sleep(for: .seconds(2))
                    continue
                case Adb.Problem.notAllowed: state = .waiting(.allow)
                case let failure as Failure where !wasLive:
                    state = .failed(failure.text)
                    return
                default: state = .starting
                }
                failures += 1
                if failures > 5 {
                    state = .failed("The connection keeps breaking. Unplug the cable and plug it in again, or turn Wireless debugging off and on.")
                    return
                }
                try? await Task.sleep(for: .seconds(min(8, 1 << (failures - 1))))
            }
        }
        state = .off
    }

    private struct Failure: Error { let text: String }

    /// The cable if it is there, otherwise Wi-Fi.
    private func locate(_ adb: Adb) async throws -> String {
        if let serial = serial() {
            guard let device = try await adb.devices().first(where: { $0.id == serial }) else { throw Need.debugging }
            switch device.state {
            case .ready: return serial
            case .unauthorized: throw Need.allow
            case .offline: throw Adb.Problem.gone
            }
        }
        guard let known = known() else { throw Need.cable }
        if let id = try await adb.wireless(known) { return id }
        // The name only helps to find it. Its serial number is checked once it is connected.
        guard let service = try await adb.services().first(where: { !$0.isPairing && $0.name.hasPrefix("adb-\(known)-") }) else {
            looks += 1
            // Once, and early, so that it doesn't get in the way of pairing.
            if looks == 5 { await adb.renew() }
            // Not over and over, because the phone may be showing a question about it.
            if askedForWiFi.map({ $0.duration(to: .now) > .seconds(30) }) ?? true { askedForWiFi = setWiFi(true) ? .now : nil }
            throw askedForWiFi == nil ? Need.cable : .wifi
        }
        try? await adb.connect(service.address)
        guard let id = try await adb.wireless(known) else { throw Need.pairing }
        return id
    }

    /// Returns when nobody has used it for a while.
    private func session() async throws {
        guard let adb = adb() else { throw Need.adb }
        let serial = try await locate(adb), isCable = serial == self.serial()
        (device, isOnCable) = (serial, isCable)
        defer { device = nil }
        try Task.checkCancellation()
        guard let phonePart, let bytes = try? Data(contentsOf: phonePart),
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == Self.checksum
        else { throw Failure(text: "Part of GlassMTP is missing or damaged. Install GlassMTP again.") }

        state = .starting
        (isPhoneScreenOn, isLocked, refusesInput) = (true, false, false)
        let name = String(format: "%08x", UInt32.random(in: 0...0x7FFF_FFFF)), place = "/data/local/tmp/glassmtp-\(name).jar"
        var port: UInt16?, isRunning = false
        let server = adb.process(["-s", serial, "shell", "CLASSPATH=\(place)", "app_process", "/", "com.genymobile.scrcpy.Server", Self.version, "scid=\(name)",
                                  "tunnel_forward=true", isCable ? "video_bit_rate=8000000" : "video_bit_rate=4000000", "audio=false", "control=true", "max_size=1920", "video_codec=h264", "keep_active=true",
                                  "power_off_on_close=true", "log_level=info"])
        var wires: [Wire] = []
        let log = Pipe()
        func cleanUp() async {
            log.fileHandleForReading.readabilityHandler = nil
            control = nil
            wires.reversed().forEach { $0.close() }
            if server.isRunning {
                // It puts the phone's screen back by itself when the connections close.
                for _ in 0..<20 where server.isRunning { await Self.pause(100) }
                if server.isRunning { server.terminate() }
            }
            // Not cancelled together with the session.
            await Task.detached { [port, isRunning] in
                if let port { _ = try? await adb.run(["-s", serial, "forward", "--remove", "tcp:\(port)"], timeout: 3) }
                if !isRunning { _ = try? await adb.run(["-s", serial, "shell", "rm", "-f", place], timeout: 3) }
            }.value
        }
        do {
            try await adb.run(["-s", serial, "push", phonePart.path, place], timeout: 30)
            port = UInt16(try await adb.run(["-s", serial, "forward", "tcp:0", "localabstract:scrcpy_\(name)"]).trimmingCharacters(in: .whitespacesAndNewlines))
            guard let open = port else { throw Adb.Problem.failed("no port") }
            try Task.checkCancellation()

            let lines = AsyncStream.makeStream(of: String.self)
            (server.standardInput, server.standardOutput, server.standardError) = (FileHandle.nullDevice, log, log)
            log.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    lines.continuation.finish()
                } else { lines.continuation.yield(String(decoding: data, as: UTF8.self)) }
            }
            try server.run()
            var complaint: String?
            let listening = Task {
                for await text in lines.stream {
                    if text.contains("INJECT_EVENTS") { refusesInput = true }
                    if let line = text.split(separator: "\n").first(where: { $0.contains("ERROR") }), complaint == nil { complaint = String(line.suffix(200)) }
                }
            }
            defer { listening.cancel() }

            // Until the phone part is ready, adb's port hangs up at once.
            let started = ContinuousClock.now
            while wires.isEmpty {
                try Task.checkCancellation()
                let wire = Wire(port: open)
                let slow = Task {
                    try await Task.sleep(for: .seconds(10))
                    wire.close()
                }
                if (try? await wire.read(1)) != nil { wires = [wire] } else {
                    wire.close()
                    guard server.isRunning, started.duration(to: .now) < .seconds(15) else {
                        if isCable, self.serial() == nil { throw Adb.Problem.gone }
                        throw Failure(text: "Your phone didn't start sharing its screen." + (complaint.map { "\n\($0)" } ?? ""))
                    }
                    await Self.pause(100)
                }
                slow.cancel()
            }
            isRunning = true
            let video = wires[0], input = Wire(port: open)
            wires.append(input)
            _ = try await video.read(64) // the phone's name
            guard try await video.read(4) == Data("h264".utf8) else { throw Failure(text: "Your phone can't send its screen in a format GlassMTP reads.") }
            // Both connections are there, so nothing else needs the port.
            _ = try? await adb.run(["-s", serial, "forward", "--remove", "tcp:\(open)"])
            port = nil
            try Task.checkCancellation()
            control = input
            needsWholePicture = true
            layer.sampleBufferRenderer.flush()

            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await self.showPictures(video) }
                group.addTask { try await self.listen(input) }
                group.addTask { try await self.watch(adb, serial) }
                defer { group.cancelAll(); wires.forEach { $0.close() } }
                try await group.next()
            }
        } catch {
            await cleanUp()
            throw error
        }
        await cleanUp()
    }

    /// Also waits in a cancelled task.
    private nonisolated static func pause(_ milliseconds: Int) async { await Task.detached { try? await Task.sleep(for: .milliseconds(milliseconds)) }.value }

    // MARK: From the phone

    private nonisolated func showPictures(_ video: Wire) async throws {
        while true {
            let header = try MirrorHeader(try await video.read(MirrorHeader.size))
            let body = header.length > 0 ? try await video.read(header.length) : Data()
            try await show(header.packet(body))
        }
    }

    private func show(_ packet: MirrorPacket) throws {
        switch packet {
        case .size(let width, let height): size = CGSize(width: width, height: height)
        case .config(let config):
            format = try H264.format(config)
            needsWholePicture = true
        case .frame(let frame, let isKey):
            guard let format, isKey || !needsWholePicture else { return }
            let renderer = layer.sampleBufferRenderer
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush(); needsWholePicture = !isKey }
            // Late pictures are left out rather than shown late.
            guard !needsWholePicture || isKey, renderer.isReadyForMoreMediaData else {
                needsWholePicture = true
                if askedForPicture.duration(to: .now) > .seconds(1) {
                    askedForPicture = .now
                    control?.send(MirrorInput.newPicture.data)
                }
                return
            }
            needsWholePicture = false
            renderer.enqueue(try H264.sample(frame, format))
            wasLive = true
            pictures += 1
            if state != .live { state = .live }
        }
    }

    private nonisolated func listen(_ input: Wire) async throws {
        while true {
            switch try await input.number(1) {
            case 0:
                let length = try await input.number(4)
                guard length <= 1 << 18 else { throw PhoneError.malformed("huge clipboard") }
                let text = length > 0 ? String(decoding: try await input.read(length), as: UTF8.self) : ""
                await MainActor.run { onClipboard?(text) }
            case 1: _ = try await input.read(8)
            case 2:
                _ = try await input.read(2)
                let length = try await input.number(2)
                if length > 0 { _ = try await input.read(length) }
            default: throw PhoneError.malformed("unknown message")
            }
        }
    }

    /// Follows the lock, and returns when nobody has used the phone for a while.
    private func watch(_ adb: Adb, _ serial: String) async throws {
        var last: Bool?, unknown = 0
        while true {
            let locked = try await adb.isLocked(serial)
            if locked == nil { unknown += 1 }
            // The phone's screen stays on while it is locked, because fingerprint readers need it.
            if let now = locked ?? (unknown > 2 ? false : nil), now != last {
                isLocked = now
                setPhoneScreen(on: now)
                last = now
            }
            if last == false { await openClicked(adb, serial) }
            let left = idleLimit - lastInput.duration(to: .now)
            guard left > .zero else { return }
            try await Task.sleep(for: min(left, .seconds(last == false ? 10 : 2)))
        }
    }

    // MARK: To the phone

    /// Does nothing while there is no connection, so that nothing is carried out later by surprise.
    func send(_ input: MirrorInput) {
        guard state == .live, let control else { return }
        lastInput = .now
        control.send(input.data)
    }

    func press(_ code: Int32) {
        send(.key(isDown: true, code: code))
        send(.key(isDown: false, code: code))
    }

    /// Opens a notification as if it had been tapped on the phone, as soon as the phone is there and unlocked.
    func open(_ key: String) {
        (opening, cannotOpen) = ((key, .now), false)
        start()
        guard state == .live, let adb = adb(), let serial = device else { return }
        Task { if (try? await adb.isLocked(serial)) == false { await openClicked(adb, serial) } }
    }

    private func openClicked(_ adb: Adb, _ serial: String) async {
        guard let opening else { return }
        self.opening = nil
        // After a while it would come as a surprise.
        guard opening.clicked.duration(to: .now) < .seconds(120) else { return }
        lastInput = .now
        let answer = try? await adb.run(["-s", serial, "shell", "am start -n app.glassmtp.link/.OpenActivity --es key " + Adb.quote(opening.key)])
        if let answer, !answer.contains("Error") { return }
        // GlassMTP Link isn't there or too old, so at least the app opens. Keys look like "0|com.example.app|…", where 0 is the phone's main user.
        let parts = opening.key.split(separator: "|", maxSplits: 2).map(String.init)
        if parts.count == 3, parts[0] == "0" { send(.startApp(parts[1])) } else { cannotOpen = true }
    }

    func setPhoneScreen(on isOn: Bool) {
        guard let control else { return }
        control.send(MirrorInput.screen(isOn: isOn).data)
        isPhoneScreenOn = isOn
    }

    #if DEBUG
    @ObservationIgnored private var isDemo = false

    /// Shows a made-up picture.
    func showDemo() {
        (isDemo, state, size, isPhoneScreenOn) = (true, .live, CGSize(width: 894, height: 1920), false)
        let image = NSImage(size: NSSize(width: 447, height: 960), flipped: true) { rect in
            NSGradient(starting: .systemIndigo, ending: .systemTeal)?.draw(in: rect, angle: 70)
            "9:41".draw(at: NSPoint(x: 140, y: 120), withAttributes: [.font: NSFont.systemFont(ofSize: 72, weight: .semibold), .foregroundColor: NSColor.white])
            return true
        }
        layer.contents = image
        layer.contentsGravity = .resizeAspect
    }
    #endif
}

extension Mirror.Need: Error {}
