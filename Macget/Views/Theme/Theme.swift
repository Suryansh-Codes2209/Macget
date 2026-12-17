import SwiftUI

/// Metrics and type for the window. No colours live here.
///
/// `ThemePalette.paperInk` (ThemePalette.swift) is the source of truth for every
/// colour. The app icon and wordmark (`Resources/Branding/`), the site
/// (`app/globals.css` in the private `macget-site` repo) and the browser
/// extension (`BrowserExtension/shared/theme.css`) derive from it. Run
/// `scripts/render-icons.sh` after changing the SVGs. Views read colours from
/// `@Environment(\.theme)`.
///
/// Type is the system font (SF Pro) throughout; changing numbers use
/// `.monospacedDigit()` so they don't jitter.
enum Theme {

    // MARK: - Metrics

    /// Corner radii, from the mockup's CSS.
    enum Radius {
        static let group: CGFloat = 12
        static let inner: CGFloat = 10
        static let button: CGFloat = 7
        static let field: CGFloat = 8
        static let popover: CGFloat = 14
        static let sidebarItem: CGFloat = 7
        static let toast: CGFloat = 12
        static let pill: CGFloat = 999
    }

    enum Spacing {
        /// Content inset from the window edge.
        static let page: CGFloat = 24
        /// Between a section heading and its group.
        static let headingGap: CGFloat = 10
        /// Between sections.
        static let sectionGap: CGFloat = 22
        /// Horizontal padding inside a group's rows.
        static let rowInset: CGFloat = 20
    }

    enum Size {
        static let commandHeight: CGFloat = 32
        static let commandWidth: CGFloat = 360
        static let buttonHeight: CGFloat = 28
        static let heroBar: CGFloat = 8
        static let rowBar: CGFloat = 6
        static let sidebarWidth: CGFloat = 208
        static let sidebarItemHeight: CGFloat = 32
    }

    /// Fixed-size type, as in the mockup.
    enum Typeface {
        static let pageTitle = Font.system(size: 15, weight: .semibold)
        static let heading = Font.system(size: 15, weight: .semibold)
        static let heroName = Font.system(size: 15, weight: .semibold)
        static let rowName = Font.system(size: 13.5, weight: .semibold)
        static let listName = Font.system(size: 13, weight: .medium)
        static let figureLarge = Font.system(size: 30, weight: .semibold).monospacedDigit()
        static let figure = Font.system(size: 22, weight: .semibold).monospacedDigit()
        static let percent = Font.system(size: 15, weight: .semibold).monospacedDigit()
        static let body = Font.system(size: 13)
        static let meta = Font.system(size: 12.5)
        static let metaDigits = Font.system(size: 12.5).monospacedDigit()
        static let small = Font.system(size: 12)
        static let caption = Font.system(size: 11.5)
        static let button = Font.system(size: 13, weight: .medium)
        static let smallButton = Font.system(size: 12.5, weight: .medium)
        static let fileLabel = Font.system(size: 8.5, weight: .bold)
    }
}
