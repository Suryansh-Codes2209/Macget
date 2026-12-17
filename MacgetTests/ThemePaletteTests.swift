import XCTest
import SwiftUI
@testable import Macget

/// Paper and ink is the brand. These pin the approved hex values from the
/// 2026-12 redesign (`docs/design/2026-12-friendly-ui/build2.py`) so a casual
/// edit can't drift the app away from the icon and site, and check the WCAG AA
/// floor every text token has to clear on every surface it sits on.
final class ThemePaletteTests: XCTestCase {

    private let palette = ThemePalette.paperInk

    func test_paperInk_dayTokens_matchTheApprovedHex() {
        let d = palette.day
        XCTAssertEqual(d.paper, 0xF3F2EE)
        XCTAssertEqual(d.paper2, 0xFAF9F6)
        XCTAssertEqual(d.sheet, 0xFFFFFF)
        XCTAssertEqual(d.sheet2, 0xF6F5F1)
        XCTAssertEqual(d.fg, 0x0F0F10)
        XCTAssertEqual(d.fg2, 0x3E3E44)
        XCTAssertEqual(d.fg3, 0x55555A)
        XCTAssertEqual(d.hair, 0xCFCDC5)
        XCTAssertEqual(d.hair2, 0xD9D7D0)
        XCTAssertEqual(d.rule, 0xE9E7E0)
        XCTAssertEqual(d.blueInk, 0x2440E6)
        XCTAssertEqual(d.blue, 0x2440E6)
        XCTAssertEqual(d.alarm, 0xB8321A)
        XCTAssertEqual(d.warn, 0x7A4A00)
        XCTAssertEqual(d.grey, 0x8D8C86)
        XCTAssertEqual(d.cell, 0xE4E2DB)
        XCTAssertEqual(d.tint, 0xEEF1FE)
        XCTAssertEqual(d.sel, 0xE6EAFD)
    }

    func test_paperInk_nightTokens_matchTheApprovedHex() {
        let n = palette.night
        XCTAssertEqual(n.paper, 0x0F0F10)
        XCTAssertEqual(n.paper2, 0x18181B)
        XCTAssertEqual(n.sheet, 0x1E1E22)
        XCTAssertEqual(n.sheet2, 0x141416)
        XCTAssertEqual(n.fg, 0xF3F2EE)
        XCTAssertEqual(n.fg2, 0xCFCEC8)
        XCTAssertEqual(n.fg3, 0xA9A8A2)
        XCTAssertEqual(n.hair, 0x3D3D44)
        XCTAssertEqual(n.hair2, 0x2C2C31)
        XCTAssertEqual(n.rule, 0x2A2A2F)
        XCTAssertEqual(n.blueInk, 0x8FA2FF)
        XCTAssertEqual(n.blue, 0x2440E6)
        XCTAssertEqual(n.alarm, 0xFF8F76)
        XCTAssertEqual(n.warn, 0xE6B35C)
        XCTAssertEqual(n.grey, 0x77766F)
        XCTAssertEqual(n.cell, 0x34343A)
        XCTAssertEqual(n.tint, 0x1A1F3D)
        XCTAssertEqual(n.sel, 0x232A52)
    }

    /// The one blue is the same fill in Day and Night; only its ink (text and
    /// icon) colour lifts at night.
    func test_blueFill_isTheSameInBothSchemes() {
        XCTAssertEqual(palette.day.blue, palette.night.blue)
        XCTAssertEqual(ThemePalette.onBlue, 0xFFFFFF)
    }

    /// Known-good reference pairs, so the helper itself is pinned before it
    /// judges the palette.
    func test_contrastRatio_matchesKnownValues() {
        XCTAssertEqual(ThemePalette.contrastRatio(0x000000, 0xFFFFFF), 21, accuracy: 0.01)
        XCTAssertEqual(ThemePalette.contrastRatio(0xFFFFFF, 0xFFFFFF), 1, accuracy: 0.001)
        XCTAssertEqual(ThemePalette.contrastRatio(0x777777, 0xFFFFFF), 4.48, accuracy: 0.01)
    }

    func test_textPairs_meetAA() {
        for (name, s) in [("day", palette.day), ("night", palette.night)] {
            let texts: [(String, UInt32)] = [("fg", s.fg), ("fg2", s.fg2), ("fg3", s.fg3),
                                             ("blueInk", s.blueInk), ("alarm", s.alarm), ("warn", s.warn)]
            let grounds: [(String, UInt32)] = [("paper", s.paper), ("paper2", s.paper2), ("sheet", s.sheet),
                                               ("sheet2", s.sheet2), ("tint", s.tint), ("sel", s.sel)]
            for (t, fg) in texts {
                for (g, bg) in grounds {
                    let ratio = ThemePalette.contrastRatio(fg, bg)
                    XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(name): \(t) on \(g) is \(ratio)")
                }
            }
            XCTAssertGreaterThanOrEqual(ThemePalette.contrastRatio(ThemePalette.onBlue, s.blue), 4.5,
                                        "\(name): white on the blue button")
        }
    }

    func test_appearanceOverride_mapsToColorScheme() {
        XCTAssertNil(AppearanceOverride.system.colorScheme)
        XCTAssertEqual(AppearanceOverride.day.colorScheme, .light)
        XCTAssertEqual(AppearanceOverride.night.colorScheme, .dark)
        XCTAssertEqual(AppearanceOverride.allCases.map(\.displayName), ["System", "Day", "Night"])
        XCTAssertEqual(AppearanceOverride(rawValue: "night"), .night)
    }

    func test_resolved_picksTheSchemeForTheAppearance() {
        XCTAssertEqual(palette.resolved(for: .light).scheme, palette.day)
        XCTAssertEqual(palette.resolved(for: .dark).scheme, palette.night)
        XCTAssertFalse(palette.resolved(for: .light).isDark)
        XCTAssertTrue(palette.resolved(for: .dark).isDark)
    }

    /// The icon and wordmark are refined, not redrawn: the ink ground, the one
    /// blue, and none of the old Moon haze slate or amber stops.
    func test_brandSVGs_usePaperInkStops() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let branding = repo.appendingPathComponent("Macget/Resources/Branding")
        guard FileManager.default.fileExists(atPath: branding.path) else {
            throw XCTSkip("source tree not reachable from #filePath")
        }
        for name in ["macget-icon.svg", "macget-icon-small.svg", "macget-wordmark.svg"] {
            let svg = try String(contentsOf: branding.appendingPathComponent(name), encoding: .utf8).uppercased()
            for old in ["#F7C45E", "#F0A64E", "#E8963C", "#8A4A14", "#747883", "#3A404E", "#A19D98"] {
                XCTAssertFalse(svg.contains(old), "\(name) still uses \(old)")
            }
            XCTAssertTrue(svg.contains("#2440E6"), "\(name) is missing the brand blue")
            XCTAssertTrue(svg.contains("#8FA2FF"), "\(name) is missing the blue-tinted centre stream")
        }
    }
}
