import XCTest
@testable import Macget

/// The new window lays out every download itself, so it reads `allRows`, which
/// the old sidebar filter and search must never narrow.
@MainActor
final class ListAllRowsTests: XCTestCase {

    func test_allRows_ignoresSelectedFilter() async throws {
        let store = DownloadStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("allrows-\(UUID().uuidString).json"))
        let engine = DownloadEngine(store: store, settings: AppSettings())
        let vm = DownloadListViewModel(engine: engine)
        vm.bootstrap()
        try await Task.sleep(for: .milliseconds(300))

        _ = await engine.add(url: URL(string: "https://example.com/a.zip")!,
                             destinationFolder: FileManager.default.temporaryDirectory, filename: "a.zip",
                             threadCount: 1, startImmediately: false)
        try await Task.sleep(for: .milliseconds(400))

        vm.selectedFilter = .completed
        vm.searchText = "nothing-matches"
        vm.filterRefreshed()

        XCTAssertEqual(vm.rows.count, 0, "the legacy filter still narrows rows")
        XCTAssertEqual(vm.allRows.map(\.filename), ["a.zip"])
    }
}
