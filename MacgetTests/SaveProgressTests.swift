import XCTest
@testable import Macget

/// `DownloadStore.saveProgress`: progress saves run beside real state changes
/// and may arrive after one.
final class SaveProgressTests: XCTestCase {

    private func fixture() throws -> (DownloadStore, Download, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macget-progress-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("queue.json")
        let d = Download(url: URL(string: "https://example.com/f.bin")!, destinationFolder: dir, filename: "f.bin",
                         totalBytes: 1000, status: .downloading, supportsRange: true,
                         chunks: [Chunk(startByte: 0, endByte: 999)])
        return (DownloadStore(fileURL: file), d, file)
    }

    private func at(_ bytes: Int64, _ d: Download) -> Download {
        var d = d
        d.chunks[0].bytesWritten = bytes
        return d
    }

    func test_savesARunningDownload() async throws {
        let (store, d, file) = try fixture()
        await store.upsert(d)
        await store.saveProgress(at(400, d))
        await store.flushIfNeeded()
        let onDisk = await DownloadStore(fileURL: file).load()
        XCTAssertEqual(onDisk.first?.bytesDownloaded, 400)
        XCTAssertEqual(onDisk.first?.status, .downloading)
    }

    func test_lateSaveDoesNotUndoAPause() async throws {
        let (store, d, _) = try fixture()
        var paused = at(500, d)
        paused.status = .paused
        await store.upsert(paused)
        await store.saveProgress(at(400, d))
        let rows = await store.load()
        XCTAssertEqual(rows, [paused])
    }

    func test_lateSaveDoesNotBringBackARemovedDownload() async throws {
        let (store, d, _) = try fixture()
        await store.upsert(d)
        await store.delete(d.id)
        await store.saveProgress(at(400, d))
        let rows = await store.load()
        XCTAssertEqual(rows, [])
    }

    func test_flushPartialSaysWhenThePartialIsGone() async throws {
        let (_, d, _) = try fixture()
        let missing = await DownloadFiles.flushPartial(d)
        XCTAssertFalse(missing)
        try Data(count: 1000).write(to: d.partialFileURL)
        let present = await DownloadFiles.flushPartial(d)
        XCTAssertTrue(present)
    }
}
