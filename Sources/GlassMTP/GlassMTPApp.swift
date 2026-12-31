import SwiftUI
import UserNotifications

@main struct GlassMTPApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("GlassMTP", id: "main") {
            RootView(devices: delegate.devices, updater: delegate.updater).frame(minWidth: 960, minHeight: 560)
        }
        .defaultSize(width: 1240, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appSettings) { Button("Settings…") { delegate.devices.current.page = .settings }.keyboardShortcut(",") }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    delegate.devices.current.page = .settings
                    Task { await delegate.updater.check() }
                }
                .disabled(!delegate.updater.isSetUp)
            }
            CommandGroup(after: .toolbar) {
                ForEach(Array(AppModel.Page.allCases.enumerated()), id: \.element) { index, page in
                    Button(page.rawValue) { delegate.devices.current.page = page }.keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
                }
                Divider()
                Button("Refresh") { Task { await delegate.devices.current.refresh(fresh: true) } }.keyboardShortcut("r")
            }
            CommandMenu("Phones") {
                ForEach(Array(delegate.devices.shown.prefix(9).enumerated()), id: \.element.id) { index, device in
                    Button(device.title) { delegate.devices.select(device) }.keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .control)
                }
                Divider()
                Button("Add Phone…") { delegate.devices.add() }
            }
        }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let updater = Updater()
    let devices: Devices = {
        #if DEBUG
        if let folder = ProcessInfo.processInfo.environment["GLASSMTP_DEMO"] { return .demo(folder: URL(filePath: folder)) }
        #endif
        try? FileManager.default.removeItem(at: AppModel.previews)
        // The Mac side and the record of copied photos are the same for every phone.
        let mac = Pane(isPhone: false, files: Files(phone: Phone())), copied = CopiedPhotos()
        mac.show(Pane.trail(.downloadsDirectory))
        USBTransport.claimArrivals()
        return Devices(phones: (try? Keychain.load()) ?? []) { AppModel(companion: Companion(phone: $0), mac: mac, copied: copied) }
    }()

    func applicationWillFinishLaunching(_ notification: Notification) { UNUserNotificationCenter.current().delegate = self }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let id = response.notification.request.identifier
        await MainActor.run { devices.open(onMac: id) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let queues = devices.all.map(\.queue)
        let mirrors = devices.all.map(\.mirror).filter { $0.state != .off }
        guard queues.contains(where: \.isRunning) else {
            if mirrors.isEmpty { return .terminateNow }
            // The phone gets its screen back first.
            Task {
                for mirror in mirrors { await mirror.stop() }
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        let alert = NSAlert()
        alert.messageText = "Stop copying and quit?"
        alert.informativeText = "Files that haven't finished copying will be left out."
        alert.addButton(withTitle: "Keep Copying")
        alert.addButton(withTitle: "Stop and Quit")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        queues.forEach { $0.cancelAll() }
        // Let the current file stop cleanly so no partial copy is left on the phone.
        Task {
            while queues.contains(where: \.isRunning) { try? await Task.sleep(for: .milliseconds(100)) }
            for mirror in mirrors { await mirror.stop() }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

#if DEBUG
extension Devices {
    static func demo(folder: URL) -> Devices {
        var phones = [AppModel.demo(folder: folder, cable: Cable(serial: "B"), name: "Old phone", companion: Companion()), AppModel.demo(folder: folder, cable: Cable(serial: "A"))]
        let demo = Devices(phones: [LinkedPhone(oneTime: "")], scan: { ["A", "B"] }) { _ in phones.popLast()! }
        demo.update(plugged: ["A"])
        demo.all.append(phones.popLast()!)
        return demo
    }
}

extension AppModel {
    /// The app with a simulated phone and `folder` open on the Mac side, for checking the interface without a cable.
    static func demo(folder: URL, cable: Cable, name: String = "Demo phone", companion: Companion = .demo()) -> AppModel {
        let fake = FakePhone()
        fake.name = name
        let dcim = fake.add("DCIM", folder: true), camera = fake.add("Camera", in: dcim, folder: true)
        let screenshots = fake.add("Screenshots", in: dcim, folder: true)
        for name in ["Download", "Movies", "Music", "Pictures"] { fake.add(name, folder: true) }
        let app = ["Android", "media", "com.whatsapp", "WhatsApp"].reduce(0xFFFF_FFFF) { fake.add($1, in: $0, folder: true) }
        fake.add("WhatsApp Images", in: fake.add("Media", in: app, folder: true), folder: true)
        fake.add("notes.txt", data: Data("Hello from the phone".utf8))
        // Enough older photos to see the gallery read on while scrolling.
        let older = (0..<700).map { index in
            let photo = fake.add("OLD_\(1000 + index).png", in: camera)
            fake.items[photo]?.date = MTPDate.format(Date(timeIntervalSince1970: 1_758_000_000 + Double(index) * 21_600))
            return photo
        }
        for index in 0..<24 {
            let image = NSImage(size: NSSize(width: 320, height: 240), flipped: false) { rect in
                NSGradient(starting: NSColor(hue: Double(index) / 24, saturation: 0.6, brightness: 0.95, alpha: 1),
                           ending: NSColor(hue: Double(index + 5) / 29, saturation: 0.35, brightness: 1, alpha: 1))?.draw(in: rect, angle: -90)
                NSColor(white: 1, alpha: 0.85).setFill()
                NSBezierPath(ovalIn: NSRect(x: 40 + index * 53 % 220, y: 130 + index * 17 % 50, width: 38, height: 38)).fill()
                for hill in 0..<3 {
                    NSColor(hue: Double(index + 6 + hill) / 32, saturation: 0.55, brightness: 0.6 - Double(hill) * 0.17, alpha: 1).setFill()
                    let path = NSBezierPath(), phase = Double(index * (hill + 2))
                    path.move(to: .zero)
                    for x in stride(from: 0.0, through: 320, by: 8) { path.line(to: NSPoint(x: x, y: 105 - Double(hill) * 32 + 24 * sin(x / (48 + Double(hill) * 14) + phase))) }
                    path.line(to: NSPoint(x: 320, y: 0))
                    path.fill()
                }
                return true
            }
            let png = image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:])
            let photo = fake.add("IMG_\(2040 + index).png", in: index < 18 ? camera : screenshots, data: png ?? Data())
            fake.items[photo]?.date = "202603\(10 + index / 7)T0926\(10 + index)"
            for old in stride(from: index, to: older.count, by: 24) { fake.items[older[old]]?.data = png ?? Data() }
        }
        let model = AppModel(phone: Phone { fake }, companion: companion, cable: cable, copied: CopiedPhotos(file: .temporaryDirectory.appending(path: UUID().uuidString)), isPresent: { ProcessInfo.processInfo.environment["GLASSMTP_DEMO_UNPLUGGED"] == nil })
        model.mac.show(Pane.trail(folder))
        model.mirror.showDemo()
        return model
    }
}
#endif
