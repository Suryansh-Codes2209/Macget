import XCTest
import SwiftUI
@testable import Macget

/// Moon haze is the brand. These pin the approved hex values (so a casual edit
/// can't drift the app away from the icon, site and extension) and the WCAG AA
/// floor every text token has to clear on every surface it sits on.
final class ThemePaletteTests: XCTestCase {

    private let palette = ThemePalette.moonHaze

    func test_moonHaze_dayTokens_matchTheApprovedHex() {
        let d = palette.day
        XCTAssertEqual(d.bg1, 0xE2D8C7)
        XCTAssertEqual(d.bg2, 0xD6CEC1)
        XCTAssertEqual(d.surface, 0xF3EEE5)
        XCTAssertEqual(d.raised, 0xF9F6F0)
        XCTAssertEqual(d.stroke, 0xD3CABB)
        XCTAssertEqual(d.text, 0x232836)
        XCTAssertEqual(d.muted, 0x4A4E5A)
        XCTAssertEqual(d.ink, 0x3A404E)
        XCTAssertEqual(d.ink2, 0x747883)
        XCTAssertEqual(d.haze, 0xA19D98)
        XCTAssertEqual(d.onInk, 0xF3EEE5)
        XCTAssertEqual(d.ok, 0x17602F)
        XCTAssertEqual(d.err, 0x9E2A20)
        XCTAssertEqual(d.pause, 0x6A4400)
        XCTAssertEqual(d.highlightAlpha, 0.70)
        XCTAssertEqual(d.shadow, 0x232836)
        XCTAssertEqual(d.shadowAlpha, 0.16)
        XCTAssertEqual(palette.grainOpacity, 0.065)
    }

    func test_moonHaze_nightTokens_matchTheApprovedHex() {
        let n = palette.night
        XCTAssertEqual(n.bg1, 0x323846)
        XCTAssertEqual(n.bg2, 0x232836)
        XCTAssertEqual(n.surface, 0x2C3240)
        XCTAssertEqual(n.raised, 0x353B49)
        XCTAssertEqual(n.stroke, 0x454B59)
        XCTAssertEqual(n.text, 0xE2D8C7)
        XCTAssertEqual(n.muted, 0xB2ADA6)
        XCTAssertEqual(n.ink, 0xE2D8C7)
        XCTAssertEqual(n.ink2, 0xA19D98)
        XCTAssertEqual(n.haze, 0x747883)
        XCTAssertEqual(n.onInk, 0x232836)
        XCTAssertEqual(n.ok, 0x6CC07B)
        XCTAssertEqual(n.err, 0xF48C79)
        XCTAssertEqual(n.pause, 0xDDA04A)
        XCTAssertEqual(n.highlightAlpha, 0.07)
        XCTAssertEqual(n.shadow, 0x000000)
        XCTAssertEqual(n.shadowAlpha, 0.45)
    }

    func test_glyphTiles_matchTheApprovedHex() {
        let expected: [FileGlyphKind: (UInt32, UInt32, UInt32)] = [
            .video:   (0x3A404E, 0x747883, 0xE2D8C7),
            .archive: (0x747883, 0xA19D98, 0x232836),
            .app:     (0x232836, 0x3A404E, 0xE2D8C7),
            .book:    (0xA19D98, 0xE2D8C7, 0x232836),
            .torrent: (0x3A404E, 0xA19D98, 0xF3EEE5),
            .audio:   (0x747883, 0x3A404E, 0xE2D8C7),
        ]
        XCTAssertEqual(Set(palette.glyphs.keys), Set(FileGlyphKind.allCases))
        for (kind, hex) in expected {
            let g = palette.glyphs[kind]
            XCTAssertEqual(g, ThemePalette.Glyph(from: hex.0, to: hex.1, label: hex.2), "\(kind)")
        }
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
            let texts: [(String, UInt32)] = [("text", s.text), ("muted", s.muted), ("ok", s.ok),
                                             ("err", s.err), ("pause", s.pause)]
            let grounds: [(String, UInt32)] = [("surface", s.surface), ("raised", s.raised), ("bg1", s.bg1)]
            for (t, fg) in texts {
                for (g, bg) in grounds {
                    let ratio = ThemePalette.contrastRatio(fg, bg)
                    XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(name): \(t) on \(g) is \(ratio)")
                }
            }
            XCTAssertGreaterThanOrEqual(ThemePalette.contrastRatio(s.onInk, s.ink), 4.5, "\(name): onInk on ink")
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
    }

    /// The icon and wordmark are recoloured from the palette, not redrawn. The
    /// old amber stops must be gone and the Moon haze ink must be present.
    func test_brandSVGs_useOnlyMoonHazeStops() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let branding = repo.appendingPathComponent("Macget/Resources/Branding")
        guard FileManager.default.fileExists(atPath: branding.path) else {
            throw XCTSkip("source tree not reachable from #filePath")
        }
        for name in ["macget-icon.svg", "macget-wordmark.svg"] {
            let svg = try String(contentsOf: branding.appendingPathComponent(name), encoding: .utf8).uppercased()
            for amber in ["#F7C45E", "#F0A64E", "#E8963C", "#8A4A14"] {
                XCTAssertFalse(svg.contains(amber), "\(name) still uses \(amber)")
            }
            XCTAssertTrue(svg.contains("#3A404E"), "\(name) is missing Moon haze ink")
        }
    }
}
