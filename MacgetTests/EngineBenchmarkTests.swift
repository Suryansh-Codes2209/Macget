import XCTest
import CryptoKit
import Darwin
@testable import Macget

/// Headless benchmark of the app's own download jobs for `engine/bench/run.sh`:
/// `DownloadCoordinator`, or `RustDownloadJob` with `MACGET_BENCH_ENGINE=rust`.
///
/// Skipped unless `MACGET_BENCH_URL` reaches the test runner, so normal test
/// runs and CI are unaffected. xcodebuild forwards `TEST_RUNNER_<NAME>` as
/// `<NAME>`:
///
///     TEST_RUNNER_MACGET_BENCH_URL=http://127.0.0.1:18080/gen/1073741824.bin \
///     TEST_RUNNER_MACGET_BENCH_CONNS=16 \
///     TEST_RUNNER_MACGET_BENCH_OUT=/tmp/swift.json \
///     xcodebuild test-without-building … -only-testing:MacgetTests/EngineBenchmarkTests
///
/// Inputs: `MACGET_BENCH_URL`, `MACGET_BENCH_CONNS` (default 8),
/// `MACGET_BENCH_ENGINE` (`swift`, the default, or `rust`),
/// `MACGET_BENCH_BOND` (comma-separated BSD names, default route first),
/// `MACGET_BENCH_OUT` (JSON path), `MACGET_BENCH_DIR` (download folder),
/// `MACGET_BENCH_KEEP=1` (keep the downloaded file).
///
/// Output has the same fields as `macget-rs get --json`. CPU and peak RSS are
/// for the whole test process, which is the hosted Macget app plus XCTest:
/// CPU is a delta over the download, but `peak_rss_kb` is the process peak, so
/// it includes the app's own baseline (`baseline_rss_kb` records it).
final class EngineBenchmarkTests: XCTestCase {
    private struct StaticLinks: LinkProvider {
        let links: [NetworkLink]
        func usableLinks() async -> [NetworkLink] { links }
    }

    /// Resumes once with the first terminal state.
    private actor Finish {
        private var result: Download?
        private var waiter: CheckedContinuation<Download, Never>?

        func report(_ d: Download) {
            guard result == nil, d.status.isTerminal else { return }
            result = d
            waiter?.resume(returning: d)
            waiter = nil
        }

        func wait() async -> Download {
            if let result { return result }
            return await withCheckedContinuation { waiter = $0 }
        }
    }

    private static func rusage() -> rusage {
        var r = Darwin.rusage()
        getrusage(RUSAGE_SELF, &r)
        return r
    }

    private static func ms(_ t: timeval) -> Double { Double(t.tv_sec) * 1000 + Double(t.tv_usec) / 1000 }

    private static func residentKB() -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int(info.resident_size / 1024) : -1
    }

    private static func sha256(of url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        while let data = try fh.read(upToCount: 4 << 20), !data.isEmpty { hasher.update(data: data) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func test_benchmarkDownload() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env["MACGET_BENCH_URL"], let url = URL(string: raw) else {
            throw XCTSkip("Benchmark: set TEST_RUNNER_MACGET_BENCH_URL to run")
        }
        let engine = try XCTUnwrap(HTTPEngine(rawValue: env["MACGET_BENCH_ENGINE"] ?? "swift"), "unknown engine")
        let conns = Int(env["MACGET_BENCH_CONNS"] ?? "") ?? 8
        let bond = (env["MACGET_BENCH_BOND"] ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }
        guard engine == .swift || bond.isEmpty else { throw XCTSkip("Bonded downloads never run on Rust in the app") }
        let dir = env["MACGET_BENCH_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("macget-bench")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let capsURL = dir.appendingPathComponent(".bench-hostcaps-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: capsURL) }

        var download = Download(url: url, destinationFolder: dir, filename: "\(engine)-\(UUID().uuidString).bin")
        download.threadCount = conns

        // Bonding: the default route stays on URLSession, the others go through
        // NWPinnedTransport — exactly the engine's wiring with bonding on.
        var linkProvider: LinkProvider?
        var pinned: (any PinnedTransport)?
        var bonding = BondingSettings()
        if !bond.isEmpty {
            let links = bond.enumerated().map { i, name in
                NetworkLink(id: name, displayName: name, kind: .other, addresses: [], isDefaultRoute: i == 0)
            }
            linkProvider = StaticLinks(links: links)
            pinned = NWPinnedTransport()
            bonding = BondingSettings(enabled: true)
        }

        let finish = Finish()
        let job: any HTTPDownloadJob
        switch engine {
        case .swift:
            // The session DownloadEngine builds from default settings.
            job = DownloadCoordinator(
                download: download,
                session: URLSessionFactory.makeSession(),
                hostCapStore: HostCapStore(fileURL: capsURL),
                linkProvider: linkProvider,
                pinnedTransport: pinned,
                bonding: bonding,
                systemProxyCheck: { _ in false },
                onStateChange: { await finish.report($0) },
                onSnapshot: { _ in }
            )
        case .rust:
            // No fallback: a download Rust can't do must fail here, not be
            // timed as Swift.
            job = RustDownloadJob(
                download: download,
                hostCapStore: HostCapStore(fileURL: capsURL),
                onStateChange: { await finish.report($0) },
                onSnapshot: { _ in }
            )
        }

        let baselineRSS = Self.residentKB()
        let ru0 = Self.rusage()
        let clock = ContinuousClock()
        let t0 = clock.now
        await job.start()
        let final = await finish.wait()
        let wall = t0.duration(to: clock.now)
        let ru1 = Self.rusage()

        XCTAssertEqual(final.status, .completed, final.error ?? "no error")
        guard final.status == .completed else { return }

        let wallMs = Double(wall.components.seconds) * 1000 + Double(wall.components.attoseconds) / 1e15
        let file = final.destinationURL
        let bytes = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? -1
        let sha = try Self.sha256(of: file)
        if env["MACGET_BENCH_KEEP"] != "1" { try? FileManager.default.removeItem(at: file) }
        let inspection = await job.inspectionSnapshot()

        let megabits: Double = Double(bytes) * 8 / 1e6
        let mbps: Double = (megabits / (wallMs / 1000) * 100).rounded() / 100
        let userMs: Double = (Self.ms(ru1.ru_utime) - Self.ms(ru0.ru_utime)).rounded()
        let sysMs: Double = (Self.ms(ru1.ru_stime) - Self.ms(ru0.ru_stime)).rounded()
        let peakKB: Int = Int(ru1.ru_maxrss) / 1024  // bytes on macOS
        var result: [String: Any] = [
            "engine": engine == .rust ? "rust-app" : "swift",
            "bytes": bytes,
            "wall_ms": (wallMs * 10).rounded() / 10,
            "mbps": mbps,
            "cpu_user_ms": userMs,
            "cpu_sys_ms": sysMs,
            "peak_rss_kb": peakKB,
            "baseline_rss_kb": baselineRSS,
            "sha256": sha,
            "connections": min(max(conns, 1), Download.maxThreadCount),
            "bonded": !bond.isEmpty,
        ]
        // The Rust engine doesn't tell the app how many splits it made.
        if engine == .swift { result["splits"] = inspection.splitCount }
        let json = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        if let out = env["MACGET_BENCH_OUT"] {
            try json.write(to: URL(fileURLWithPath: out))
        }
        print("MACGET_BENCH_RESULT " + String(decoding: json, as: UTF8.self))
    }
}
