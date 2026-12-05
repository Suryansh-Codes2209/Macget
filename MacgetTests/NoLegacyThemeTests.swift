import XCTest

/// Every view reads Moon haze through `@Environment(\.theme)`. The old asset
/// catalog names and the accent colour must not creep back.
final class NoLegacyThemeTests: XCTestCase {

    func test_noSourceFile_referencesLegacyTokens() throws {
        let views = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Macget/Views")
        guard let walker = FileManager.default.enumerator(at: views, includingPropertiesForKeys: nil) else {
            throw XCTSkip("source tree not reachable from #filePath")
        }
        let banned = ["Theme.Palette", "BrandAmber", "BrandHoney", "SurfaceWarm", "Color.accentColor"]
        var hits: [String] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for (n, line) in text.components(separatedBy: .newlines).enumerated() {
                for token in banned where line.contains(token) {
                    hits.append("\(url.lastPathComponent):\(n + 1) \(token)")
                }
            }
        }
        XCTAssertEqual(hits, [], hits.joined(separator: "\n"))
    }
}
