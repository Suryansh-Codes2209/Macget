import XCTest
@testable import Macget

final class DownloadStoreTests: XCTestCase {
    private var dir: URL!
    private var file: URL { dir.appendingPathComponent("queue.json") }

    /// Not created yet, so every save fails, as on a full disk.
    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("macget-store-\(UUID().uuidString)")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func row(_ name: String) -> Download {
        Download(url: URL(string: "https://example.com/\(name)")!, destinationFolder: dir, filename: name)
    }

    private func saved() async throws -> [String] {
        for _ in 0..<60 {
            if let data = try? Data(contentsOf: file) {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                return try decoder.decode([Download].self, from: data).map(\.filename)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return []
    }

    /// The disk was full: the list is saved once there is room, without
    /// another change to it.
    func test_aFailedSaveIsTriedAgain() async throws {
        let store = DownloadStore(fileURL: file, retryDelay: .milliseconds(50))
        await store.upsert(row("a.bin"))
        await store.flushIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let names = try await saved()
        XCTAssertEqual(names, ["a.bin"])
    }

    /// Quitting right after a failed save still tries once more.
    func test_shutdownWritesWhatFailedBefore() async throws {
        let store = DownloadStore(fileURL: file, retryDelay: .seconds(60))
        await store.replaceAllImmediately([row("a.bin")])
        await store.upsert(row("b.bin"))
        await store.flushIfNeeded()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        await store.flushIfNeeded()
        let names = try await saved()
        XCTAssertEqual(names, ["a.bin", "b.bin"])
    }
}
