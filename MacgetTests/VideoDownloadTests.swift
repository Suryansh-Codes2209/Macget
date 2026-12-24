import XCTest
@testable import Macget

/// A video through `DownloadEngine`: a script plays yt-dlp, and
/// `ScriptedDownloads` the Rust engine.
final class VideoDownloadTests: XCTestCase {
    private var dir: URL!
    private var downloads: URL { dir.appendingPathComponent("Downloads") }
    /// One line per run of the script: `find`, `join` or `whole`.
    private var log: URL { dir.appendingPathComponent("log") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("macget-video-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private static let format = #"{"format_id":"%@","ext":"%@","protocol":"%@","url":"https://cdn.test/%@","filesize":1000,"http_headers":{"User-Agent":"yt"}}"#

    private static func info(protocol p: String = "https") -> String {
        let video = String(format: format, "137", "mp4", p, "video"), sound = String(format: format, "140", "m4a", p, "sound")
        return #"{"title":"Clip","requested_formats":[\#(video),\#(sound)],"requested_downloads":[{"filename":"/x/Clip.mp4","ext":"mp4"}]}"#
    }

    /// Answers `-J` with `info`, joins by putting the streams one after the
    /// other, and "downloads" the word `whole`.
    private func tools(info: String) throws -> MediaTools {
        let answer = dir.appendingPathComponent("info.json"), tool = dir.appendingPathComponent("yt-dlp")
        try Data(info.utf8).write(to: answer)
        try Data("""
        #!/bin/sh
        mode=whole
        while [ $# -gt 0 ]; do
          case "$1" in
            -J) mode=find ;;
            --load-info-json) mode=join; cmp -s "$2" '\(answer.path)' || exit 3 ;;
            -o) out=$(dirname "$2") ;;
            -f) selector=$2 ;;
          esac
          shift
        done
        echo $mode >> '\(log.path)'
        case $mode in
          find) cat '\(answer.path)' ;;
          join) [ "$selector" = 137+140 ] || exit 4
                cat "$out/Clip.f137.mp4" "$out/Clip.f140.m4a" > "$out/Clip.mp4" || exit 5
                echo "$out/Clip.mp4" ;;
          whole) [ -z "$(ls -A "$out")" ] || exit 6
                 printf whole > "$out/Clip.mp4"; echo "$out/Clip.mp4" ;;
        esac
        """.utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        return MediaTools(ytDlp: tool, ffmpegDir: dir, deno: nil, source: .path)
    }

    private func engine(_ scripted: ScriptedDownloads, info: String = info(), resumeOnLaunch: Bool = true) throws -> DownloadEngine {
        let tools = try tools(info: info)
        return DownloadEngine(
            store: DownloadStore(fileURL: dir.appendingPathComponent("queue.json")),
            settings: AppSettings(defaultDestination: downloads, resumeOnLaunch: resumeOnLaunch),
            startSession: scripted.start, mediaTools: { tools }, linkProvider: StubLinkProvider([]), stallRetryDelays: [0.2])
    }

    private func add(to engine: DownloadEngine) async -> UUID {
        await engine.addMedia(pageURL: URL(string: "https://video.test/watch")!, destinationFolder: downloads, title: "Clip")
    }

    private func row(_ engine: DownloadEngine) async -> Download? { await engine.currentDownloads().first }

    private func wait(_ what: String, _ check: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await check() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("timed out: \(what)")
        throw CancellationError()
    }

    private var runs: [String] { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    private var inFolder: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: downloads.path)) ?? []).sorted() }

