import SwiftUI

/// Light, dark, or whatever the Mac uses.
enum Theme: String, CaseIterable {
    static let key = "theme"
    case light = "Light", dark = "Dark", automatic = "Automatic"

    /// For the whole app, so that alerts and menus follow too.
    @MainActor func apply() {
        NSApp.appearance = switch self {
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        case .automatic: nil
        }
    }
}

/// The colors that glow behind the glass, and the color of buttons that goes with them.
enum Glow: String, CaseIterable {
    static let key = "glow"
    case soft = "Soft Glows", blue = "Blue", pink = "Pink", green = "Green", plain = "Gray"

    /// Hue and saturation for the top left, the right and the bottom.
    private var spots: [(hue: Double, saturation: Double)] {
        switch self {
        case .soft: [(0.64, 0.9), (0.87, 0.75), (0.47, 0.8)]
        case .blue: [(0.60, 0.9), (0.53, 0.8), (0.66, 0.7)]
        case .pink: [(0.90, 0.75), (0.98, 0.7), (0.80, 0.7)]
        case .green: [(0.42, 0.75), (0.50, 0.8), (0.33, 0.6)]
        case .plain: [(0.62, 0.1), (0.62, 0.06), (0.62, 0.08)]
        }
    }

    func colors(isDark: Bool) -> [Color] {
        spots.map { isDark ? Color(hue: $0.hue, saturation: $0.saturation * 0.85, brightness: 0.52) : Color(hue: $0.hue, saturation: $0.saturation * 0.32, brightness: 0.98) }
    }

    /// Lighter on a dark background, where icons would be hard to see.
    func tint(isDark: Bool) -> Color { isDark ? tint.mix(with: .white, by: 0.22) : tint }

    private var tint: Color {
        switch self {
        case .soft: Color(red: 0.36, green: 0.38, blue: 0.90)
        case .blue: Color(red: 0.10, green: 0.45, blue: 0.88)
        case .pink: Color(red: 0.82, green: 0.24, blue: 0.52)
        case .green: Color(red: 0.05, green: 0.52, blue: 0.40)
        case .plain: Color(red: 0.36, green: 0.41, blue: 0.50)
        }
    }
}

/// The window's background. It stands still, so it costs nothing once drawn.
struct Glows: View {
    @AppStorage(Glow.key) private var glow = Glow.soft
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var isPlain

    var body: some View {
        if isPlain { Color(nsColor: .windowBackgroundColor) } else {
            GeometryReader { area in
                let colors = glow.colors(isDark: scheme == .dark), size = max(area.size.width, area.size.height)
                ZStack {
                    scheme == .dark ? Color(red: 0.07, green: 0.075, blue: 0.11) : Color(red: 0.94, green: 0.945, blue: 0.975)
                    ForEach(Array(zip(colors, [UnitPoint(x: 0.1, y: 0.08), UnitPoint(x: 0.95, y: 0.15), UnitPoint(x: 0.6, y: 1.05)]).enumerated()), id: \.offset) { _, spot in
                        RadialGradient(colors: [spot.0, spot.0.opacity(0)], center: spot.1, startRadius: 0, endRadius: size * 0.55)
                    }
                }
            }
            .accessibilityHidden(true)
        }
    }
}
