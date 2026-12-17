import SwiftUI

extension EnvironmentValues {
    /// The resolved paper-and-ink tokens for the current appearance.
    @Entry var theme: ResolvedTheme = ThemePalette.paperInk.resolved(for: .light)
}

/// Settings ▸ General ▸ Appearance. Day and Night follow the system unless the
/// user pins one; there is deliberately no theme picker.
enum AppearanceOverride: String, CaseIterable, Identifiable {
    case system, day, night

    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .day:    return .light
        case .night:  return .dark
        }
    }

    var displayName: String {
        switch self {
        case .system: return "System"
        case .day:    return "Day"
        case .night:  return "Night"
        }
    }

    /// `@AppStorage` key shared by the root modifier and Settings.
    static let storageKey = "appearance"
}

/// Applied once at the root of every window, the Settings scene and every
/// sheet (sheets don't reliably inherit `preferredColorScheme`).
struct ThemedRoot: ViewModifier {
    let palette: ThemePalette
    @AppStorage(AppearanceOverride.storageKey) private var appearanceRaw = AppearanceOverride.system.rawValue
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var override: AppearanceOverride { AppearanceOverride(rawValue: appearanceRaw) ?? .system }

    func body(content: Content) -> some View {
        let scheme = override.colorScheme ?? systemScheme
        let theme = palette.resolved(for: scheme)
        return content
            .preferredColorScheme(override.colorScheme)
            .environment(\.theme, theme)
            .environment(\.motion, Motion(reduceMotion: reduceMotion))
            .tint(theme.blue)
    }
}

extension View {
    func themedRoot(_ palette: ThemePalette = .paperInk) -> some View {
        modifier(ThemedRoot(palette: palette))
    }
}