    func test_streamsComeFromTheRustEngineAndYtDlpJoinsThem() async throws {
        let scripted = ScriptedDownloads()
        let engine = try engine(scripted)
        _ = await add(to: engine)
        try await wait("the end") { await row(engine)?.status.isTerminal == true }
        let done = await row(engine)
        XCTAssertEqual(done?.status, .completed, done?.error ?? "")
        XCTAssertEqual(scripted.specs.map(\.url), ["https://cdn.test/video", "https://cdn.test/sound"])
        XCTAssertEqual(scripted.specs.first?.headers, [["User-Agent", "yt"]])
        XCTAssertEqual(runs, ["find", "join"])
        XCTAssertEqual(inFolder, ["Clip.mp4"], "the work folder is gone")
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent("Clip.mp4")), scripted.body + scripted.body)
        XCTAssertEqual(done?.totalBytes, Int64(scripted.body.count * 2))
        XCTAssertNil(done?.mediaParts)
        await engine.suspendAllForShutdown()
    }

    /// Also over a relaunch: the finished stream isn't downloaded again.
    func test_aPausedVideoCarriesOn() async throws {
        let first = ScriptedDownloads(answers: [.file, .hang])
        var engine = try engine(first)
        let id = await add(to: engine)
        try await wait("the second stream") { first.specs.count == 2 }
        await engine.pause(id)
        let paused = await row(engine)
        XCTAssertEqual(paused?.status, .paused)
        XCTAssertNil(paused?.error)
        XCTAssertEqual(paused?.bytesDownloaded, Int64(first.body.count))
        await engine.suspendAllForShutdown()

        let second = ScriptedDownloads()
        engine = try self.engine(second)
        await engine.loadPersistedAndResume()
        await engine.resume(id)
        try await wait("the end") { await row(engine)?.status.isTerminal == true }
        let done = await row(engine)
        XCTAssertEqual(done?.status, .completed, done?.error ?? "")
        XCTAssertEqual(second.specs.map(\.url), ["https://cdn.test/sound"])
        XCTAssertEqual(runs, ["find", "find", "join"], "a resume asks for new addresses")
        await engine.suspendAllForShutdown()
    }

    func test_aRefusedAddressIsAskedForAgain() async throws {
        let scripted = ScriptedDownloads(answers: [.file, .refuse])
        let engine = try engine(scripted)
        _ = await add(to: engine)
        try await wait("the end") { await row(engine)?.status.isTerminal == true }
        let status = await row(engine)?.status
        XCTAssertEqual(status, .completed)
        XCTAssertEqual(scripted.specs.map(\.url), ["https://cdn.test/video", "https://cdn.test/sound", "https://cdn.test/sound"])
        XCTAssertEqual(runs, ["find", "find", "join"])
        await engine.suspendAllForShutdown()
    }

    func test_refusedTwiceYtDlpDownloadsItItself() async throws {
        let scripted = ScriptedDownloads(answers: [.file, .refuse, .refuse])
        let engine = try engine(scripted)
        _ = await add(to: engine)
        try await wait("the end") { await row(engine)?.status.isTerminal == true }
        let done = await row(engine)
        XCTAssertEqual(done?.status, .completed, done?.error ?? "")
        XCTAssertEqual(runs, ["find", "find", "whole"])
        XCTAssertEqual(inFolder, ["Clip.mp4"])
        await engine.suspendAllForShutdown()
    }

    func test_streamsInFragmentsStayWithYtDlp() async throws {
        let scripted = ScriptedDownloads()
        let engine = try engine(scripted, info: Self.info(protocol: "m3u8_native"))
        _ = await add(to: engine)
        try await wait("the end") { await row(engine)?.status.isTerminal == true }
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent("Clip.mp4")), Data("whole".utf8))
        XCTAssertEqual(scripted.specs.count, 0)
        await engine.suspendAllForShutdown()
    }

    func test_aStalledStreamWaitsAndCarriesOn() async throws {
        let scripted = ScriptedDownloads(answers: [.file, .stall])
        let engine = try engine(scripted)
        _ = await add(to: engine)
        try await wait("the end") { await row(engine)?.status.isTerminal == true }
        let status = await row(engine)?.status
        XCTAssertEqual(status, .completed)
        XCTAssertEqual(scripted.specs.count, 3)
        await engine.suspendAllForShutdown()
    }

    func test_removingAPausedVideoRemovesItsData() async throws {
        let scripted = ScriptedDownloads(answers: [.file, .hang])
        let engine = try engine(scripted)
        let id = await add(to: engine)
        try await wait("the second stream") { scripted.specs.count == 2 }
        await engine.pause(id)
        XCTAssertEqual(inFolder, [".macget-media-\(id.uuidString)"])
        await engine.remove(id)
        XCTAssertEqual(inFolder, [])
        await engine.suspendAllForShutdown()
    }

    func test_cancellingARunningVideoRemovesItsData() async throws {
        let scripted = ScriptedDownloads(then: .hang)
        let engine = try engine(scripted)
        let id = await add(to: engine)
        try await wait("the first stream") { scripted.specs.count == 1 }
        await engine.cancel(id)
        let status = await row(engine)?.status
        XCTAssertEqual(status, .cancelled)
        XCTAssertEqual(inFolder, [])
        await engine.suspendAllForShutdown()
    }

    // MARK: - What yt-dlp found

    private func streams(_ json: String) throws -> [MediaPlan.Stream]? { try MediaPlan(info: Data(json.utf8)).streams }

    func test_readsTwoStreams() throws {
        let streams = try XCTUnwrap(streams(Self.info()))
        XCTAssertEqual(streams.map(\.formatID), ["137", "140"])
        XCTAssertEqual(streams.map(\.filename), ["Clip.f137.mp4", "Clip.f140.m4a"])
        XCTAssertEqual(streams.map(\.size), [1000, 1000])
    }

    func test_oneFileKeepsItsName() throws {
        let one = #"{"requested_downloads":[{"filename":"/x/Some.Clip.mp4","format_id":"18","ext":"mp4","protocol":"https","url":"https://cdn.test/a","available_at":1798053612}]}"#
        let streams = try XCTUnwrap(streams(one))
        XCTAssertEqual(streams.map(\.filename), ["Some.Clip.mp4"])
        XCTAssertEqual(streams.first?.availableAt, Date(timeIntervalSince1970: 1_798_053_612))
    }

    func test_leavesTheRestToYtDlp() throws {
        func one(_ more: String, id: String = "18", url: String = "https://cdn.test/a") -> String {
            #"{"requested_downloads":[{"filename":"/x/a.mp4","format_id":"\#(id)","ext":"mp4","protocol":"https","url":"\#(url)"\#(more)}]}"#
        }
        XCTAssertNotNil(try streams(one("")))
        XCTAssertNil(try streams(one(#","fragments":[{"url":"x"}]"#)))
        XCTAssertNil(try streams(one(#","cookies":"a=b; Domain=.cdn.test"#+"\"")))
        XCTAssertNil(try streams(one("", id: "../../x")))
        XCTAssertNil(try streams(one("", url: "file:///etc/hosts")))
        XCTAssertNil(try streams(#"{"is_live":true,"requested_downloads":[{"filename":"a.mp4","format_id":"1","ext":"mp4","protocol":"https","url":"https://cdn.test/a"}]}"#))
        XCTAssertNil(try streams(#"{"_type":"playlist","entries":[]}"#))
    }
}
