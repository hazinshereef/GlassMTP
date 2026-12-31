import SwiftUI

struct SettingsPage: View {
    let devices: Devices
    let companion: Companion
    let updater: Updater
    @AppStorage(Theme.key) private var theme = Theme.automatic
    @AppStorage(Glow.key) private var glow = Glow.soft
    @AppStorage(AppModel.usesCableOnly) private var cableOnly = false
    @AppStorage(AppModel.alwaysTakeOver) private var takesOver = false
    @AppStorage(AppModel.showsHomePhotos) private var showsPhotos = true
    @AppStorage(AppModel.showsHomeFolders) private var showsFolders = true
    @AppStorage(AppModel.showsHomeScreen) private var showsScreen = true
    @State private var unlinking: AppModel?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Settings") {}
            ScrollView {
                VStack(spacing: 14) {
                    // First, because the update button and the menu lead here.
                    section("Updates") { UpdateRow(updater: updater, devices: devices) }
                    look
                    home
                    section("Copying") {
                        row("USB Cable Only", "Copy files over the faster cable, never over Wi-Fi") { Toggle("USB Cable Only", isOn: $cableOnly) }
                        Divider()
                        row("Take the phone from macOS", "macOS likes to open plugged-in phones for photo import. GlassMTP then takes over without asking.") {
                            Toggle("Take the phone from macOS", isOn: $takesOver)
                        }
                    }
                    section("Notifications") {
                        row("Show on this Mac", "Your phone's notifications also appear as Mac notifications") { MacNotificationsToggle(title: "Show on this Mac", companion: companion) }
                    }
                    phones
                    section("Phone app on \(devices.current.title)") { PhoneAppInstaller(model: devices.current).id(devices.current.id) }
                    about
                }
                .toggleStyle(.switch).labelsHidden()
                .frame(maxWidth: 720)
                .padding([.horizontal, .bottom], 20)
                .frame(maxWidth: .infinity)
            }
        }
        .unlinking($unlinking)
    }

    private var look: some View {
        section("Look") {
            row("Theme", "Automatic follows your Mac") {
                Picker("Theme", selection: $theme) { ForEach(Theme.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.segmented).fixedSize()
            }
            Divider()
            row("Background colour", glow.rawValue) {
                HStack(spacing: 10) {
                    ForEach(Glow.allCases, id: \.self) { choice in
                        Button { glow = choice } label: {
                            Circle().fill(AngularGradient(colors: choice.colors(isDark: scheme == .dark) + [choice.tint(isDark: scheme == .dark), choice.colors(isDark: scheme == .dark)[0]], center: .center))
                                .frame(width: 26, height: 26)
                                .overlay { Circle().strokeBorder(.primary.opacity(0.2)) }
                                .padding(3)
                                .overlay { if choice == glow { Circle().strokeBorder(.tint, lineWidth: 2) } }
                                .contentShape(.circle)
                        }
                        .buttonStyle(.plain).help(choice.rawValue)
                        .accessibilityLabel(choice.rawValue).accessibilityAddTraits(choice == glow ? .isSelected : [])
                    }
                }
            }
        }
    }

    private var home: some View {
        section("Home screen") {
            row("Recent photos", "The newest photos and videos on your phone") { Toggle("Recent photos", isOn: $showsPhotos) }
            Divider()
            row("Folders on the phone", "Shortcuts to Downloads, Camera, Screenshots, Documents and WhatsApp") { Toggle("Folders on the phone", isOn: $showsFolders) }
            Divider()
            row("Phone Screen button", "Opens your phone's screen on this Mac") { Toggle("Phone Screen button", isOn: $showsScreen) }
        }
    }

    private var phones: some View {
        let linked = devices.shown.filter(\.companion.isLinked)
        return section("Linked phones") {
            ForEach(linked) { device in
                HStack(spacing: 12) {
                    Image(systemName: "smartphone").font(.title2).foregroundStyle(.tint).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(device.title)
                        PhoneStatus(model: device).font(.caption)
                    }
                    Spacer()
                    Button("Unlink…") { unlinking = device }.quietButton()
                }
                Divider()
            }
            row(linked.isEmpty ? "No phone is linked yet" : "Another phone", "Link a phone for messages, notifications, contacts and files over Wi-Fi") {
                Button("Add Phone…") { devices.add() }.quietButton()
            }
        }
    }

    private var about: some View {
        section("About") {
            HStack(spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 72, height: 72).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("GlassMTP").font(.title2.bold())
                    Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–")").foregroundStyle(.secondary).textSelection(.enabled)
                    Text("Made by Hazin Shereef").foregroundStyle(.secondary)
                    Text("Your Android phone's files, photos, messages, notifications, contacts and screen on your Mac, by USB cable or encrypted Wi-Fi.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider()
            row("Credits", "The phone's screen comes through scrcpy by Genymobile, under the Apache License 2.0.") {
                if let license = Bundle.main.url(forResource: "scrcpy-LICENSE", withExtension: "txt") {
                    Button("Show License") { NSWorkspace.shared.open(license) }.quietButton()
                }
            }
        }
    }

    private func section(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func row(_ title: String, _ detail: String, @ViewBuilder _ control: () -> some View) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            control()
        }
    }
}

/// Turns itself off again if macOS doesn't allow notifications.
struct MacNotificationsToggle: View {
    let title: String
    let companion: Companion
    @AppStorage(Companion.showsOnMac) private var isOn = false

    var body: some View {
        Toggle(title, isOn: $isOn).toggleStyle(.switch)
            .onChange(of: isOn) {
                guard isOn else { return }
                Task {
                    guard await !companion.allowOnMac() else { return }
                    isOn = false
                    companion.problem = "macOS doesn't allow GlassMTP to show notifications. You can change that in System Settings, Notifications."
                }
            }
    }
}

extension View {
    /// Asks before unlinking the phone that was put into `phone`.
    func unlinking(_ phone: Binding<AppModel?>) -> some View {
        confirmationDialog("Unlink \(phone.wrappedValue?.title ?? "this phone")?", isPresented: Binding { phone.wrappedValue != nil } set: { if !$0 { phone.wrappedValue = nil } },
                           presenting: phone.wrappedValue) { model in
            Button("Unlink", role: .destructive) {
                model.companion.unlink()
                if model.info?.isWireless == true { Task { await model.reconnect() } }
            }
        } message: { _ in Text("Files over Wi-Fi, messages, notifications and contacts will stop. Unlink this Mac in the phone app too.") }
    }
}
