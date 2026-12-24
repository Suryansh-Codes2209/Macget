import XCTest
@testable import Macget

final class DiskSpaceCheckerTests: XCTestCase {
    /// macOS answers 0 for "important usage" on external drives, and when its
    /// space service fails.
    func test_zeroForImportantUsageFallsBackToTheFreeSpace() {
        XCTAssertEqual(DiskSpaceChecker.available(important: 0, plain: 64_000), 64_000)
        XCTAssertEqual(DiskSpaceChecker.available(important: nil, plain: 64_000), 64_000)
    }

    /// Includes space macOS can free up, so it is the better answer.
    func test_importantUsageComesFirst() {
        XCTAssertEqual(DiskSpaceChecker.available(important: 90_000, plain: 64_000), 90_000)
    }

    func test_aFullDiskIsFull() {
        XCTAssertEqual(DiskSpaceChecker.available(important: 0, plain: 0), 0)
    }

    func test_unknownWhenMacOSCannotSay() {
        XCTAssertNil(DiskSpaceChecker.available(important: nil, plain: nil))
        XCTAssertNil(DiskSpaceChecker.available(important: 0, plain: nil))
    }

    func test_theTemporaryFolderHasSpace() throws {
        XCTAssertGreaterThan(try XCTUnwrap(DiskSpaceChecker.availableBytes(at: FileManager.default.temporaryDirectory)), 0)
    }
}
