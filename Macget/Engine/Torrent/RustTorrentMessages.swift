import Foundation
import os

// The JSON messages for torrents. The Rust side is
// `engine/macget-ffi/src/torrent_wire.rs`; `RustTorrentMessagesTests` checks
// the fixture files the Rust tests use.

/// What all torrents share.
struct RustTorrentOptions: Encodable, Equatable, Sendable {
    /// Nil: nobody can connect to us.
    var port: Int?
    var dht: Bool
    var requireEncryption: Bool
    /// Where the engine keeps the DHT's contacts and what stopped torrents have.
    var folder: String?
    var uploadLimit: Int?
    var downloadLimit: Int?

    enum CodingKeys: String, CodingKey {
        case port, dht, folder
        case requireEncryption = "require_encryption"
        case uploadLimit = "upload_limit"
        case downloadLimit = "download_limit"
    }
}

/// One torrent to run. Either `magnet` or `torrent`.
struct RustTorrentSpec: Encodable, Equatable, Sendable {
    var magnet: String?
    /// The contents of a `.torrent`.
    var torrent: Data?
    var folder: String
    /// Numbers from 1. Nil: all.
    var files: [Int]?
    /// What is in the folder is this torrent's. Otherwise the engine refuses
    /// to touch a file that is already there.
    var resume: Bool?
    /// Read everything on disk again.
    var verify: Bool?
    /// The engine leaves these out for a private torrent.
    var publicTrackers: [String]?
    var maxPeers: Int?
    /// Nil: no such limit. The first one reached ends the torrent.
    var seedRatio: Double?
    var seedMinutes: Int?
    /// By earlier runs.
    var uploaded: Int64?
    var peers: [String]?

    enum CodingKeys: String, CodingKey {
        case magnet, torrent, folder, files, resume, verify, uploaded, peers
        case publicTrackers = "public_trackers"
        case maxPeers = "max_peers"
        case seedRatio = "seed_ratio"
        case seedMinutes = "seed_minutes"
    }
}

enum RustTorrentCommand: Encodable, Equatable, Sendable {
    /// Numbers from 1.
    case setFiles([Int])
    /// Pause, or stop seeding. What was downloaded stays.
    case cancel

    private enum CodingKeys: String, CodingKey { case type, files }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .setFiles(let files):
            try c.encode("set_files", forKey: .type)
            try c.encode(files, forKey: .files)
        case .cancel:
            try c.encode("cancel", forKey: .type)
        }
    }
}

enum RustTorrentEvent: Equatable, Sendable {
    struct Metadata: Decodable, Equatable, Sendable {
        struct File: Decodable, Equatable, Sendable {
            var index: Int
            var path: String
            var length: Int64
            var selected: Bool
        }
        var name: String
        var infoHash: String
        /// Of all files, chosen or not.
        var total: Int64
        var `private`: Bool
        var files: [File]
        /// A `.torrent` to start from next time.
        var torrent: Data

        enum CodingKeys: String, CodingKey {
            case name, total, `private`, files, torrent
            case infoHash = "info_hash"
        }
    }

    struct Progress: Decodable, Equatable, Sendable {
        enum State: String, Decodable, Sendable {
            /// Reading what is on disk; `bytes` is how far it got.
            case checking
            case downloading, seeding
        }
        var state: State
        var bytes: Int64
        /// Of the chosen files.
        var total: Int64
        /// Including earlier runs.
        var uploaded: Int64
        var downloadSpeed: Double
        var uploadSpeed: Double
        var peers: Int
        /// Of `peers`, those that have everything.
        var seeders: Int

        enum CodingKeys: String, CodingKey {
            case state, bytes, total, uploaded, peers, seeders
            case downloadSpeed = "download_speed"
            case uploadSpeed = "upload_speed"
        }
    }

    enum FailureKind: String, Decodable, CaseIterable, Sendable {
        case badTorrent = "bad_torrent"
        case noSources = "no_sources"
        case duplicate
        case fileExists = "file_exists"
        case disk
        case `internal`
    }

    /// Asking peers what a magnet link contains.
    case resolving
    case metadata(Metadata)
    /// The first one means the files in the folder are this torrent's.
    case progress(Progress)
    /// Downloaded, and a seeding limit was reached.
    case done(uploaded: Int64)
    case stopped(uploaded: Int64)
    case failed(FailureKind, message: String)
}

extension RustTorrentEvent: Decodable, RustWireEvent {
    private enum CodingKeys: String, CodingKey { case type, uploaded, kind, message }

    var isTerminal: Bool {
        switch self {
        case .done, .stopped, .failed: true
        case .resolving, .metadata, .progress: false
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "resolving": self = .resolving
        case "metadata": self = .metadata(try Metadata(from: decoder))
        case "progress": self = .progress(try Progress(from: decoder))
        case "done": self = .done(uploaded: try c.decode(Int64.self, forKey: .uploaded))
        case "stopped": self = .stopped(uploaded: try c.decode(Int64.self, forKey: .uploaded))
        case "failed": self = .failed(try c.decode(FailureKind.self, forKey: .kind), message: try c.decode(String.self, forKey: .message))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "unknown event \(other)")
        }
    }

    /// As `RustEvent.parse`: an unreadable end is still the end.
    static func parse(_ json: Data) -> RustTorrentEvent? {
        do {
            return try JSONDecoder().decode(RustTorrentEvent.self, from: json)
        } catch {
            struct Kind: Decodable { var type: String }
            let type = (try? JSONDecoder().decode(Kind.self, from: json))?.type
            Log.engine.error("Torrent event \(type ?? "?", privacy: .public) didn't decode")
            guard let type, ["done", "stopped", "failed"].contains(type) else { return nil }
            return .failed(.internal, message: "unreadable \(type) event")
        }
    }
}
