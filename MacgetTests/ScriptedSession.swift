import Foundation
@testable import Macget

/// A session the test plays by hand. Like the real one, `cancel` ends it with
/// `stopped`, carrying the pieces the test says are on disk.
final class ScriptedSession: RustSessionHandle, @unchecked Sendable {
    let events: AsyncStream<RustEvent>
    private let continuation: AsyncStream<RustEvent>.Continuation
    private let lock = NSLock()
    private var _commands: [RustCommand] = []
    private var _spec: RustSpec?
    private var ended = false
    let piecesAtCancel: [RustPiece]
    /// Plays the engine's part. Set before the session is handed over.
    var onCommand: ((RustCommand, ScriptedSession) -> Void)?

    init(piecesAtCancel: [RustPiece] = []) {
        self.piecesAtCancel = piecesAtCancel
        (events, continuation) = AsyncStream.makeStream(of: RustEvent.self)
    }

    var commands: [RustCommand] { lock.withLock { _commands } }
    var spec: RustSpec? { lock.withLock { _spec } }
    func started(_ spec: RustSpec) { lock.withLock { _spec = spec } }

    func emit(_ event: RustEvent) {
        guard lock.withLock({ if ended { return false }; ended = event.isTerminal; return true }) else { return }
        continuation.yield(event)
        if event.isTerminal { continuation.finish() }
    }

    func send(_ command: RustCommand) -> Bool {
        lock.withLock { _commands.append(command) }
        if command == .cancel { emit(.stopped(pieces: piecesAtCancel)) }
        onCommand?(command, self)
        return true
    }
}

/// Stands in for the Rust engine behind a whole `DownloadEngine`: every
/// download is `body`, and arrives as soon as the app says where to put it.
final class ScriptedDownloads: @unchecked Sendable {
    enum Answer { case file, stall, hang, refuse }

    let body: Data
    private let probeDelay: TimeInterval
    private let lock = NSLock()
    private var answers: [Answer]
    private var _specs: [RustSpec] = []

    /// `answers`: one per session, in order; `then` for the ones after those.
    init(size: Int = 100_000, probeDelay: TimeInterval = 0, answers: [Answer] = [], then: Answer = .file) {
        body = Data((0..<size).map { UInt8($0 & 0xFF) })
        self.probeDelay = probeDelay
        self.answers = answers
        self.last = then
    }
    private let last: Answer

    /// What each session was asked for so far.
    var specs: [RustSpec] { lock.withLock { _specs } }

    func start(_ spec: RustSpec) -> any RustSessionHandle {
        let answer = lock.withLock {
            _specs.append(spec)
            return answers.isEmpty ? last : answers.removeFirst()
        }
        let session = ScriptedSession()
        session.onCommand = { [body] command, session in
            guard case .begin(let path, _, _) = command else { return }
            switch answer {
            case .file:
                try? body.write(to: URL(fileURLWithPath: path))
                session.emit(.done(bytes: Int64(body.count)))
            case .stall:
                session.emit(.stalled)
                session.emit(.stopped(pieces: []))
            case .refuse:
                session.emit(.failed(.init(kind: .httpStatus, message: "HTTP 403", httpStatus: 403, pieces: [])))
            case .hang:
                break
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + probeDelay) { [body] in
            session.emit(.probed(.init(total: Int64(body.count), ranges: true, etag: nil, lastModified: nil,
                                       contentDisposition: nil, contentType: nil, protocol: "h2")))
        }
        return session
    }
}

final class StubLinkProvider: LinkProvider, @unchecked Sendable {
    static let wifi = NetworkLink(id: "en0", displayName: "Wi-Fi", kind: .wifi, addresses: ["192.168.0.5"], isDefaultRoute: true)
    static let tether = NetworkLink(id: "en7", displayName: "iPhone USB", kind: .tethered, addresses: ["172.20.10.2"], isDefaultRoute: false)

    private let lock = NSLock()
    private var _links: [NetworkLink]
    init(_ links: [NetworkLink]) { _links = links }
    var links: [NetworkLink] {
        get { lock.withLock { _links } }
        set { lock.withLock { _links = newValue } }
    }
    func usableLinks() async -> [NetworkLink] { links }
}
