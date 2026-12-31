import AppKit
import Foundation
import Testing
@testable import GlassMTP

/// Uses a real, unlocked phone, and only its Settings: GLASSMTP_PHONE=<serial> swift test --filter RealPhoneTests
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["GLASSMTP_PHONE"] != nil)) struct RealPhoneTests {
    private let serial = ProcessInfo.processInfo.environment["GLASSMTP_PHONE"] ?? "", adb = Adb.find()!

    private func shell(_ command: String) async throws -> String { try await adb.run(["-s", serial, "shell", command], timeout: 20) }
    private func eventually(_ seconds: Double = 5, _ check: () async throws -> Bool) async rethrows -> Bool {
        for _ in 0..<Int(seconds * 10) {
            if try await check() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }
    private func front() async throws -> String {
        try await shell("dumpsys activity activities 2>/dev/null | grep -m1 topResumedActivity | grep -oE '[a-z.]+/[A-Za-z.$]+' || true").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// Only looked at while Settings is in front.
    private func page() async throws -> String {
        try #require(try await front().contains("settings"))
        return try await shell("uiautomator dump /data/local/tmp/glassmtp-ui.xml >/dev/null 2>&1; cat /data/local/tmp/glassmtp-ui.xml; rm -f /data/local/tmp/glassmtp-ui.xml")
    }
    private func boxes(_ page: String) -> [(text: String, name: String, isField: Bool, frame: CGRect)] {
        page.matches(of: /<node [^>]*>/).compactMap { node in
            func value(_ name: String) -> String { node.output.components(separatedBy: " \(name)=\"").dropFirst().first?.components(separatedBy: "\"").first ?? "" }
            let n = value("bounds").matches(of: /\d+/).compactMap { Double($0.output) }
            guard n.count == 4 else { return nil }
            return (value("text"), value("content-desc") + " " + value("resource-id"), value("class").hasSuffix("EditText"), CGRect(x: n[0], y: n[1], width: n[2] - n[0], height: n[3] - n[1]))
        }
    }
    private func mouse(_ type: NSEvent.EventType, _ x: Double, _ y: Double) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    /// Android's own notification about the cable leads to a page in Settings.
    @Test func opensANotification() async throws {
        let part = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Support/scrcpy-server").standardized
        let mirror = Mirror(phonePart: part) { serial }
        mirror.open("-1|android|32|null|1000")
        let isOpen = (try? await eventually(12) { try await front().contains("UsbDetails") }) ?? false
        print("REAL opened:", isOpen, mirror.state, "locked", mirror.isLocked)
        if isOpen { mirror.press(3) }
        await mirror.stop()
        #expect(isOpen)
    }

    @Test func showsAndControlsSettings() async throws {
        let part = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Support/scrcpy-server").standardized
        // Over Wi-Fi it is found the way the app does it.
        let isWireless = try await adb.devices().contains { $0.id == serial && $0.isWireless }, known = isWireless ? try await adb.serial(of: serial) : nil
        let mirror = Mirror(phonePart: part, known: { known }) { isWireless ? nil : serial }
        do { try await control(mirror) } catch {
            await mirror.stop()
            throw error
        }
    }

    private func control(_ mirror: Mirror) async throws {
        let began = ContinuousClock.now
        mirror.start()
        #expect(await eventually(15) { mirror.state == .live }, "\(mirror.state)")
        print("REAL live after", began.duration(to: .now), "size", mirror.size, "locked", mirror.isLocked, "refuses", mirror.refusesInput)
        try #require(!mirror.isLocked && mirror.state == .live)

        _ = try await shell("am start -a android.settings.SETTINGS -f 0x14008000")
        try await Task.sleep(for: .seconds(2))
        let surface = MirrorSurface(mirror: mirror)
        surface.frame = NSRect(x: 0, y: 0, width: mirror.size.width / 2, height: mirror.size.height / 2)
        surface.pictureChanged(to: mirror.size)
        let (width, height) = (surface.bounds.width, surface.bounds.height)

        // Input to the first new picture, on a page that is otherwise still.
        var delays: [Double] = []
        for turn in 0..<20 {
            try await Task.sleep(for: .milliseconds(900))
            let (before, sent) = (mirror.pictures, ContinuousClock.now)
            let point = try #require(MirrorPoint(click: CGPoint(x: width / 2, y: height / 2), in: surface.bounds.size, video: mirror.size, clamped: false))
            mirror.send(.scroll(at: point, x: 0, y: turn % 2 == 0 ? -1 : 1))
            while mirror.pictures == before, sent.duration(to: .now) < .seconds(1) { try await Task.sleep(for: .milliseconds(1)) }
            delays.append(sent.duration(to: .now) / .milliseconds(1))
        }
        let sorted = delays.sorted()
        print("REAL delay ms: median", Int(sorted[10]), "slowest", Int(sorted[19]), "all", sorted.map { Int($0) })

        let main = try await page()
        let whole = try #require(boxes(main).first?.frame), found = boxes(main).filter { ($0.text + $0.name).localizedCaseInsensitiveContains("search") && !$0.frame.isEmpty }
        print("REAL search boxes:", found.map { ($0.text, $0.name, $0.frame) })
        let search = try #require(found.first { $0.name.contains("search_src_text") } ?? found.last)
        let (x, y) = (search.frame.midX / whole.maxX * width, search.frame.midY / whole.maxY * height)
        print("REAL search box at", search.frame, "of", whole)
        surface.mouseDown(with: mouse(.leftMouseDown, x, y))
        try await Task.sleep(for: .milliseconds(60))
        surface.mouseUp(with: mouse(.leftMouseUp, x, y))
        try await Task.sleep(for: .seconds(2))
        print("REAL after the tap:", try await front())
        surface.insertText("battery", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .seconds(1))
        var fields = boxes(try await page()).filter(\.isField).map(\.text)
        print("REAL typed:", fields)
        #expect(fields == ["battery"])

        // Letters the phone can't type by itself are pasted.
        surface.insertText(" é", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .seconds(1))
        fields = boxes(try await page()).filter(\.isField).map(\.text)
        print("REAL pasted:", fields)
        #expect(fields == ["battery é"])

        // Kept here instead of in the Mac's clipboard.
        var copied: String?
        mirror.onClipboard = { copied = $0 }
        surface.selectAll(nil)
        surface.copy(nil)
        #expect(await eventually { copied == "battery é" }, "\(copied ?? "nothing")")

        mirror.press(3)
        #expect(try await eventually { !(try await front()).contains("settings") })
        print("REAL after Home:", try await front())
        surface.close()
        let stopping = ContinuousClock.now
        await mirror.stop()
        print("REAL stopped after", stopping.duration(to: .now))
        #expect(try await shell("ls /data/local/tmp | grep -c glassmtp || true").trimmingCharacters(in: .whitespacesAndNewlines) == "0")
        #expect(!(try await adb.run(["forward", "--list"])).contains("scrcpy"))
    }
}
