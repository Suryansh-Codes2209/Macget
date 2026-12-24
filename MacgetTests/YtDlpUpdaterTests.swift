import os
import XCTest
@testable import Macget

final class YtDlpUpdaterTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("macget-ytdlp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: dir) }

    /// Tools are scripts that print a version, and a release is one of those.
    private struct World: Sendable {
        let dir: URL
        let asked = OSAllocatedUnfairLock(initialState: 0)
        /// How far the clock is ahead.
        let ahead = OSAllocatedUnfairLock(initialState: TimeInterval(0))
        let answers = OSAllocatedUnfairLock(initialState: true)

        var bin: URL { dir.appendingPathComponent("bin") }
        var bundled: URL { dir.appendingPathComponent("bundled") }
        var installed: URL { bin.appendingPathComponent("yt-dlp") }

        static func script(_ version: String) -> Data { Data("#!/bin/sh\necho \(version)\n".utf8) }

        func updater(offers version: String, body: Data? = nil, checksum: String? = nil) throws -> YtDlpUpdater {
            try Self.script("2026.06.09").write(to: bundled)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bundled.path)
            let release = dir.appendingPathComponent("release")
            try (body ?? Self.script(version)).write(to: release)
            let sum = try checksum ?? YtDlpUpdater.sha256(of: release)
            return YtDlpUpdater(directory: bin, sources: .init(
                latest: { [asked, answers] in
                    asked.withLock { $0 += 1 }
                    guard answers.withLock({ $0 }) else { throw URLError(.notConnectedToInternet) }
                    return .init(version: version, url: release, sha256: sum)
                },
                fetch: { [dir] in
                    let copy = dir.appendingPathComponent(UUID().uuidString)
                    try FileManager.default.copyItem(at: $0, to: copy)
                    return copy
                },
                version: { await YtDlp.version(of: $0) },
                current: { [installed, bundled] in
                    FileManager.default.fileExists(atPath: installed.path) ? installed : bundled
                },
                installed: {}
            ), now: { [ahead] in Date() + ahead.withLock { $0 } })
        }

        func pass(hours: Double) { ahead.withLock { $0 += hours * 3600 } }
        var checks: Int { asked.withLock { $0 } }
        var leftovers: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: bin.path)) ?? []).filter { $0 != "yt-dlp" && $0 != ".yt-dlp-checked" }
        }
    }

    func test_aNewerReleaseIsInstalledAndRuns() async throws {
        let world = World(dir: dir)
        let updater = try world.updater(offers: "2026.12.12")
        let isNew = await updater.updateAfterFailure(since: Date())
        XCTAssertTrue(isNew)
        let version = await YtDlp.version(of: world.installed)
        XCTAssertEqual(version, "2026.12.12")
        XCTAssertEqual(world.leftovers, [])
    }

    func test_theSameVersionIsNotFetchedAgain() async throws {
        let world = World(dir: dir)
        let updater = try world.updater(offers: "2026.06.09")
        let isNew = await updater.updateAfterFailure(since: .distantPast)
        XCTAssertFalse(isNew)
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.installed.path))
    }

    func test_aFileWithAnotherChecksumIsNotUsed() async throws {
        let world = World(dir: dir)
        let updater = try world.updater(offers: "2026.12.12", checksum: String(repeating: "0", count: 64))
        let isNew = await updater.updateAfterFailure(since: .distantPast)
        XCTAssertFalse(isNew)
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.installed.path))
    }

    func test_aFileThatDoesNotRunIsNotUsed() async throws {
        let world = World(dir: dir)
        let updater = try world.updater(offers: "2026.12.12", body: Data("#!/bin/sh\nexit 1\n".utf8))
        let isNew = await updater.updateAfterFailure(since: .distantPast)
        XCTAssertFalse(isNew)
        XCTAssertFalse(FileManager.default.fileExists(atPath: world.installed.path))
        XCTAssertEqual(world.leftovers, [])
    }

    func test_asksOnceADayAndAfterAFailureOnceAnHour() async throws {
        let world = World(dir: dir)
        let updater = try world.updater(offers: "2026.06.09")
        func settle() async { _ = await updater.updateAfterFailure(since: .distantFuture) }
        await updater.checkIfDue(); await settle()
        XCTAssertEqual(world.checks, 1)
        await updater.checkIfDue(); await settle()
        XCTAssertEqual(world.checks, 1)
        world.pass(hours: 2)
        await updater.checkIfDue()
        XCTAssertEqual(world.checks, 1, "a day hasn't passed")
        await settle()
        XCTAssertEqual(world.checks, 2, "a failure asks sooner")
        world.pass(hours: 25)
        await updater.checkIfDue(); await settle()
        XCTAssertEqual(world.checks, 3)
    }

    func test_offlineDoesNotCountAsACheck() async throws {
        let world = World(dir: dir)
        let updater = try world.updater(offers: "2026.12.12")
        world.answers.withLock { $0 = false }
        var isNew = await updater.updateAfterFailure(since: .distantPast)
        XCTAssertFalse(isNew)
        world.answers.withLock { $0 = true }
        isNew = await updater.updateAfterFailure(since: .distantPast)
        XCTAssertTrue(isNew)
    }

    // MARK: - Trying again

    private let old = MediaTools(ytDlp: URL(fileURLWithPath: "/old"), ffmpegDir: nil, deno: URL(fileURLWithPath: "/deno"), source: .bundled)
    private let new = MediaTools(ytDlp: URL(fileURLWithPath: "/new"), ffmpegDir: nil, deno: nil, source: .appSupport)

    func test_aFailedRunIsRepeatedWithTheNewerVersion() async throws {
        let updater = try World(dir: dir).updater(offers: "2026.12.12")
        let used = try await YtDlp.run(old, updater: updater, newTools: { [new] in new }) { tools in
            if tools.ytDlp.path == "/old" { throw MediaError.ytDlpFailed(status: 1, message: "HTTP Error 403") }
            return tools
        }
        XCTAssertEqual(used.ytDlp.path, "/new")
        XCTAssertEqual(used.deno?.path, "/deno", "the runtime fetched for the first run is kept")
    }

    func test_withoutANewerVersionTheFailureStands() async throws {
        let updater = try World(dir: dir).updater(offers: "2026.06.09")
        var runs = 0
        do {
            _ = try await YtDlp.run(old, updater: updater, newTools: { [new] in new }) { _ in
                runs += 1
                throw MediaError.ytDlpFailed(status: 1, message: "Private video")
            } as Int
            XCTFail("must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Private video"))
        }
        XCTAssertEqual(runs, 1)
    }

    // MARK: - Pure parts

    func test_comparesVersions() {
        XCTAssertTrue(YtDlpUpdater.isNewer("2026.12.12", than: "2026.06.09"))
        XCTAssertTrue(YtDlpUpdater.isNewer("2026.12.12.1", than: "2026.12.12"))
        XCTAssertFalse(YtDlpUpdater.isNewer("2026.06.09", than: "2026.06.09"))
        XCTAssertFalse(YtDlpUpdater.isNewer("2026.06.09", than: "2026.12.12"))
    }

    func test_readsGitHubsAnswer() throws {
        func answer(_ url: String, digest: String = "\"sha256:ABC1\"") -> Data {
            Data(#"{"tag_name":"2026.12.12","assets":[{"name":"yt-dlp","digest":"sha256:0","browser_download_url":"https://x.test"},{"name":"yt-dlp_macos","digest":\#(digest),"browser_download_url":"\#(url)"}]}"#.utf8)
        }
        let good = "https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.12/yt-dlp_macos"
        XCTAssertEqual(try YtDlpUpdater.parseRelease(answer(good)),
                       .init(version: "2026.12.12", url: URL(string: good)!, sha256: "abc1"))
        XCTAssertThrowsError(try YtDlpUpdater.parseRelease(answer("https://example.test/yt-dlp_macos")))
        XCTAssertThrowsError(try YtDlpUpdater.parseRelease(answer(good, digest: "null")), "no checksum, no update")
    }
}
