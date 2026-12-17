import SwiftUI

/// Paper and ink, as data.
///
/// This value is the single source of truth for the brand. The app icon and
/// wordmark (`Resources/Branding/*.svg`), the site, and the browser extension's
/// `theme.css` are all derived from it. Colours are stored as `0xRRGGBB` so the
/// tests can pin the approved hex values and check contrast without going
/// through AppKit.
///
/// The brand is an accent, not a costume: warm paper grounds, near-black ink,
/// hairline borders and one blue (`blue`) for the primary action, progress and
/// selection. Values come from `docs/design/2026-12-friendly-ui/build2.py`.
struct ThemePalette: Equatable, Sendable {
    struct Scheme: Equatable, Sendable {
        /// Window grounds: `paper` behind everything, `paper2` behind the content.
        let paper: UInt32, paper2: UInt32
        /// Grouped surfaces: `sheet` for cards and rows, `sheet2` for bars and footers.
        let sheet: UInt32, sheet2: UInt32
        /// Text, strongest to quietest. All three clear AA on every ground.
        let fg: UInt32, fg2: UInt32, fg3: UInt32
        /// `hair` borders controls, `hair2` borders groups, `rule` divides rows.
        let hair: UInt32, hair2: UInt32, rule: UInt32
        /// `blueInk` for blue text, icons and progress; `blue` for filled buttons
        /// and switches (white text sits on it).
        let blueInk: UInt32, blue: UInt32
        /// Status inks. Always paired with an icon, never colour alone.
        let alarm: UInt32, warn: UInt32
        /// A second, muted data colour (the secondary link) and the empty track.
        let grey: UInt32, cell: UInt32
        /// Blue-tinted grounds: `tint` for an open control, `sel` for the selected row.
        let tint: UInt32, sel: UInt32
    }

    let id: String
    let day: Scheme
    let night: Scheme

    /// Text on a `blue` fill.
    static let onBlue: UInt32 = 0xFFFFFF

    func resolved(for colorScheme: ColorScheme) -> ResolvedTheme {
        ResolvedTheme(scheme: colorScheme == .dark ? night : day, isDark: colorScheme == .dark)
    }

    static let paperInk = ThemePalette(
        id: "paperInk",
        day: Scheme(
            paper: 0xF3F2EE, paper2: 0xFAF9F6,
            sheet: 0xFFFFFF, sheet2: 0xF6F5F1,
            fg: 0x0F0F10, fg2: 0x3E3E44, fg3: 0x55555A,
            hair: 0xCFCDC5, hair2: 0xD9D7D0, rule: 0xE9E7E0,
            blueInk: 0x2440E6, blue: 0x2440E6,
            alarm: 0xB8321A, warn: 0x7A4A00,
            grey: 0x8D8C86, cell: 0xE4E2DB,
            tint: 0xEEF1FE, sel: 0xE6EAFD
        ),
        night: Scheme(
            paper: 0x0F0F10, paper2: 0x18181B,
            sheet: 0x1E1E22, sheet2: 0x141416,
            fg: 0xF3F2EE, fg2: 0xCFCEC8, fg3: 0xA9A8A2,
            hair: 0x3D3D44, hair2: 0x2C2C31, rule: 0x2A2A2F,
            blueInk: 0x8FA2FF, blue: 0x2440E6,
            alarm: 0xFF8F76, warn: 0xE6B35C,
            grey: 0x77766F, cell: 0x34343A,
            tint: 0x1A1F3D, sel: 0x232A52
        )
    )

    // MARK: - Contrast

    /// WCAG 2 relative luminance of an sRGB `0xRRGGBB` colour.
    static func relativeLuminance(_ hex: UInt32) -> Double {
        func channel(_ shift: UInt32) -> Double {
            let c = Double((hex >> shift) & 0xFF) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    /// WCAG 2 contrast ratio between two colours, 1...21.
    static func contrastRatio(_ a: UInt32, _ b: UInt32) -> Double {
        let la = relativeLuminance(a), lb = relativeLuminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}

extension Color {
    /// An opaque sRGB colour from `0xRRGGBB`.
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }
}

/// One scheme of the palette, resolved to SwiftUI colours. Views read this
/// from `@Environment(\.theme)` and never branch on the colour scheme.
struct ResolvedTheme: Equatable {
    let scheme: ThemePalette.Scheme
    let isDark: Bool

    var paper: Color { Color(hex: scheme.paper) }
    var paper2: Color { Color(hex: scheme.paper2) }
    var sheet: Color { Color(hex: scheme.sheet) }
    var sheet2: Color { Color(hex: scheme.sheet2) }
    var fg: Color { Color(hex: scheme.fg) }
    var fg2: Color { Color(hex: scheme.fg2) }
    var fg3: Color { Color(hex: scheme.fg3) }
    var hair: Color { Color(hex: scheme.hair) }
    var hair2: Color { Color(hex: scheme.hair2) }
    var rule: Color { Color(hex: scheme.rule) }
    var blueInk: Color { Color(hex: scheme.blueInk) }
    var blue: Color { Color(hex: scheme.blue) }
    var onBlue: Color { Color(hex: ThemePalette.onBlue) }
    var alarm: Color { Color(hex: scheme.alarm) }
    var warn: Color { Color(hex: scheme.warn) }
    var grey: Color { Color(hex: scheme.grey) }
    var cell: Color { Color(hex: scheme.cell) }
    var tint: Color { Color(hex: scheme.tint) }
    var sel: Color { Color(hex: scheme.sel) }

    /// The soft drop shadow under popovers and floating cards.
    var shadow: Color { Color(hex: 0x0F0F10, opacity: isDark ? 0.5 : 0.12) }
}
