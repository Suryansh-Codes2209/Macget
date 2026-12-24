import Foundation
import os

/// The Rust download engine (`engine/`), linked in as a static library. Its C
/// interface is `engine/macget-ffi/include/macget.h`, the bridging header.
/// `RustDownloadJob` drives it.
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
        (events, handle) = try RustWire.start(spec, with: mg_start, cancel: RustCommand.cancel)
    }

    /// False when the session has already ended.
    @discardableResult
    func send(_ command: RustCommand) -> Bool {
        RustWire.send(command, to: handle)
    }
}

/// An event type that travels over the C interface.
protocol RustWireEvent: Sendable {
    /// Exactly one of these ends every session.
    var isTerminal: Bool { get }
    /// Nil: unreadable, and not the end of the session.
    static func parse(_ json: Data) -> Self?
}

extension RustEvent: RustWireEvent {}

/// What downloads and torrents share: JSON in, a stream of JSON events out.
enum RustWire {
    typealias Start = (UnsafePointer<CChar>?, mg_event_callback?, UnsafeMutableRawPointer?) -> UInt64

    static func start<Event: RustWireEvent>(
        _ spec: some Encodable, with start: Start, cancel: some Encodable & Sendable
    ) throws -> (AsyncStream<Event>, UInt64) {
        let json = try json(spec)
        let (stream, continuation) = AsyncStream.makeStream(of: Event.self)
        // The engine holds one reference until the terminal event.
        let sink = Unmanaged.passRetained(Sink { data in
            guard let event = Event.parse(data) else { return false }
            continuation.yield(event)
            if event.isTerminal { continuation.finish() }
            return event.isTerminal
        })
        let handle = json.withCString { start($0, onEvent, sink.toOpaque()) }
        guard handle != 0 else {
            // Rejected: the callback never comes, so take the reference back.
            sink.release()
            throw RustSession.StartError.specRejected
        }
        continuation.onTermination = { reason in
            if case .cancelled = reason { send(cancel, to: handle) }
        }
        return (stream, handle)
    }

    @discardableResult
    static func send(_ command: some Encodable, to handle: UInt64) -> Bool {
        guard let json = try? json(command) else { return false }
        let status = json.withCString { mg_send(handle, $0) }
        if status != MG_OK, status != MG_UNKNOWN_HANDLE {
            Log.engine.error("Rust engine refused a command (\(status))")
        }
        return status == MG_OK
    }

    static func json(_ value: some Encodable) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    private final class Sink: Sendable {
        /// True once the event was the last.
        let receive: @Sendable (Data) -> Bool
        init(_ receive: @escaping @Sendable (Data) -> Bool) { self.receive = receive }
    }

    /// Runs on an engine thread, one call at a time per session. `text` is
    /// valid only during the call.
    private static let onEvent: mg_event_callback = { user, _, text in
        guard let user, let text else { return }
        let sink = Unmanaged<Sink>.fromOpaque(user)
        if sink.takeUnretainedValue().receive(Data(bytes: text, count: strlen(text))) { sink.release() }
    }
}
