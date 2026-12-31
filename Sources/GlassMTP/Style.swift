import SwiftUI

extension View {
    /// The frosted panel that content sits on.
    func card(padding: CGFloat = 16) -> some View {
        self.padding(padding).modifier(Frosted())
    }

    /// A frosted panel that fills its part of the page. What scrolls stays inside its corners.
    func panel() -> some View { frame(maxWidth: .infinity, maxHeight: .infinity).clipShape(.rect(cornerRadius: 18)).card(padding: 0) }

    /// Clear glass. With the app's tint it would be filled, and look like the main button.
    func quietButton() -> some View { buttonStyle(.glass).tint(Color?.none) }
}

private struct Frosted: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18), isDark = scheme == .dark
        content
            // The material alone looks gray on a light background.
            .background { shape.fill(.regularMaterial).overlay { shape.fill(.white.opacity(isDark ? 0 : 0.4)) } }
            .overlay { shape.strokeBorder(.white.opacity(isDark ? 0.12 : 0.6)).allowsHitTesting(false) }
    }
}

/// The round tick in the corner of a photo or file.
struct SelectionTick: View {
    let isSelected: Bool, isHovered: Bool
    /// White with a shadow, to be seen on any photo.
    var isOnPhoto = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if isSelected {
                    Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .tint)
                } else if !isOnPhoto {
                    Image(systemName: "circle").foregroundStyle(isHovered ? .primary : .tertiary)
                } else {
                    Image(systemName: "circle").foregroundStyle(.white).background(.black.opacity(0.25), in: .circle).opacity(isHovered ? 1 : 0.7)
                }
            }
            .font(.title2).shadow(color: .black.opacity(isOnPhoto ? 0.3 : 0), radius: 2).padding(8).contentShape(.rect)
        }
        .buttonStyle(.plain).help(isSelected ? "Deselect" : "Select")
    }
}

struct PageHeader<Trailing: View>: View {
    let title: String
    var subtitle = ""
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            Text(title).font(.title.bold()).lineLimit(1).accessibilityAddTraits(.isHeader)
            Text(subtitle).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).contentTransition(.numericText())
            Spacer(minLength: 0)
            trailing
        }
        .frame(minHeight: 32)
        .padding(.horizontal, 20).padding(.vertical, 14)
    }
}

/// A colored circle with initials. The same name always gets the same color.
struct Avatar: View {
    let name: String
    var size: CGFloat = 32
    /// Instead of initials.
    var icon: String?

    static func initials(_ name: String) -> String {
        let letters = name.split(separator: " ").compactMap(\.first).filter(\.isLetter)
        return letters.isEmpty ? "#" : String([letters.first, letters.count > 1 ? letters.last : nil].compactMap(\.self)).uppercased()
    }

    var body: some View {
        let hue = Double(name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF } % 360) / 360
        Group { if let icon { Image(systemName: icon) } else { Text(Self.initials(name)) } }
            .font(.system(size: size * 0.38, weight: .semibold)).frame(width: size, height: size)
            .background(Color(hue: hue, saturation: 0.75, brightness: 0.85).opacity(0.35), in: .circle)
            .accessibilityHidden(true)
    }
}

struct BatteryRing: View {
    let level: Int
    @State private var shown = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle().stroke(.quaternary, lineWidth: 8)
            Circle().trim(from: 0, to: shown).stroke(level > 20 ? Color.green : .red, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: 0) {
                Text("\(level)%").font(.title3.bold()).monospacedDigit()
                Text("Battery").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(width: 84, height: 84)
        .padding(4)
        .task(id: level) { withAnimation(reduceMotion ? nil : .smooth(duration: 0.9)) { shown = Double(level) / 100 } }
        .accessibilityElement()
        .accessibilityLabel("Battery").accessibilityValue("\(level) percent")
    }
}

/// Where copies from the phone go: the folder that is open on the Mac side.
struct DestinationMenu: View {
    let model: AppModel

    static let places: [(name: String, icon: String, url: URL)] = [
        ("Downloads", "arrow.down.circle", .downloadsDirectory), ("Desktop", "menubar.dock.rectangle", .desktopDirectory),
        ("Documents", "doc", .documentsDirectory), ("Pictures", "photo", .picturesDirectory),
        ("Movies", "film", .moviesDirectory), ("Home", "house", .homeDirectory),
    ]

    var body: some View {
        Menu {
            ForEach(Self.places, id: \.name) { place in
                Button(place.name, systemImage: place.icon) { model.mac.show(Pane.trail(place.url)) }
            }
            Divider()
            Button("Other Folder…", action: choose)
        } label: { Label(model.mac.crumbs.last?.name ?? "Downloads", systemImage: "folder").lineLimit(1) }
            .quietButton()
            .fixedSize()
            .help("Copies go to this folder on your Mac")
            .accessibilityLabel("Copy to \(model.mac.crumbs.last?.name ?? "Downloads")")
    }

    private func choose() {
        let panel = NSOpenPanel()
        (panel.canChooseDirectories, panel.canChooseFiles, panel.canCreateDirectories, panel.prompt) = (true, false, true, "Choose")
        if panel.runModal() == .OK, let url = panel.url { model.mac.show(Pane.trail(url)) }
    }
}
