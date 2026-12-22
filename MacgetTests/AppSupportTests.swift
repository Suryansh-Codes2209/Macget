import XCTest
@testable import Macget

/// A test run launches the whole app, so every default location must be a
/// stand-in rather than the user's own folder.
final class AppSupportTests: XCTestCase {

    func test_testRunsNeverUseTheUsersFolder() {
        XCTAssertTrue(AppSupport.isIsolated)
        let real = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].standardizedFileURL.path
        let used = [AppSupport.root, AppSupport.directory, SettingsStore.fileURL, CatalogStore.fileURL,
                    CaptureInbox.defaultDirectory, Aria2Daemon.supportDirectory, MediaToolLocator.appSupportBinDirectory]
        for url in used {
            XCTAssertFalse(url.standardizedFileURL.path.hasPrefix(real), url.path)
        }
    }

    func test_defaultQueueStartsEmpty() async {
        let rows = await DownloadStore().load()
        XCTAssertEqual(rows, [])
    }

    func test_isolatedFolderIsCreated() {
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: AppSupport.directory.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }
}
