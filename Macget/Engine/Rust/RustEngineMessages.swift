import Foundation
import os

// The JSON messages the app and the Rust engine exchange. The Rust side is
// `engine/macget-ffi/src/wire.rs`; `RustEngineMessagesTests` decodes the same
// fixture files as the Rust tests, so renaming a field breaks both builds.

/// Everything the engine needs to start a session.
struct RustSpec: Encodable, Sendable {
    /// Printing one shows nothing: `RustCommand` carries them too.
    struct Credential: Encodable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        var user: String
        var password: String

        var description: String { "Credential(redacted)" }
        var debugDescription: String { description }
        var customMirror: Mirror { Mirror(self, children: [:]) }
    }

    struct Proxy: Encodable, Equatable, Sendable {
        enum Kind: String, Encodable, Sendable { case direct, socks5 }
        /// Nil means an HTTP proxy. `direct` has no host and port.
        var kind: Kind?
        var host: String?
        var port: Int?
        var credential: Credential?

        static let direct = Proxy(kind: .direct)
    }

    var url: String
    var connections: Int?
    var maxAttempts: Int?
    var userAgent: String?
    /// `[name, value]` pairs, in order.
    var headers: [[String]]?
    var credential: Credential?
    /// The network links to combine, preferred first.
    var links: [RustLink]?
    var idleTimeoutMs: Int?
    /// What to try, in order. Nil: connect directly.
    var proxies: [Proxy]?
    /// `proxies` hold for this address only, so the engine asks about any
    /// other server a redirect leads to (`RustEvent.routeNeeded`).
    var proxyPerOrigin: Bool?

    enum CodingKeys: String, CodingKey {
        case url, connections, headers, credential, links, proxies
        case maxAttempts = "max_attempts"
        case userAgent = "user_agent"
        case idleTimeoutMs = "idle_timeout_ms"
        case proxyPerOrigin = "proxy_per_origin"
    }
}

extension RustSpec.Proxy {
    init(_ hop: ProxyRoute.Hop) {
        switch hop {
        case .direct: self = .direct
        case let .http(host, port): self.init(host: host, port: port, credential: .stored(for: .proxy(host: host, port: port)))
        case let .socks(host, port): self.init(kind: .socks5, host: host, port: port, credential: .stored(for: .proxy(host: host, port: port)))
        }
    }
}

extension RustSpec.Credential {
    /// What the user entered for `signIn` before, if anything.
    static func stored(for signIn: SignIn) -> Self? {
        guard let stored = CredentialStore.shared.credential(for: signIn), let user = stored.user else { return nil }
        return .init(user: user, password: stored.password ?? "")
    }
}

/// Header values and passwords must never reach a log, and neither should a
/// URL's query, so printing a spec shows none of them.
extension RustSpec: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "RustSpec(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// A network link the engine may use now.
struct RustLink: Encodable, Equatable, Sendable {
    /// The interface's name, e.g. `en0`.
    var id: String
    /// The default route uses it: the engine doesn't bind its connections.
    var `default` = false
}

/// One byte range of the file. `end` is inclusive, as in `Chunk`.
struct RustPiece: Codable, Equatable, Sendable {
    var id: UInt64
    var start: Int64
    var end: Int64
    var written: Int64
    /// Whether a connection is on it now. Only events carry it.
    var active: Bool?
}

/// A command for a running session.
enum RustCommand: Encodable, Equatable, Sendable {
    struct Resume: Encodable, Equatable, Sendable {
        var pieces: [RustPiece]
        var etag: String?
        var lastModified: String?

        enum CodingKeys: String, CodingKey {
            case pieces, etag
            case lastModified = "last_modified"
        }
    }

    case begin(partialPath: String, initialCap: Int? = nil, resume: Resume? = nil)
    case setConnections(Int)
    /// The links that can be used now. Fewer than two: the default route only.
    case setLinks([RustLink])
    /// Answers `RustEvent.routeNeeded`. Without proxies: there is no telling.
    case setRoute(origin: String, proxies: [RustSpec.Proxy])
    case cancel

    private enum CodingKeys: String, CodingKey {
        case type, resume, n, links, origin, proxies
        case partialPath = "partial_path"
        case initialCap = "initial_cap"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .begin(partialPath, initialCap, resume):
            try c.encode("begin", forKey: .type)
            try c.encode(partialPath, forKey: .partialPath)
            try c.encodeIfPresent(initialCap, forKey: .initialCap)
            try c.encodeIfPresent(resume, forKey: .resume)
        case let .setConnections(n):
            try c.encode("set_connections", forKey: .type)
            try c.encode(n, forKey: .n)
        case let .setLinks(links):
            try c.encode("set_links", forKey: .type)
            try c.encode(links, forKey: .links)
        case let .setRoute(origin, proxies):
            try c.encode("set_route", forKey: .type)
            try c.encode(origin, forKey: .origin)
            try c.encode(proxies, forKey: .proxies)
        case .cancel:
            try c.encode("cancel", forKey: .type)
        }
    }
}

