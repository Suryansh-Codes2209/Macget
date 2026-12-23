import XCTest
@testable import Macget

/// The wire messages, checked against the fixture files the Rust tests use
/// (`engine/macget-ffi/fixtures`, bundled into this target: reading them from
/// the checkout would raise a folder-access prompt when it is in Documents).
final class RustEngineMessagesTests: XCTestCase {

    private func fixture(_ name: String) throws -> [Data] {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "fixtures/\(name)", withExtension: nil))
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { Data($0.utf8) }
    }

    func test_eventsDecode() throws {
        let events = try fixture("events.jsonl").map { try JSONDecoder().decode(RustEvent.self, from: $0) }
        XCTAssertEqual(events, [
            .probed(.init(total: 1000, ranges: true, etag: "\"abc\"", lastModified: "Mon, 07 Dec 2026 00:00:00 GMT",
                          contentDisposition: "attachment; filename=\"f.bin\"", contentType: "application/octet-stream", protocol: "h2")),
            .routeNeeded(origin: "https://cdn.example.com:443"),
            .progress(.init(bytes: 600, total: 1000,
                            pieces: [.init(id: 1, start: 0, end: 499, written: 500, active: false),
                                     .init(id: 2, start: 500, end: 999, written: 100, active: true)],
                            workers: 1, cap: 4, limitedBy: .learnedHostCap, protocol: "http/1.1",
                            links: [.init(id: "en0", bytes: 500, connections: 1, status: .active),
                                    .init(id: "en7", bytes: 100, connections: 0, status: .rejected)])),
            .progress(.init(bytes: 700, total: nil, pieces: [], workers: 1, cap: 1, limitedBy: .userSetting, protocol: "h2")),
            .capLearned(cap: 2, reason: .throttled),
            .stalled,
            .done(bytes: 1000, stats: .init(splits: 1, retries: 0)),
            .stopped(pieces: [.init(id: 1, start: 0, end: 999, written: 10, active: false)]),
            .failed(.init(kind: .validatorChanged, message: "the file changed", httpStatus: 200, pieces: [])),
            .failed(.init(kind: .authRequired, message: "the proxy asks for a password", httpStatus: 407, proxy: .init(host: "proxy.local", port: 8080), pieces: [])),
        ])
        XCTAssertEqual(events.map(\.isTerminal), [false, false, false, false, false, false, true, true, true, true])
    }

    func test_commandsEncodeAsInFixture() throws {
        let partial = "/tmp/.f.bin.macget-partial"
        let commands: [RustCommand] = [
            .begin(partialPath: partial),
            .begin(partialPath: partial, initialCap: 4,
                   resume: .init(pieces: [.init(id: 1, start: 0, end: 499, written: 500),
                                          .init(id: 2, start: 500, end: 999, written: 0)], etag: "\"abc\"")),
            .setConnections(8),
            .setLinks([.init(id: "en0", default: true), .init(id: "en7")]),
            .setRoute(origin: "https://cdn.example.com:443", proxies: [.init(host: "proxy.local", port: 8080), .direct]),
            .setRoute(origin: "https://cdn.example.com:443", proxies: []),
            .cancel,
        ]
        XCTAssertEqual(try commands.map { try object(JSONEncoder().encode($0)) }, try fixture("commands.jsonl").map(object))
    }

    func test_specEncodesAsInFixture() throws {
        let full = RustSpec(url: "https://example.com/f.bin", connections: 8, maxAttempts: 5,
                            userAgent: "Macget/1.8 (macOS 26.4)",
                            headers: [["Cookie", "sid=1"], ["Referer", "https://example.com/"]],
                            credential: .init(user: "u", password: "p"), links: [.init(id: "en0", default: true), .init(id: "en7")], idleTimeoutMs: 20000)
        let lines = try fixture("specs.jsonl").map(object)
        XCTAssertEqual(try object(JSONEncoder().encode(RustSpec(url: "https://example.com/f.bin"))), lines[0])
        // The app leaves these at the engine's defaults.
        let expected = NSMutableDictionary(dictionary: lines[1])
        expected.removeObjects(forKeys: ["http", "stall_timeout_ms", "header_timeout_ms"])
        XCTAssertEqual(try object(JSONEncoder().encode(full)), expected)
        let proxied = RustSpec(url: "https://example.com/f.bin", proxies: [.init(host: "proxy.local", port: 8080), .init(kind: .socks5, host: "proxy.local", port: 1080), .direct],
                               proxyPerOrigin: true)
        XCTAssertEqual(try object(JSONEncoder().encode(proxied)), lines[2])
        let socks = RustSpec(url: "https://example.com/f.bin", proxies: [.init(kind: .socks5, host: "proxy.local", port: 1080)])
        XCTAssertEqual(try object(JSONEncoder().encode(socks)), lines[3])
        let me = RustSpec.Credential(user: "u", password: "p")
        let signed = RustSpec(url: "https://example.com/f.bin", proxies: [.init(host: "proxy.local", port: 8080, credential: me), .init(kind: .socks5, host: "proxy.local", port: 1080, credential: me)])
        XCTAssertEqual(try object(JSONEncoder().encode(signed)), lines[4])
    }

    func test_printingASpecShowsNoSecrets() {
        let spec = RustSpec(url: "https://example.com/?token=SECRET", headers: [["Cookie", "SECRET"]],
                            credential: .init(user: "u", password: "SECRET"))
        var dumped = ""
        dump(spec, to: &dumped)
        for text in ["\(spec)", String(reflecting: spec), dumped] {
            XCTAssertFalse(text.contains("SECRET"), text)
        }
    }

    /// Losing a terminal event would leave a download running forever.
    func test_unreadableTerminalEventBecomesAFailure() {
        guard case .failed(let failure)? = RustEvent.parse(Data(#"{"type":"failed","kind":"from_the_future"}"#.utf8)) else {
            return XCTFail("expected a failure")
        }
        XCTAssertEqual(failure.kind, .internal)
        XCTAssertNil(RustEvent.parse(Data(#"{"type":"from_the_future"}"#.utf8)))
    }

    private func object(_ data: Data) throws -> NSDictionary {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }
}

/// Calls into the linked library. No network.
final class RustEngineBridgeTests: XCTestCase {

    func test_libraryIsLinked() {
        XCTAssertEqual(RustEngine.version.split(separator: ".").count, 3, RustEngine.version)
    }

    func test_badURLFailsAndEndsTheStream() async throws {
        let session = try RustSession(RustSpec(url: "not a url"))
        let events = await collect(session)
        XCTAssertEqual(events.count, 1)
        guard case .failed(let failure)? = events.first else { return XCTFail("\(events)") }
        XCTAssertEqual(failure.kind, .badURL)
        XCTAssertFalse(session.send(.cancel), "the session is over")
    }

    /// A Rust panic must reach the app as an event, not a crash.
    func test_panicArrivesAsInternalFailure() async throws {
        let events = await collect(try RustSession(RustSpec(url: "macget-test:panic")))
        guard case .failed(let failure)? = events.last else { return XCTFail("\(events)") }
        XCTAssertEqual(failure.kind, .internal)
    }

    private func collect(_ session: RustSession) async -> [RustEvent] {
        var all: [RustEvent] = []
        for await event in session.events { all.append(event) }
        return all
    }
}
