import SwiftUI

/// The kind of tile a file is drawn on. Tiles are cut from the five Moon haze
/// stops and told apart by tone and label, never by hue.
enum FileGlyphKind: String, CaseIterable, Hashable, Sendable {
    case video, archive, app, book, torrent, audio
}

/// Moon haze, as data.
///
/// This value is the single source of truth for the brand. The app icon and
/// wordmark (`Resources/Branding/*.svg`), the site, and the browser extension's
/// `theme.css` are all derived from it. Colours are stored as `0xRRGGBB` so the
/// tests can pin the approved hex values and check contrast without going
/// through AppKit.
struct ThemePalette: Equatable, Sendable {
    struct Scheme: Equatable, Sendable {
        let bg1: UInt32, bg2: UInt32            // window ground gradient, top to bottom
        let surface: UInt32, raised: UInt32     // card gradient runs raised (top) to surface (bottom)
        let stroke: UInt32
        let text: UInt32, muted: UInt32
        let ink: UInt32, ink2: UInt32, haze: UInt32
        let onInk: UInt32                       // text on an ink fill
        let ok: UInt32, err: UInt32, pause: UInt32
        let highlightAlpha: Double              // white inner top highlight
        let shadow: UInt32, shadowAlpha: Double
    }
    struct Glyph: Equatable, Sendable { let from: UInt32, to: UInt32, label: UInt32 }

    let id: String
    let day: Scheme
    let night: Scheme
    let glyphs: [FileGlyphKind: Glyph]          // same in Day and Night
    let grainOpacity: Double

    func resolved(for colorScheme: ColorScheme) -> ResolvedTheme {
        ResolvedTheme(scheme: colorScheme == .dark ? night : day,
                      glyphs: glyphs,
                      grainOpacity: grainOpacity,
                      isDark: colorScheme == .dark)
    }

    static let moonHaze = ThemePalette(
        id: "moonHaze",
        day: Scheme(
            bg1: 0xE2D8C7, bg2: 0xD6CEC1,
            surface: 0xF3EEE5, raised: 0xF9F6F0,
            stroke: 0xD3CABB,
            text: 0x232836, muted: 0x4A4E5A,
            ink: 0x3A404E, ink2: 0x747883, haze: 0xA19D98,
            onInk: 0xF3EEE5,
            ok: 0x17602F, err: 0x9E2A20, pause: 0x6A4400,
            highlightAlpha: 0.70,
            shadow: 0x232836, shadowAlpha: 0.16
        ),
        night: Scheme(
            bg1: 0x323846, bg2: 0x232836,
            surface: 0x2C3240, raised: 0x353B49,
            stroke: 0x454B59,
            text: 0xE2D8C7, muted: 0xB2ADA6,
            ink: 0xE2D8C7, ink2: 0xA19D98, haze: 0x747883,
            onInk: 0x232836,
            ok: 0x6CC07B, err: 0xF48C79, pause: 0xDDA04A,
            highlightAlpha: 0.07,
            shadow: 0x000000, shadowAlpha: 0.45
        ),
        glyphs: [
            .video:   Glyph(from: 0x3A404E, to: 0x747883, label: 0xE2D8C7),
            .archive: Glyph(from: 0x747883, to: 0xA19D98, label: 0x232836),
            .app:     Glyph(from: 0x232836, to: 0x3A404E, label: 0xE2D8C7),
            .book:    Glyph(from: 0xA19D98, to: 0xE2D8C7, label: 0x232836),
            .torrent: Glyph(from: 0x3A404E, to: 0xA19D98, label: 0xF3EEE5),
            .audio:   Glyph(from: 0x747883, to: 0x3A404E, label: 0xE2D8C7),
        ],
        grainOpacity: 0.065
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
    let glyphs: [FileGlyphKind: ThemePalette.Glyph]
    let grainOpacity: Double
    let isDark: Bool

    var bg1: Color { Color(hex: scheme.bg1) }
    var bg2: Color { Color(hex: scheme.bg2) }
    var surface: Color { Color(hex: scheme.surface) }
    var raised: Color { Color(hex: scheme.raised) }
    var stroke: Color { Color(hex: scheme.stroke) }
    var text: Color { Color(hex: scheme.text) }
    var muted: Color { Color(hex: scheme.muted) }
    var ink: Color { Color(hex: scheme.ink) }
    var ink2: Color { Color(hex: scheme.ink2) }
    var haze: Color { Color(hex: scheme.haze) }
    var onInk: Color { Color(hex: scheme.onInk) }
    var ok: Color { Color(hex: scheme.ok) }
    var err: Color { Color(hex: scheme.err) }
    var pause: Color { Color(hex: scheme.pause) }
    /// The white inner top highlight that lights a card from above.
    var highlight: Color { Color.white.opacity(scheme.highlightAlpha) }
    var shadow: Color { Color(hex: scheme.shadow, opacity: scheme.shadowAlpha) }

    var groundGradient: LinearGradient {
        LinearGradient(colors: [bg1, bg2], startPoint: .top, endPoint: .bottom)
    }
    var cardGradient: LinearGradient {
        LinearGradient(colors: [raised, surface], startPoint: .top, endPoint: .bottom)
    }
    var railGradient: LinearGradient {
        LinearGradient(colors: [ink2, ink], startPoint: .leading, endPoint: .trailing)
    }

    /// The tile gradient (150°, top-left to bottom-right) and label colour.
    func glyph(_ kind: FileGlyphKind) -> (gradient: LinearGradient, label: Color) {
        let g = glyphs[kind] ?? glyphs[.archive]!
        // 150° in CSS runs from the top-left-ish corner to the bottom-right-ish.
        let gradient = LinearGradient(colors: [Color(hex: g.from), Color(hex: g.to)],
                                      startPoint: UnitPoint(x: 0.21, y: 0.0),
                                      endPoint: UnitPoint(x: 0.79, y: 1.0))
        return (gradient, Color(hex: g.label))
    }
}
