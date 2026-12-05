import SwiftUI
import AppKit

/// Legacy colour names over the Moon haze brand.
///
/// Moon haze is the brand: `ThemePalette.moonHaze` is the source of truth, and
/// the app icon and wordmark (`Resources/Branding/`), the site (`app/globals.css`
/// in the private `macget-site` repo, plus `site/index.html`) and the browser
/// extension (`BrowserExtension/shared/theme.css`) derive from it. Run
/// `scripts/render-icons.sh` after changing the SVGs.
///
/// The names below (`amber`, `honey`, `surface`, ...) predate the rebrand. Their
/// asset-catalog colour sets now hold Moon haze values (amber is `ink`, honey is
/// `ink2`, and so on) so existing views pick up the brand without edits; new
/// views read `@Environment(\.theme)` instead.
enum Theme {

    // MARK: - Palette

    enum Palette {
        /// Primary accent: Moon haze `ink`. Also the app-wide `AccentColor`.
        static let amber = Color("BrandAmber")
        /// `ink2`, the near end of `progressGradient`.
        static let honey = Color("BrandHoney")

        /// Window and list background.
        static let surface = Color("SurfaceWarm")
        /// Row-card fill, one step above `surface`.
        static let surfaceElevated = Color("SurfaceWarmElevated")
        /// Hairline borders and inactive progress track.
        static let stroke = Color("SurfaceWarmStroke")

        /// Body text (`text`) and secondary text (`muted`).
        ///
        /// Deliberately *not* `.primary`/`.secondary`: AppKit auto-inverts the
        /// semantic foreground colors to white on a selected table row, which
        /// blanked list rows whose card fill stayed light. These are explicit,
        /// so nothing the selection does can repaint them.
        ///
        static let textPrimary = Color("TextPrimary")
        static let textSecondary = Color("TextSecondary")
        /// Text on an `amber` (`ink`) fill: `onInk`. Ink is dark in Day and
        /// light in Night, so this flips with the appearance.
        static let onAccent = Color(nsColor: NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let hex: UInt32 = dark ? ThemePalette.moonHaze.night.onInk : ThemePalette.moonHaze.day.onInk
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                           green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })

        static let success = Color("StatusSuccess")
        static let error = Color("StatusError")
        static let paused = Color("StatusPaused")
        /// Moon haze `ink2`.
        static let seeding = Color("StatusSeeding")
    }

    /// Fill for progress bars and other "in motion" surfaces.
    static let progressGradient = LinearGradient(
        colors: [Palette.honey, Palette.amber],
        startPoint: .leading,
        endPoint: .trailing
    )

    // MARK: - Metrics

    /// Corner radii, from the mockup's CSS.
    enum Radius {
        static let card: CGFloat = 18
        static let compactGlyph: CGFloat = 9
        static let glyph: CGFloat = 11
        static let button: CGFloat = 9
        static let command: CGFloat = 12
        static let lens: CGFloat = 11
        static let lensChip: CGFloat = 8
        static let row: CGFloat = 11
        static let deck: CGFloat = 14
        static let toast: CGFloat = 14
        static let pill: CGFloat = 999
        /// Legacy views (removed with the three-pane window).
        static let control: CGFloat = 6
    }

    enum Spacing {
        static let windowInset: CGFloat = 24
        static let cardGap: CGFloat = 14
        static let sectionGap: CGFloat = 16
        /// Legacy views (removed with the three-pane window).
        static let rowInset: CGFloat = 12
    }

    enum Size {
        static let commandHeight: CGFloat = 38
        static let commandMaxWidth: CGFloat = 600
        static let toolbarHeight: CGFloat = 58
        static let summaryHeight: CGFloat = 30
        static let heroRail: CGFloat = 6
        static let compactRail: CGFloat = 4
        static let railHead: CGFloat = 12
        static let tickCount = 64
        /// Below this width the Stage drops to one column.
        static let stageSingleColumnWidth: CGFloat = 980
    }

    /// Fixed-size type, as in the mockup.
    enum Typeface {
        static let heroPercent = Font.system(size: 40, weight: .light).monospacedDigit()
        static let heroPercentSign = Font.system(size: 16, weight: .regular)
        static let heroName = Font.system(size: 15, weight: .semibold)
        static let compactName = Font.system(size: 13, weight: .semibold)
        static let body = Font.system(size: 13)
        static let meta = Font.system(size: 12)
        static let metaStrong = Font.system(size: 12, weight: .semibold).monospacedDigit()
        static let small = Font.system(size: 11.5)
        static let pill = Font.system(size: 11.5, weight: .medium)
        static let button = Font.system(size: 12.5, weight: .semibold)
        static let section = Font.system(size: 13, weight: .semibold)
        static let glyphLabel = Font.system(size: 9, weight: .semibold, design: .monospaced)
    }

    // MARK: - File-type tints

    /// Tint for a file-type icon. Moon haze tells kinds apart by tone, not
    /// hue, so the categories alternate between the two inks.
    static func color(for category: FileTypeIcon.Category) -> Color {
        switch category {
        case .video, .app, .pdf, .document: return Palette.amber
        case .audio, .image, .archive, .code, .disk: return Palette.honey
        case .generic:  return .secondary
        }
    }

    // MARK: - Status

    /// Corner badge for terminal/paused states. Active states (downloading,
    /// queued) return nil — their progress is shown by the row's progress track.
    static func statusBadge(_ status: DownloadStatus) -> (symbol: String, color: Color)? {
        switch status {
        case .completed: return ("checkmark", Palette.success)
        case .failed:    return ("exclamationmark", Palette.error)
        case .paused:    return ("pause.fill", Palette.paused)
        case .cancelled: return ("xmark", .secondary)
        case .downloading, .queued: return nil
        }
    }
}
