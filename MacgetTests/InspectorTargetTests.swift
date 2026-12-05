import XCTest
@testable import Macget

/// The hero's detail reads the inspector, and the old search field still
/// narrows `rows`; the detail must not go blank because of it.
@MainActor
final class InspectorTargetTests: XCTestCase {

    func test_targetRow_survivesASearchThatHidesIt() async throws {
        let store = DownloadStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("inspector-\(UUID().uuidString).json"))
        let engine = DownloadEngine(store: store, settings: AppSettings())
        let vm = DownloadListViewModel(engine: engine)
        let inspector = InspectorModel(engine: engine, list: vm)
        vm.bootstrap()
        try await Task.sleep(for: .milliseconds(300))
        _ = await engine.add(url: URL(string: "https://example.com/hero.iso")!,
                             destinationFolder: FileManager.default.temporaryDirectory, filename: "hero.iso",
                             threadCount: 1, startImmediately: false)
        try await Task.sleep(for: .milliseconds(400))
        let id = try XCTUnwrap(vm.allRows.first?.id)

        inspector.setTarget(id)
        vm.searchText = "something-else"
        vm.filterRefreshed()

        XCTAssertTrue(vm.rows.isEmpty)
        XCTAssertEqual(inspector.targetRow?.id, id)
    }
}
