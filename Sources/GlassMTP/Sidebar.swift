import SwiftUI

struct Sidebar: View {
    let devices: Devices
    let model: AppModel
    let updater: Updater
    @Namespace private var highlight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(spacing: 4) { ForEach(AppModel.Page.allCases, id: \.self, content: row) }
                .padding(10)
                .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: model.page)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                if let release = updater.release {
                    Button("Update to \(release.version)", systemImage: "arrow.down.circle.fill") { model.page = .settings }.buttonStyle(.glassProminent).frame(maxWidth: .infinity)
                }
                PhoneCard(devices: devices, model: model)
                // Below the card, whose height differs between phones, so that the rows stay where they are.
                if devices.shown.count > 1 { DeviceList(devices: devices) }
            }
            .padding(10)
            .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: devices.shown.map(\.id))
        }
    }

    private func row(_ page: AppModel.Page) -> some View {
        let isOpen = model.page == page, count = count(page)
        return Button { model.page = page } label: {
            HStack(spacing: 10) {
                Image(systemName: page.icon).frame(width: 22).foregroundStyle(isOpen ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                Text(page.rawValue).fontWeight(isOpen ? .semibold : .regular)
                Spacer(minLength: 0)
                if count > 0 { Text(count, format: .number).font(.caption).monospacedDigit().foregroundStyle(.secondary).contentTransition(.numericText()) }
            }
            .padding(.horizontal, 10).frame(height: 34)
            .background {
                if isOpen { RoundedRectangle(cornerRadius: 11).fill(.tint.opacity(0.18)).matchedGeometryEffect(id: "open", in: highlight) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }

    private func count(_ page: AppModel.Page) -> Int {
        switch page {
        case .messages: model.companion.unread.count
        case .notifications: model.companion.notifications.count
        case .transfers: model.queue.transfers.count(where: \.isActive)
        default: 0
        }
    }
}

/// Every phone, to choose the one on screen.
struct DeviceList: View {
    let devices: Devices

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Phones").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10).accessibilityAddTraits(.isHeader)
            ForEach(devices.shown, content: row)
        }
    }

    private func row(_ device: AppModel) -> some View {
        let isOpen = device === devices.current, news = device.companion.unread.count + device.companion.notifications.count
        return Button { devices.select(device) } label: {
            HStack(spacing: 10) {
                Image(systemName: "smartphone").frame(width: 22).foregroundStyle(isOpen ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                VStack(alignment: .leading, spacing: 0) {
                    Text(device.title).fontWeight(isOpen ? .semibold : .regular).lineLimit(1)
                    if device.isCopying { Text("Copying…").font(.caption).foregroundStyle(.secondary) } else { PhoneStatus(model: device).font(.caption) }
                }
                Spacer(minLength: 0)
                if device.needsAnswer, !isOpen {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).accessibilityLabel("Needs your answer")
                } else if news > 0, !isOpen {
                    Text(news, format: .number).font(.caption).monospacedDigit().foregroundStyle(.secondary).accessibilityLabel("\(news) unread")
                }
            }
            .padding(.horizontal, 10).frame(height: 40)
            .background(isOpen ? AnyShapeStyle(.tint.opacity(0.18)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 11))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }
}

/// The phone's connection status and details.
struct PhoneCard: View {
    let devices: Devices
    let model: AppModel
    @State private var unlinking: AppModel?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "smartphone").font(.title2).foregroundStyle(.tint).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.title).fontWeight(.semibold).lineLimit(1)
                    PhoneStatus(model: model).font(.caption)
                }
                Spacer(minLength: 0)
                Menu("Phone Options", systemImage: "ellipsis") {
                    if model.canUseCable { Button("Use Cable Instead") { Task { await model.useCable() } } }
                    if model.companion.isLinked { Button("Unlink Phone…") { unlinking = model } } else {
                        Button("Link over Wi-Fi…") { model.companion.showsLinking = true }
                    }
                    if model.companion.isLinked || devices.shown.count > 1 { Button("Add Another Phone…") { devices.add() } }
                }
                .labelStyle(.iconOnly).menuIndicator(.hidden).buttonStyle(.plain).fixedSize()
            }
            let details = model.info == nil ? nil : model.details, companion = model.companion
            if details != nil || companion.allowed.sims != nil {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 3) {
                    if let details {
                        row("Model", [details.maker.capitalized, details.model].filter { !$0.isEmpty }.joined(separator: " "))
                        if let battery = details.battery { row("Battery", "\(battery)%") }
                        row("Software", details.version)
                        row("Serial", details.serial)
                    }
                    ForEach(companion.sims, content: row)
                    if companion.allowed.sims == false { row("SIMs", "Off in GlassMTP Link") }
                }
                .font(.caption)
            }
        }
        .card(padding: 12)
        .animation(.smooth, value: model.details)
        .animation(.smooth, value: model.companion.sims)
        .unlinking($unlinking)
    }

    private func row(_ sim: Sim) -> some View {
        GridRow {
            Text(sim.title).foregroundStyle(.secondary)
            HStack(spacing: 4) {
                Image(systemName: "cellularbars", variableValue: Double(sim.level) / 4).foregroundStyle(sim.hasService ? .primary : .secondary)
                Text(sim.status).lineLimit(1).truncationMode(.middle)
            }
        }
        .help([sim.carrier, sim.hasService ? "Signal \(sim.level) of 4" : "No service"].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(sim.title).accessibilityValue(sim.hasService ? "\(sim.status), signal \(sim.level) of 4" : sim.status)
    }

    @ViewBuilder private func row(_ title: String, _ value: String) -> some View {
        if !value.isEmpty {
            GridRow {
                Text(title).foregroundStyle(.secondary)
                Text(value).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(value)
            }
        }
    }
}

struct PhoneStatus: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(status.color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(status.text).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private var status: (text: String, color: Color) {
        if let info = model.info { return (info.isWireless ? "Connected over Wi-Fi" : "Connected by cable", .green) }
        if model.isConnecting { return ("Connecting…", .orange) }
        return switch model.status {
        case .notFound: ("Not connected", .gray)
        case .locked: ("Locked or charging", .orange)
        case .notAllowed: ("Files are off on the phone", .orange)
        case .heldByMacOS: ("In use by macOS", .orange)
        case .busy: ("In use by another app", .orange)
        default: ("Reconnecting…", .orange)
        }
    }
}
