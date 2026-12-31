import CoreImage
import Foundation
import Network
import Synchronization
import Testing
@testable import GlassMTP

private let java = "/Applications/Android Studio.app/Contents/jbr/Contents/Home/bin/java"
private let project = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let classes = project.appending(path: "Android/build/test")

/// Runs the phone app's own server code on this Mac. Build it with `Android/test.sh` first.
@Suite(.enabled(if: FileManager.default.fileExists(atPath: classes.appending(path: "app/glassmtp/link/TestPhone.class").path)))
final class LinkTests {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let code: LinkedPhone
    let server = Process(), stdin = Pipe(), endpoint: NWEndpoint

    init() throws {
        try FileManager.default.createDirectory(at: folder.appending(path: "DCIM"), withIntermediateDirectories: true)
        let text = LinkedPhone.newCode(), output = Pipe()
        code = LinkedPhone(oneTime: text)
        server.executableURL = URL(filePath: java)
        server.arguments = ["-cp", classes.path, "app.glassmtp.link.TestPhone", folder.path, classes.appending(path: "test.keystore").path, text]
        (server.standardInput, server.standardOutput) = (stdin, output)
        try server.run()
        let port = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        endpoint = .hostPort(host: "127.0.0.1", port: try #require(NWEndpoint.Port(port)))
    }

    deinit {
        try? stdin.fileHandleForWriting.close()
        try? FileManager.default.removeItem(at: folder)
    }

    private func phone() throws -> Phone {
        let mac = try SecureLink.pair(endpoint, code: code, name: "Test Mac"), endpoint = endpoint
        return Phone(wireless: { WiFiTransport(link: try SecureLink(endpoint, as: mac, channel: .files)) })
    }

    @Test func onlyLinkedMacsGetIn() throws {
        let stranger = LinkedPhone(id: SecureLink.random(16), secret: SecureLink.random(32))
        #expect(throws: SecureLink.NotLinked.self) { try SecureLink(self.endpoint, as: stranger, channel: .files) }
        let wrong = LinkedPhone.code("ABCDEFGHJKMNPQRT")!
        #expect(throws: SecureLink.NotLinked.self) { try SecureLink.pair(self.endpoint, code: wrong, name: "Test") }
        // The code only links. It never opens files itself.
        #expect(throws: PhoneError.disconnected) { try SecureLink(self.endpoint, as: self.code, channel: .files) }

        var mac = try SecureLink.pair(endpoint, code: code, name: "Test")
        try SecureLink(endpoint, as: mac, channel: .files).close()
        #expect(throws: PhoneError.disconnected) { try SecureLink(self.endpoint, as: mac, channel: .pair) }
        mac.secret[0] ^= 1
        #expect(throws: SecureLink.NotLinked.self) { try SecureLink(self.endpoint, as: mac, channel: .files) }
        #expect(LinkedPhone.code("abcd-efgh jkmn-pqrs") == LinkedPhone(oneTime: "ABCDEFGHJKMNPQRS") && LinkedPhone.code("too short") == nil)
    }

    @Test func onlyConfirmedMacsAndTheSamePhone() throws {
        #expect(throws: SecureLink.Declined.self) { try SecureLink.pair(self.endpoint, code: self.code, name: "Stranger\n") }
        var mac = try SecureLink.pair(endpoint, code: code, name: "Test")
        #expect(mac.certificate?.count == 32)
        try SecureLink(endpoint, as: mac, channel: .files).close()
        // Another device on the network is turned away while still connecting.
        mac.certificate = Data(count: 32)
        #expect(throws: PhoneError.notFound) { try SecureLink(self.endpoint, as: mac, channel: .files) }
    }

    /// Someone on the same network holds as many connections as they can.
    @Test func floodDoesNotKeepAMacOut() throws {
        let mac = try SecureLink.pair(endpoint, code: code, name: "Test")
        let flood = (0..<40).map { _ in NWConnection(to: endpoint, using: .tcp) }
        defer { flood.forEach { $0.cancel() } }
        for connection in flood { connection.start(queue: .global()) }
        Thread.sleep(forTimeInterval: 0.5)
        for _ in 0..<5 { try SecureLink(endpoint, as: mac, channel: .events).close() }
    }

    @Test func endlessLineIsCutOff() throws {
        let link = try SecureLink(endpoint, as: try SecureLink.pair(endpoint, code: code, name: "Test"), channel: .events)
        // Reading must end because the phone hangs up, not because of a timeout.
        for _ in 0..<40 { link.post(Data(repeating: 65, count: 1 << 16)) }
        let start = ContinuousClock.now
        #expect(throws: PhoneError.disconnected) { while true { _ = try link.read(max: 1 << 16, timeout: 20) } }
        #expect(start.duration(to: .now) < .seconds(10))
    }

    @Test func copiesBothWays() async throws {
        let phone = try phone(), info = try await phone.connect(wireless: true)
        #expect(info.isWireless && info.storages.map(\.name) == ["Internal storage"])
        let details = try await phone.details(info.connection)
        #expect(details.name == "Test phone" && details.battery == 77 && details.version == "16")

        // Sizes around the 512-byte and 1 MB steps, where the end of a transfer is easy to get wrong.
        let storage = info.storages[0].id
        for size in [0, 1, 499, 500, 501, 512, 1 << 20, (1 << 20) - 12, 9_000_001] {
            let source = folder.appending(path: "mac-\(size)"), back = folder.appending(path: "back-\(size)")
            let bytes = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
            try bytes.write(to: source)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: source.path)
            try await phone.upload(info.connection, source, name: "é \(size).bin", storage: storage, parent: MTPSession.root,
                                   replacing: nil, flag: CancelFlag()) { _ in }
            let sent = folder.appending(path: "é \(size).bin")
            #expect(try Data(contentsOf: sent) == bytes)
            #expect(try FileManager.default.attributesOfItem(atPath: sent.path)[.modificationDate] as? Date == Date(timeIntervalSince1970: 1_700_000_000))
            let file = try #require(try await phone.list(info.connection, storage: storage, folder: MTPSession.root).first { $0.name == "é \(size).bin" })
            #expect(file.size == Int64(size))
            try await phone.download(info.connection, file, to: back, flag: CancelFlag()) { _ in }
            #expect(try Data(contentsOf: back) == bytes)
        }
    }

