import CryptoKit
import Foundation
import os

/// Keeps yt-dlp current. Video sites change often, and a copy that came with
/// MacGet stops working within months.
///
/// Newer official releases go to Application Support, where
/// `MediaToolLocator` looks first. A file is used only if it has the checksum
/// GitHub lists for it and it runs. Nothing is asked until the user
/// downloads a video; after that at most once a day, and sooner when yt-dlp fails.
actor YtDlpUpdater {
    struct Release: Equatable, Sendable {
        let version: String
        let url: URL
        let sha256: String
    }

    enum UpdateError: Error, Equatable {
        case badAnswer
        case wrongChecksum
        case doesNotRun
    }

    /// What it needs from outside. Tests replace them.
    struct Sources: Sendable {
        var latest: @Sendable () async throws -> Release
        /// Downloads to a temporary file.
        var fetch: @Sendable (URL) async throws -> URL
        /// What `<tool> --version` prints; nil when it doesn't run.
        var version: @Sendable (URL) async -> String?
        /// The copy in use.
        var current: @Sendable () async -> URL?
        /// A newer one is in place.
        var installed: @Sendable () async -> Void
    }

    /// Nil in test runs and demo mode.
    static let shared: YtDlpUpdater? = AppSupport.isIsolated
        ? nil : YtDlpUpdater(directory: MediaToolLocator.appSupportBinDirectory, sources: .live)

    private let directory: URL
    private let sources: Sources
    private let now: @Sendable () -> Date
    private var running: Task<Void, any Error>?
    private var installedAt: Date?

    init(directory: URL, sources: Sources, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.sources = sources
        self.now = now
    }

    private static let day: TimeInterval = 24 * 3600
    private static let hour: TimeInterval = 3600

    /// Looks for a newer release in the background, once a day.
    func checkIfDue() {
        guard running == nil, isDue(after: Self.day) else { return }
        startUpdate()
    }

    /// yt-dlp failed on a run that began at `start`. True if a newer one is in
    /// place now, so trying again makes sense.
    func updateAfterFailure(since start: Date) async -> Bool {
        if running == nil, isDue(after: Self.hour) { startUpdate() }
        try? await running?.value
        return installedAt.map { $0 >= start } ?? false
    }

    private func startUpdate() {
        running = Task {
            defer { running = nil }
            do {
                try await update()
            } catch {
                Log.engine.warning("yt-dlp update failed: \(String(describing: error), privacy: .public)")
                throw error
            }
        }
    }

    private func update() async throws {
        let latest = try await sources.latest()
        if let tool = await sources.current(), let version = await sources.version(tool),
           !Self.isNewer(latest.version, than: version) {
            recordCheck()
            return
        }
        let file = try await sources.fetch(latest.url)
        defer { try? FileManager.default.removeItem(at: file) }
        guard try Self.sha256(of: file) == latest.sha256 else { throw UpdateError.wrongChecksum }

        // Next to the final place, so that taking the old one's is a rename: a
        // running yt-dlp isn't disturbed, and there is always one.
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let candidate = directory.appendingPathComponent(".yt-dlp-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: candidate) }
        try fm.moveItem(at: file, to: candidate)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: candidate.path)
        guard await sources.version(candidate) == latest.version else { throw UpdateError.doesNotRun }
        guard rename(candidate.path, directory.appendingPathComponent("yt-dlp").path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        recordCheck()
        await sources.installed()
        installedAt = now()
        Log.engine.info("yt-dlp updated to \(latest.version, privacy: .public)")
    }

    // MARK: - When

    private var checkFile: URL { directory.appendingPathComponent(".yt-dlp-checked") }

    private func isDue(after interval: TimeInterval) -> Bool {
        guard let last = (try? FileManager.default.attributesOfItem(atPath: checkFile.path))?[.modificationDate] as? Date else { return true }
        let age = now().timeIntervalSince(last)
        return age >= interval || age < 0 // the clock was set back
    }

    /// Only a check that got through counts: offline, the next video asks again.
    private func recordCheck() {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        fm.createFile(atPath: checkFile.path, contents: nil, attributes: [.modificationDate: now()])
    }

    // MARK: - Pure parts

    /// Versions are dates (`2026.12.12`), sometimes with a fourth number.
    static func isNewer(_ a: String, than b: String) -> Bool {
        func numbers(_ s: String) -> [Int] { s.split(separator: ".").map { Int($0) ?? 0 } }
        return numbers(b).lexicographicallyPrecedes(numbers(a))
    }

    /// GitHub's "latest release" answer.
    static func parseRelease(_ data: Data) throws -> Release {
        struct Answer: Decodable {
            struct Asset: Decodable {
                let name: String
                let digest: String?
                let browser_download_url: URL
            }
            let tag_name: String
            let assets: [Asset]
        }
        let answer = try JSONDecoder().decode(Answer.self, from: data)
        guard let asset = answer.assets.first(where: { $0.name == "yt-dlp_macos" }),
              let digest = asset.digest, digest.hasPrefix("sha256:"),
              asset.browser_download_url.absoluteString.hasPrefix("https://github.com/yt-dlp/yt-dlp/releases/download/")
        else { throw UpdateError.badAnswer }
        return Release(version: answer.tag_name, url: asset.browser_download_url, sha256: digest.dropFirst(7).lowercased())
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

extension YtDlpUpdater.Sources {
    static let live = Self(
        latest: {
            let url = URL(string: "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest")!
            let (data, response) = try await URLSessionFactory.metadata.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw YtDlpUpdater.UpdateError.badAnswer }
            return try YtDlpUpdater.parseRelease(data)
        },
        fetch: { url in
            let (file, response) = try await URLSessionFactory.shared.download(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw YtDlpUpdater.UpdateError.badAnswer }
            return file
        },
        version: { await YtDlp.version(of: $0) },
        current: { MediaToolLocator.locate()?.ytDlp },
        installed: { _ = MediaToolLocator.locate(force: true) }
    )
}

/// Running yt-dlp with everything it needs around it.
enum YtDlp {
    /// The tools for a page. YouTube needs a JavaScript runtime (Deno), which is
    /// fetched on first use; without it yt-dlp still gets its try.
    static func tools(for pageURL: URL) async throws -> MediaTools {
        guard let tools = MediaToolLocator.locate() else { throw MediaError.toolsUnavailable }
        return await withRuntime(tools, for: pageURL)
    }

    static func withRuntime(_ tools: MediaTools, for pageURL: URL) async -> MediaTools {
        guard tools.deno == nil, needsJSRuntime(pageURL) else { return tools }
        do {
            let deno = try await MediaToolInstaller.shared.ensureDeno()
            return MediaTools(ytDlp: tools.ytDlp, ffmpegDir: tools.ffmpegDir, deno: deno, source: tools.source)
        } catch {
            Log.engine.warning("Deno install failed, proceeding without: \(error.localizedDescription, privacy: .public)")
            return tools
        }
    }

    /// Sites whose extraction requires running player JavaScript (Deno). YouTube
    /// is the one that hard-fails without it; gate the 130MB fetch to it.
    static func needsJSRuntime(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
        return host.contains("youtube.com") || host.contains("youtu.be") || host.contains("youtube-nocookie.com")
    }

    /// Runs `body`. If yt-dlp fails and there turns out to be a newer one, runs
    /// it once more with that.
    static func run<T: Sendable>(
        _ tools: MediaTools,
        updater: YtDlpUpdater?,
        newTools: @Sendable () -> MediaTools? = { MediaToolLocator.locate() },
        isolation: isolated (any Actor)? = #isolation,
        _ body: (MediaTools) async throws -> T
    ) async throws -> T {
        let start = Date()
        await updater?.checkIfDue()
        do {
            return try await body(tools)
        } catch MediaError.ytDlpFailed(let status, let message) {
            let error = MediaError.ytDlpFailed(status: status, message: message)
            guard !Task.isCancelled, let updater, await updater.updateAfterFailure(since: start),
                  !Task.isCancelled, let new = newTools() else { throw error }
            return try await body(MediaTools(ytDlp: new.ytDlp, ffmpegDir: new.ffmpegDir, deno: new.deno ?? tools.deno, source: new.source))
        }
    }

    /// What `--version` prints, or nil if the tool doesn't run or takes over a minute.
    static func version(of tool: URL) async -> String? {
        let process = Process()
        process.executableURL = tool
        process.arguments = ["--version"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let ended = AsyncStream<Void> { continuation in
            process.terminationHandler = { _ in continuation.finish() }
        }
        do { try process.run() } catch { return nil }
        let timeout = Task {
            try await Task.sleep(for: .seconds(60))
            process.terminate()
        }
        for await _ in ended {}
        timeout.cancel()
        // The iteration also ends when the task is cancelled.
        guard !process.isRunning, process.terminationStatus == 0 else {
            if process.isRunning { process.terminate() }
            return nil
        }
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