/// What a session reports. `done`, `stopped` and `failed` are terminal: exactly
/// one of them ends every session.
enum RustEvent: Equatable, Sendable {
    struct Probed: Decodable, Equatable, Sendable {
        /// Nil when the server doesn't say.
        var total: Int64?
        var ranges: Bool
        var etag: String?
        var lastModified: String?
        var contentDisposition: String?
        var contentType: String?
        /// `h2` or `http/1.1`.
        var `protocol`: String

        enum CodingKeys: String, CodingKey {
            case total, ranges, etag, `protocol`
            case lastModified = "last_modified"
            case contentDisposition = "content_disposition"
            case contentType = "content_type"
        }
    }

    struct Progress: Decodable, Equatable, Sendable {
        var bytes: Int64
        /// Nil while the size isn't known. `pieces` is empty then.
        var total: Int64?
        var pieces: [RustPiece]
        var workers: Int
        var cap: Int
        var limitedBy: LimitedBy
        var `protocol`: String
        /// Each link's share, while links are combined or one dropped out.
        var links: [Link] = []

        enum CodingKeys: String, CodingKey {
            case bytes, total, pieces, workers, cap, `protocol`, links
            case limitedBy = "limited_by"
        }
    }

    struct Link: Decodable, Equatable, Sendable {
        enum Status: String, Decodable, Sendable { case active, rejected, down }
        var id: String
        var bytes: Int64
        var connections: Int
        var status: Status
    }

    /// Which limit sets the connection count right now.
    enum LimitedBy: String, Decodable, Sendable {
        case userSetting = "user_setting"
        case learnedHostCap = "learned_host_cap"
        case demoted, throttled
    }

    enum CapReason: String, Decodable, Sendable {
        case demoted, throttled
    }

    /// The counters of a finished download that the app shows or logs.
    struct Stats: Decodable, Equatable, Sendable {
        var splits = 0
        var retries = 0
    }

    struct Failure: Decodable, Equatable, Sendable {
        struct Proxy: Decodable, Equatable, Sendable {
            var host: String
            var port: Int
        }

        var kind: FailureKind
        var message: String
        var httpStatus: Int?
        /// The proxy that wants a password, if one does.
        var proxy: Proxy?
        var pieces: [RustPiece]

        enum CodingKeys: String, CodingKey {
            case kind, message, proxy, pieces
            case httpStatus = "http_status"
        }
    }

    enum FailureKind: String, Decodable, CaseIterable, Sendable {
        case authRequired = "auth_required"
        case httpStatus = "http_status"
        case wrongContentRange = "wrong_content_range"
        case tlsCertificate = "tls_certificate"
        case truncated
        case validatorChanged = "validator_changed"
        case partialMismatch = "partial_mismatch"
        case badURL = "bad_url"
        case network
        case disk
        case attemptsExhausted = "attempts_exhausted"
        case unsupported
        case `internal`
    }

    case probed(Probed)
    /// A redirect led to a server the spec's proxies may not hold for. The
    /// session waits for `RustCommand.setRoute` with this `origin`.
    case routeNeeded(origin: String)
    case progress(Progress)
    case capLearned(cap: Int, reason: CapReason)
    /// No data after three restarts. `stopped` follows.
    case stalled
    case done(bytes: Int64, stats: Stats = Stats())
    case stopped(pieces: [RustPiece])
    case failed(Failure)

    var isTerminal: Bool {
        switch self {
        case .done, .stopped, .failed: true
        case .probed, .routeNeeded, .progress, .capLearned, .stalled: false
        }
    }
}

extension RustEvent: Decodable {
    private enum CodingKeys: String, CodingKey {
        case type, cap, reason, bytes, pieces, stats, origin
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "probed": self = .probed(try Probed(from: decoder))
        case "route_needed": self = .routeNeeded(origin: try c.decode(String.self, forKey: .origin))
        case "progress": self = .progress(try Progress(from: decoder))
        case "cap_learned":
            self = .capLearned(cap: try c.decode(Int.self, forKey: .cap), reason: try c.decode(CapReason.self, forKey: .reason))
        case "stalled": self = .stalled
        case "done": self = .done(bytes: try c.decode(Int64.self, forKey: .bytes),
                                  stats: try c.decode(Stats.self, forKey: .stats))
        case "stopped": self = .stopped(pieces: try c.decode([RustPiece].self, forKey: .pieces))
        case "failed": self = .failed(try Failure(from: decoder))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "unknown event \(other)")
        }
    }

    /// Decodes one event. A terminal event that doesn't decode still ends the
    /// session, so it becomes `failed(internal)`; any other is nil and skipped.
    static func parse(_ json: Data) -> RustEvent? {
        do {
            return try JSONDecoder().decode(RustEvent.self, from: json)
        } catch {
            struct Kind: Decodable { var type: String }
            let type = (try? JSONDecoder().decode(Kind.self, from: json))?.type
            Log.engine.error("Rust engine event \(type ?? "?", privacy: .public) didn't decode: \(String(describing: error), privacy: .public)")
            guard let type, ["done", "stopped", "failed"].contains(type) else { return nil }
            return .failed(Failure(kind: .internal, message: "unreadable \(type) event", httpStatus: nil, pieces: []))
        }
    }
}
