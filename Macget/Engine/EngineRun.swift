import Foundation
import os

/// How one run of a download went, from the job that ran it: which engine, and
/// what the diagnostics report and the local stats file say about it.
struct EngineRun: Sendable, Equatable {
    struct Fallback: Sendable, Equatable {
        /// Short machine-readable reason, safe for the stats file.
        let kind: String
        /// The engine's own words, for the diagnostics report only.
        let detail: String
    }

    /// The engine that finished the run.
    var engine: HTTPEngine
    /// `h2` or `http/1.1`. Nil for Swift, where URLSession decides.
    var transport: String?
    var retries: Int?
    var splits: Int?
    /// Set when Rust started the run and Swift took over.
    var fallback: Fallback?
    var failureKind: String?

    /// The "Engine:" line of the diagnostics report.
    var summary: String {
        var s = engine == .rust ? "Rust \(RustEngine.version)" : "Swift"
        if let transport { s += ", \(transport)" }
        if let fallback { s += " (Rust handed over: \(fallback.kind), \(fallback.detail))" }
        return s
    }

    /// A short name for an error without its message, which could hold a URL or
    /// a file name.
    static func failureKind(of error: any Error) -> String {
        if let rust = error as? RustEngineError { return rust.failure.kind.rawValue }
        if type(of: error) is NSError.Type || error is URLError || error is CocoaError || error is POSIXError {
            let e = error as NSError
            return "\(e.domain) \(e.code)"
        }
        // An enum case's name, or a struct's type name; never its values.
        let name = Mirror(reflecting: error).displayStyle == .enum
            ? Mirror(reflecting: error).children.first?.label ?? String(describing: error)
            : String(describing: type(of: error))
        return "\(type(of: error)).\(name.prefix { $0 != "(" && $0 != " " })"
    }
}

/// One line per finished or failed HTTP download, in
/// `~/Library/Application Support/Macget/engine-stats.jsonl`. It stays on this
/// Mac: it is how we judge whether the Rust engine is ready, without telemetry.
/// No URLs, host names or file names.
struct EngineStat: Codable, Equatable, Sendable {
    var date: Date
    var app: String
    var engine: String
    var result: String
    /// Bytes this run transferred; a resumed run doesn't count earlier ones.
    var bytes: Int64
    var seconds: Double
    var resumed: Bool
    var `protocol`: String?
    var retries: Int?
    var fallback: String?
    var failure: String?
}

actor EngineStatsLog {
    static let shared = EngineStatsLog(fileURL: defaultURL)

    private let fileURL: URL
    private let maxBytes: Int

    init(fileURL: URL, maxBytes: Int = 1 << 20) {
        self.fileURL = fileURL
        self.maxBytes = maxBytes
    }

    private static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Macget/engine-stats.jsonl")
    }

    /// Best effort: a download never fails over its stats.
    func append(_ stat: EngineStat) {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var line = try encoder.encode(stat)
            line.append(UInt8(ascii: "\n"))
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard var existing = try? Data(contentsOf: fileURL) else {
                try line.write(to: fileURL, options: .atomic)
                return
            }
            if existing.count + line.count > maxBytes {
                // Keep the newer half, from the start of a line.
                let half = existing.suffix(maxBytes / 2)
                let start = half.firstIndex(of: UInt8(ascii: "\n")).map { half.index(after: $0) } ?? half.endIndex
                existing = Data(half[start...])
                try (existing + line).write(to: fileURL, options: .atomic)
                return
            }
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } catch {
            Log.engine.warning("Couldn't write engine stats: \(error.localizedDescription, privacy: .public)")
        }
    }
}