    @Test func managesFilesAndStaysInsideTheStorage() async throws {
        let phone = try phone(), info = try await phone.connect(wireless: true), storage = info.storages[0].id
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "outside"), withDestinationURL: URL(filePath: "/etc"))
        try Data([9]).write(to: folder.appending(path: "DCIM/a.jpg"))
        for index in 0..<150 { try Data().write(to: folder.appending(path: "DCIM/\(index).txt")) }

        let root = try await phone.list(info.connection, storage: storage, folder: MTPSession.root)
        #expect(root.map(\.name) == ["DCIM"] && root[0].isFolder)
        let photos = try await phone.list(info.connection, storage: storage, folder: root[0].handle)
        #expect(photos.count == 151)
        // The phone app describes any folder in one go, so nothing is left to read bit by bit.
        #expect(try await phone.outline(info.connection, storage: storage, folder: root[0].handle, fresh: true).rest.isEmpty)
        let photo = try #require(photos.first { $0.name == "a.jpg" })
        #expect(try await phone.thumbnail(info.connection, photo.handle) == Data([1, 2, 3]))

        let made = try await phone.makeFolder(info.connection, "New", storage: storage, parent: root[0].handle)
        try await phone.rename(info.connection, made, to: "Newer")
        try await phone.rename(info.connection, root[0].handle, to: "Photos")
        // Items keep working after the folder around them was renamed.
        try await phone.rename(info.connection, photo.handle, to: "b.jpg")
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "Photos/Newer").path))
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "Photos/b.jpg").path))

        for bad in ["../escaped", "..", "a/b", ""] {
            await #expect(throws: PhoneError.response(0x2002)) { try await phone.rename(info.connection, photo.handle, to: bad) }
            await #expect(throws: PhoneError.response(0x2002)) { _ = try await phone.makeFolder(info.connection, bad, storage: storage, parent: MTPSession.root) }
        }
        try await phone.delete(info.connection, root[0].handle)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Photos").path))
        // Deleted files are forgotten, also those in the folder, even if others take their place.
        try FileManager.default.createDirectory(at: folder.appending(path: "Photos"), withIntermediateDirectories: false)
        try Data([1]).write(to: folder.appending(path: "Photos/b.jpg"))
        await #expect(throws: PhoneError.response(0x2009)) { try await phone.delete(info.connection, photo.handle) }
        #expect(FileManager.default.fileExists(atPath: "/etc/hosts"))
    }

    @Test func stoppingLeavesNothingBehind() async throws {
        let phone = try phone(), info = try await phone.connect(wireless: true)
        let source = folder.appending(path: "big"), flag = CancelFlag()
        try Data(count: 8 << 20).write(to: source)
        await #expect(throws: CancellationError.self) {
            try await phone.upload(info.connection, source, name: "half.bin", storage: info.storages[0].id, parent: MTPSession.root,
                                   replacing: nil, flag: flag) { if $0 > 2 << 20 { flag.cancel() } }
        }
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "half.bin").path))
        // The same connection still works.
        #expect(try await phone.check(info.connection).count == 1)
    }

    @MainActor @Test func passesNotificationsAndRequestsOn() async throws {
        let mac = try SecureLink.pair(endpoint, code: code, name: "Test"), endpoint = endpoint
        let companion = Companion(phone: mac) { try SecureLink(endpoint, as: mac, channel: .events) }
        let work = Task { await companion.run() }
        defer { work.cancel() }
        func wait(_ what: () -> Bool) async throws {
            for _ in 0..<200 where !what() { try await Task.sleep(for: .milliseconds(25)) }
            #expect(what())
        }
        try await wait { companion.notifications.count == 1 && companion.isConnected && !companion.contacts.isEmpty && !companion.conversations.isEmpty && !companion.sims.isEmpty }
        #expect(companion.notifications[0].text == "Hi é" && companion.notifications[0].canReply && companion.allowed.messages)
        #expect(companion.contacts.map(\.name) == ["adam b", "Zoë"] && companion.contacts[0].emails[0].value == "a@b.example")
        #expect(companion.send("Line 1\n\"two\"", to: "+123"))
        try await wait { companion.problem?.contains(#""type":"send""#) == true }
        #expect(companion.problem?.contains(#"\"two\""#) == true)
        #expect(companion.notifications[0].actions == ["Mute"])
        companion.press("Mute", on: companion.notifications[0])
        try await wait { companion.problem == #"{"action":"Mute","id":"a","type":"press"}"# }
        companion.snooze(companion.notifications[0], minutes: 60)
        try await wait { companion.problem == #"{"id":"a","minutes":60,"type":"snooze"}"# }
        companion.dismissAll()
        try await wait { companion.problem == #"{"type":"dismissAll"}"# }
        // A message goes out from the picked SIM, or the one its conversation used, or the phone's usual one.
        #expect(companion.sims.map(\.id) == [3, 5] && companion.sims.map(\.status) == ["No service", "Work · 4G"])
        let open = companion.conversations[0]
        #expect(companion.sim(picked: 3, for: open)?.id == 3 && companion.sim(picked: nil, for: open)?.id == 5)
        #expect(companion.sim(picked: 9, for: nil)?.id == 3)
        #expect(companion.send("Hi", to: "+123", from: companion.sim(picked: nil, for: open)))
        try await wait { companion.problem == #"{"sim":5,"text":"Hi","to":"+123","type":"send"}"# }
        // Opening a conversation marks it as read once.
        companion.markRead()
        #expect(companion.conversations[0].unread == 2)
        companion.thread = 7
        companion.markRead()
        #expect(companion.conversations[0].unread == 0)
        try await wait { companion.problem == #"{"thread":7,"type":"read"}"# }
        companion.delete(nil, in: 7)
        try await wait { companion.problem == #"{"message":0,"thread":7,"type":"deleteMessages"}"# }
        #expect(companion.save(companion.contacts[1], name: "Zoe", phones: [.init(old: "+1 555 0100", new: "")], emails: [.init(old: "", new: "z@b.example")]))
        try await wait { companion.problem == #"{"emails":[{"new":"z@b.example","old":""}],"id":1,"name":"Zoe","phones":[{"new":"","old":"+1 555 0100"}],"type":"saveContact","was":"Zoë"}"# }
        companion.delete(companion.contacts[1])
        try await wait { companion.problem == #"{"id":1,"type":"deleteContact","was":"Zoë"}"# }
        // Losing the phone clears what it showed and is not an error.
        server.terminate()
        try await wait { !companion.isConnected && companion.notifications.isEmpty && companion.contacts.isEmpty && companion.sims.isEmpty }
        #expect(!companion.send("later", to: "+123"))
    }

    @MainActor @Test func codesChangeAndRunOut() async throws {
        var shown: [Companion.ShownCode?] = []
        let nobody = try await Companion.showCodes(life: 0.05, count: 4, grace: 0.02, pause: 0.005, show: { shown.append($0) }) { _ in nil }
        #expect(nobody == nil && shown.count == 5 && shown.last == .some(nil))
        #expect(Set(shown.compactMap { $0?.text }).count == 4)

        // Scanned just before the code changed: still links. Scanned long before: doesn't.
        let mac = LinkedPhone(id: Data(count: 16), secret: Data(count: 32))
        for (delay, links) in [(0.0, true), (0.1, false)] {
            var codes: [String] = [], changed = Date.distantFuture
            let phone = try await Companion.showCodes(life: 0.2, count: 2, grace: 0.05, pause: 0.005, show: {
                if let code = $0?.text { codes.append(code) }
                if codes.count == 2, changed == .distantFuture { changed = .now }
            }) { code in codes.count == 2 && code == codes[0] && Date.now >= changed + delay ? mac : nil }
            #expect((phone != nil) == links)
        }
    }

    /// Pictures like a phone's camera would take of the code on the Mac's screen, read by the phone app's own code.
    @Test func phoneReadsTheCodeOnScreen() throws {
        let code = LinkedPhone.newCode(), width = 1280, height = 720
        let square = CIImage(cgImage: try #require(LinkCode.image(code))).samplingNearest().transformed(by: .init(scaleX: 9, y: 9))
        let table = CIImage(color: CIColor(red: 0.25, green: 0.25, blue: 0.3)).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        func placed(_ image: CIImage, turned: Double = 0, size: Double = 1) -> CIImage {
            let turned = image.transformed(by: CGAffineTransform(rotationAngle: turned).scaledBy(x: size, y: size))
            return turned.transformed(by: .init(translationX: 640 - turned.extent.midX, y: 360 - turned.extent.midY))
        }
        let tilted = square.applyingFilter("CIPerspectiveTransform", parameters: [
            "inputTopLeft": CIVector(x: 440, y: 530), "inputTopRight": CIVector(x: 780, y: 565),
            "inputBottomLeft": CIVector(x: 455, y: 200), "inputBottomRight": CIVector(x: 770, y: 165)])
        let noise = CIFilter(name: "CIRandomGenerator")!.outputImage!.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.25)])
        let pictures = [
            placed(square), placed(square, turned: .pi / 2), placed(square, turned: 0.5), placed(square, size: 0.5), tilted,
            placed(square).applyingGaussianBlur(sigma: 2.5),
            placed(square).applyingFilter("CIExposureAdjust", parameters: ["inputEV": -2.5]),
            noise.composited(over: placed(square)),
        ].map { $0.composited(over: table) } + [table]
        let files = try pictures.enumerated().map { index, picture in
            var grey = Data(count: width * height)
            let image = try #require(CIContext().createCGImage(picture, from: table.extent))
            grey.withUnsafeMutableBytes {
                let canvas = CGContext(data: $0.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
                canvas?.draw(image, in: table.extent)
            }
            let file = folder.appending(path: "picture\(index)")
            try grey.write(to: file)
            return file.path
        }
        let reader = Process(), output = Pipe()
        reader.executableURL = URL(filePath: java)
        reader.arguments = ["-cp", classes.path + ":" + project.appending(path: "Android/libs/zxing-core-3.5.0.jar").path,
                            "app.glassmtp.link.TestQr", "\(width)", "\(height)"] + files
        reader.standardOutput = output
        try reader.run()
        let read = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
        #expect(read == Array(repeating: code, count: pictures.count - 1) + ["null"])
    }
}
