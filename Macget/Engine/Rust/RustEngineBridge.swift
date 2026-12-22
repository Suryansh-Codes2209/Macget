import Foundation
import os

/// The Rust download engine (`engine/`), linked in as a static library. Its C
/// interface is `engine/macget-ffi/include/macget.h`, the bridging header.
/// `EngineRouter` decides which downloads use it.
enum RustEngine {
    static var version: String { String(cString: mg_version()) }

    /// Process-wide speed limit; nil or 0 removes it.
    static func setRateLimit(bytesPerSecond: Int64?) {
        mg_set_rate_limit(UInt64(max(0, bytesPerSecond ?? 0)))
    }
}

/// What `RustDownloadJob` needs from a session, so tests can script one.
protocol RustSessionHandle: Sendable {
    var events: AsyncStream<RustEvent> { get }
    @discardableResult func send(_ command: RustCommand) -> Bool
}

/// One download running in the Rust engine.
///
/// `events` ends after the session's terminal event. Abandoning the stream
/// (cancelling the task that reads it) cancels the session.
struct RustSession: RustSessionHandle {
    enum StartError: Error { case specRejected }

    let events: AsyncStream<RustEvent>
    private let handle: UInt64

    /// Starts probing at once. Failures after this arrive as `.failed`.
    init(_ spec: RustSpec) throws {
        let json = try Self.json(spec)
        let (stream, continuation) = AsyncStream.makeStream(of: RustEvent.self)
        // The engine holds one reference until the terminal event.
        let sink = Unmanaged.passRetained(Sink(continuation))
        let handle = json.withCString { mg_start($0, Self.onEvent, sink.toOpaque()) }
        guard handle != 0 else {
            // Rejected: the callback never comes, so take the reference back.
            sink.release()
            throw StartError.specRejected
        }
        continuation.onTermination = { reason in
            if case .cancelled = reason { Self.send(.cancel, to: handle) }
        }
        self.events = stream
        self.handle = handle
    }

    /// False when the session has already ended.
    @discardableResult
    func send(_ command: RustCommand) -> Bool {
        Self.send(command, to: handle)
    }

    @discardableResult
    private static func send(_ command: RustCommand, to handle: UInt64) -> Bool {
        guard let json = try? json(command) else { return false }
        let status = json.withCString { mg_send(handle, $0) }
        if status != MG_OK, status != MG_UNKNOWN_HANDLE {
            Log.engine.error("Rust engine refused a command (\(status))")
        }
        return status == MG_OK
    }

    private static func json(_ value: some Encodable) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    private final class Sink: Sendable {
        let continuation: AsyncStream<RustEvent>.Continuation
        init(_ continuation: AsyncStream<RustEvent>.Continuation) { self.continuation = continuation }
    }

    /// Runs on an engine thread, one call at a time per session. `text` is
    /// valid only during the call.
    private static let onEvent: mg_event_callback = { user, _, text in
        guard let user, let text else { return }
        let sink = Unmanaged<Sink>.fromOpaque(user)
        guard let event = RustEvent.parse(Data(bytes: text, count: strlen(text))) else { return }
        sink.takeUnretainedValue().continuation.yield(event)
        if event.isTerminal {
            sink.takeUnretainedValue().continuation.finish()
            sink.release()
        }
    }
}
