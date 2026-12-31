import SwiftUI

struct ScreenPage: View {
    let devices: Devices
    let model: AppModel
    @AppStorage("showsNotificationsBesideScreen") private var showsNotifications = true
    @State private var isPairing = false
    @State private var asksAboutWiFi = false
    private var mirror: Mirror { model.mirror }
    private var isLive: Bool { mirror.state == .live }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Screen", subtitle: subtitle) {
                if isLive, mirror.isOnCable, model.companion.allowed.wifiDebugging == false {
                    Button("Use Without Cable…", systemImage: "wifi") { asksAboutWiFi = true }.quietButton()
                }
                if isLive {
                    Toggle("Phone screen on", isOn: Binding { mirror.isPhoneScreenOn } set: { mirror.setPhoneScreen(on: $0) })
                        .toggleStyle(.switch).controlSize(.small).help("Also show the picture on the phone itself")
                }
                Button(showsNotifications ? "Hide Notifications" : "Show Notifications", systemImage: "sidebar.right") { showsNotifications.toggle() }
                    .labelStyle(.iconOnly).quietButton().help(showsNotifications ? "Hide notifications" : "Show notifications")
            }
            HStack(spacing: 14) {
                VStack(spacing: 12) {
                    phone
                    if isLive { buttons }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if showsNotifications { notifications.frame(width: 290) }
            }
            .padding([.horizontal, .bottom], 20)
        }
        .sheet(isPresented: $isPairing) { PairingSheet(devices: devices) }
        .alert("Show the screen without the cable?", isPresented: $asksAboutWiFi) {
            Button("Allow") {
                Task {
                    if await mirror.allowWiFi() { model.companion.askAllowed() } else {
                        model.companion.problem = "Your phone refused. Some brands first need “USB debugging (Security settings)” in Developer options."
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("GlassMTP Link gets permission to change protected settings on your phone. It only uses it to turn Wireless debugging on while this page is open, and off afterwards.")
        }
        .onAppear { mirror.start() }
        .onDisappear { mirror.leave() }
    }

    private var subtitle: String {
        guard isLive else { return "" }
        return mirror.isLocked ? "Unlock your phone" : mirror.hasKeyboard ? "Your keyboard types on the phone" : "Click the phone to type on it"
    }

    private var phone: some View {
        ZStack {
            if mirror.size != .zero {
                MirrorView(mirror: mirror, size: mirror.size)
                    .aspectRatio(mirror.size, contentMode: .fit)
                    .clipShape(.rect(cornerRadius: 22))
                    .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(mirror.hasKeyboard ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), lineWidth: 2) }
                    .opacity(isLive ? 1 : 0.25)
                    .allowsHitTesting(isLive)
                    .help(isLive ? "Letters that aren't plain English, and emoji, reach the phone through its clipboard" : "")
            }
            if !isLive { status.padding().background(.regularMaterial.opacity(mirror.size == .zero ? 0 : 1), in: .rect(cornerRadius: 18)) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            if isLive, mirror.refusesInput {
                Text("Your phone doesn't allow control yet. In Developer options, turn on “USB debugging (Security settings)”, then restart the phone.")
                    .font(.callout).padding(12).glassEffect(in: .rect(cornerRadius: 14)).frame(maxWidth: 380).padding()
            } else if isLive, mirror.cannotOpen {
                Text("That notification can't be opened from here.").font(.callout).padding(12).glassEffect(in: .rect(cornerRadius: 14)).padding()
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 10) {
            Button("Back", systemImage: "chevron.backward") { mirror.press(4) }.help("Back")
            Button("Home", systemImage: "circle") { mirror.press(3) }.help("Home")
            Button("Recent Apps", systemImage: "square.on.square") { mirror.press(187) }.help("Recent apps")
        }
        .labelStyle(.iconOnly).quietButton().controlSize(.large)
    }

    private var notifications: some View {
        let companion = model.companion
        return ScrollView {
            LazyVStack(spacing: 10) { ForEach(companion.notifications) { NotificationRow(model: model, notification: $0) } }
        }
        .overlay {
            if !companion.isConnected || !companion.allowed.notifications {
                CompanionStatus(companion: companion, isAllowed: companion.allowed.notifications, what: "Notifications")
            } else if companion.notifications.isEmpty { ContentUnavailableView("No notifications", systemImage: "bell") }
        }
        .accessibilityLabel("Notifications")
    }

    @ViewBuilder private var status: some View {
        switch mirror.state {
        case .off, .live, .starting: ProgressView("Opening your phone's screen…")
        case .paused:
            ContentUnavailableView {
                Label("Paused", systemImage: "pause.circle")
            } description: { Text("Nobody used the screen for 10 minutes, so your phone was locked.") } actions: { startButton("Continue") }
        case .failed(let why):
            ContentUnavailableView {
                Label("Can't show the screen", systemImage: "exclamationmark.triangle")
            } description: { Text(why) } actions: { startButton("Try Again") }
        case .waiting(.cable) where devices.unknownOnCable != nil:
            ContentUnavailableView {
                Label("Is \(model.title) on the cable?", systemImage: "cable.connector")
            } description: { Text("A phone is plugged in that GlassMTP doesn't recognise yet. It only asks once. If it is another phone, choose that one in the sidebar.") } actions: {
                Button("Yes, It's This Phone") { Task { await devices.useUnknownForCurrent() } }.buttonStyle(.glassProminent)
            }
        case .waiting(.cable):
            ContentUnavailableView {
                Label("Plug in your phone", systemImage: "cable.connector")
            } description: {
                Text(model.companion.allowed.wifiDebugging == false ? "Once it shows the screen, click “Use Without Cable…”, and it works over Wi-Fi from then on." : "Or use Wi-Fi: on your phone, turn on Wireless debugging in Developer options. The first time, the phone may also have to be paired.")
            } actions: { Button("Pair over Wi-Fi…") { isPairing = true }.quietButton() }
        case .waiting(.wifi):
            ContentUnavailableView {
                Label("Connecting over Wi-Fi…", systemImage: "wifi")
            } description: { Text("If your phone asks about Wireless debugging on this network, choose “Always allow” and tap Allow. Both have to be on the same Wi-Fi.") }
        case .waiting(.pairing):
            ContentUnavailableView {
                Label("Pair your phone", systemImage: "wifi")
            } description: { Text("Your phone is on this Wi-Fi, but doesn't know this Mac yet.") } actions: { Button("Pair over Wi-Fi…") { isPairing = true }.buttonStyle(.glassProminent) }
        case .waiting(.allow):
            ContentUnavailableView {
                Label("Allow this Mac on your phone", systemImage: "hand.tap")
            } description: { Text("Unlock your phone, choose “Always allow from this computer” and tap Allow. If it doesn't ask, turn USB debugging off and on in Developer options.") } actions: {
                Button("Ask Again") { Task { await mirror.askAgain() } }.buttonStyle(.glassProminent)
            }
        case .waiting(.debugging):
            step("Turn on USB debugging", "hammer", """
                On your phone, open Settings, About phone (then Software information on Samsung), and tap Build number seven times. \
                Then turn on USB debugging in Developer options. On Samsung, Auto Blocker has to be off.
                """)
        case .waiting(.adb):
            ContentUnavailableView {
                Label("Install Android's platform tools", systemImage: "arrow.down.circle")
            } description: { Text("GlassMTP uses Google's “adb” to reach the screen. Install Android Studio, or run “brew install android-platform-tools” in Terminal.") }
        }
    }

    private func startButton(_ title: String) -> some View { Button(title) { mirror.start() }.buttonStyle(.glassProminent) }
    private func step(_ title: String, _ icon: String, _ text: String) -> some View { ContentUnavailableView(title, systemImage: icon, description: Text(text)) }
}

/// Finds the phone that shows a pairing code, and asks for the code.
private struct PairingSheet: View {
    let devices: Devices
    @State private var found: [Adb.Service] = []
    @State private var code = ""
    @State private var isBusy = false
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss
    private var isReady: Bool { found.count == 1 && code.wholeMatch(of: /[0-9]{6}/) != nil && !isBusy }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Pair over Wi-Fi").font(.title2.bold())
            Text("1. Connect your phone to the same Wi-Fi as this Mac.\n2. On the phone, open Developer options and tap Wireless debugging. Turn it on.\n3. Tap “Pair device with pairing code”, and leave that page open.\n4. Type the six digits here.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("Code", text: $code).textFieldStyle(.roundedBorder).font(.title3.monospacedDigit()).frame(width: 110).onSubmit(pair)
                if isBusy { ProgressView().controlSize(.small) }
                Text(isBusy ? "Pairing…" : found.isEmpty ? "Looking for a phone that shows a code…" : found.count > 1 ? "Several phones show a code. Close it on the others." : "Found your phone.")
                    .foregroundStyle(.secondary)
            }
            if let problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Pair", action: pair).keyboardShortcut(.defaultAction).disabled(!isReady)
            }
        }
        .padding(22).frame(width: 440)
        .task {
            while !Task.isCancelled {
                if !isBusy { found = ((try? await Adb.find()?.services()) ?? []).filter(\.isPairing) }
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    private func pair() {
        guard isReady, let adb = Adb.find() else { return }
        (isBusy, problem) = (true, nil)
        Task {
            do {
                try await devices.pair(found[0], code: code, with: adb)
                dismiss()
            } catch Devices.PairingProblem.otherPhone {
                problem = "That is another phone than \(devices.current.title). Choose it in the sidebar first."
            } catch Devices.PairingProblem.notReached {
                problem = "Paired, but the phone can't be reached. Turn Wireless debugging off and on, then close this window."
            } catch { problem = "The phone didn't accept the code. Tap “Pair device with pairing code” again for a new one." }
            (isBusy, code) = (false, "")
        }
    }
}
