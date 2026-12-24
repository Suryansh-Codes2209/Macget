import XCTest
@testable import Macget

final class EngineRunTests: XCTestCase {

    func test_summary() {
        XCTAssertEqual(EngineRun().summary, "Rust \(RustEngine.version)")
        XCTAssertEqual(EngineRun(transport: "h2").summary, "Rust \(RustEngine.version), h2")
    }

    /// The kind goes into the stats file, so it must never carry a message.
    func test_failureKindNamesTheErrorWithoutItsContents() {
        XCTAssertEqual(EngineRun.failureKind(of: URLError(.timedOut)), "NSURLErrorDomain -1001")
        XCTAssertEqual(EngineRun.failureKind(of: RangeProbeError.httpStatus(404)), "RangeProbeError.httpStatus")
        XCTAssertEqual(EngineRun.failureKind(of: DownloadFileError.finalizeFailed("/Users/me/secret.zip")), "DownloadFileError.finalizeFailed")
        XCTAssertEqual(EngineRun.failureKind(of: CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "/Users/me/secret.zip"])),
                       "NSCocoaErrorDomain 4")
        XCTAssertEqual(EngineRun.failureKind(of: RustEngineError(failure: .init(kind: .tlsCertificate, message: "host.example", httpStatus: nil, pieces: []))),
                       "tls_certificate")
        struct Odd: Error { let path = "/Users/me/secret.zip" }
        XCTAssertFalse(EngineRun.failureKind(of: Odd()).contains("secret"))
    }

    private func stat(_ bytes: Int64) -> EngineStat {
        EngineStat(date: Date(timeIntervalSince1970: 0), app: "1.7.0", result: "completed",
                   bytes: bytes, seconds: 1.5, resumed: false, protocol: "h2", retries: 0, failure: nil)
    }

    private func lines(_ url: URL) throws -> [EngineStat] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { try decoder.decode(EngineStat.self, from: Data($0.utf8)) }
    }

    func test_logAppendsOneLinePerDownload() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stats-\(UUID().uuidString)/s.jsonl")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        await EngineStatsLog(fileURL: url).append(stat(1))
        await EngineStatsLog(fileURL: url).append(stat(2))   // a later launch
        XCTAssertEqual(try lines(url), [stat(1), stat(2)])
    }

    func test_fullLogDropsTheOldestWholeLines() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stats-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let log = EngineStatsLog(fileURL: url, maxBytes: 2_000)
        for i in 1...50 { await log.append(stat(Int64(i))) }
        let kept = try lines(url).map(\.bytes)
        XCTAssertLessThan(kept.count, 50)
        XCTAssertEqual(kept, Array((51 - Int64(kept.count))...50))
        XCTAssertLessThanOrEqual(try Data(contentsOf: url).count, 2_000)
    }
}
