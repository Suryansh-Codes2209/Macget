import XCTest
@testable import Macget

/// A hand-edited or corrupted settings.json must not smuggle out-of-range
/// thread counts past the clamp the memberwise initializer already applies.
final class AppSettingsDecodeClampTests: XCTestCase {

    private func decode(_ json: String) throws -> AppSettings {
        try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
    }

    func test_threadCountsAboveTheMaximumAreClampedOnDecode() throws {
        let settings = try decode(#"{"defaultThreadCount":9999,"maxConcurrentDownloads":9999}"#)
        XCTAssertEqual(settings.defaultThreadCount, Download.maxThreadCount)
        XCTAssertEqual(settings.maxConcurrentDownloads, Download.maxThreadCount)
    }

    func test_threadCountsBelowOneAreClampedOnDecode() throws {
        let settings = try decode(#"{"defaultThreadCount":0,"maxConcurrentDownloads":-5}"#)
        XCTAssertEqual(settings.defaultThreadCount, 1)
        XCTAssertEqual(settings.maxConcurrentDownloads, 1)
    }

    func test_inRangeThreadCountsDecodeUnchanged() throws {
        let settings = try decode(#"{"defaultThreadCount":6,"maxConcurrentDownloads":3}"#)
        XCTAssertEqual(settings.defaultThreadCount, 6)
        XCTAssertEqual(settings.maxConcurrentDownloads, 3)
    }

    func test_newInstallsUseEveryConnection() {
        XCTAssertEqual(AppSettings().defaultThreadCount, 16)
    }

    func test_missingThreadKeysFallBackToDefaults() throws {
        let settings = try decode("{}")
        XCTAssertEqual(settings.defaultThreadCount, AppSettings().defaultThreadCount)
        XCTAssertEqual(settings.maxConcurrentDownloads, AppSettings().maxConcurrentDownloads)
    }
}
