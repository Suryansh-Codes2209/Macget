import SwiftUI

/// Metrics and type for the Moon haze window. No colours live here.
///
/// Moon haze is the brand, and `ThemePalette.moonHaze` (ThemePalette.swift) is
/// the source of truth for every colour. The app icon and wordmark
/// (`Resources/Branding/`), the site (`app/globals.css` in the private
/// `macget-site` repo) and the browser extension
/// (`BrowserExtension/shared/theme.css`) derive from it. Run
/// `scripts/render-icons.sh` after changing the SVGs. Views read colours from
/// `@Environment(\.theme)`.
enum Theme {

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
    }

    enum Spacing {
        static let windowInset: CGFloat = 24
        static let cardGap: CGFloat = 14
        static let sectionGap: CGFloat = 16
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
}
