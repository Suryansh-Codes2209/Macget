import XCTest
@testable import Macget

/// Black-box tests of the built `MacgetCaptureHost` binary: one framed native
/// message in on stdin, one framed reply out on stdout, with `MACGET_INBOX_DIR`
/// pointing the host at a temp inbox. The test plays the app's side of the
/// handshake (claim by rename, write a verdict) where a test needs one.
final class CaptureHostTests: XCTestCase {

    private var inbox: URL!

    private var hostURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/MacgetCaptureHost")
    }

    override func setUpWithError() throws {
        guard FileManager.default.isExecutableFile(atPath: hostURL.path) else {
            throw XCTSkip("MacgetCaptureHost is not built into \(Bundle.main.bundleURL.path)")
        }
        inbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("CaptureHostTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let inbox { try? FileManager.default.removeItem(at: inbox) }
    }

    // MARK: - Helpers

    private static let chromiumArgs = ["chrome-extension://ldmhmgglgemkoogpokfcgplbpfokcejl/"]
    private static let firefoxArgs = [
        "/Users/someone/Library/Application Support/Mozilla/NativeMessagingHosts/com.suryansh.macget.json",
        "macget@suryansh",
    ]
    private static let fileMessage: [String: Any] = [
        "kind": "file", "url": "https://cdn.example.com/a.zip", "originalURL": "https://site.example.com/get",
    ]

    /// Run the host once. Returns the decoded reply and the wall time it took.
    private func runHost(args: [String] = CaptureHostTests.chromiumArgs,
                         message: [String: Any]) throws -> (reply: [String: Any], elapsed: TimeInterval) {
        let process = Process()
        process.executableURL = hostURL
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["MACGET_INBOX_DIR"] = inbox.path
        process.environment = env
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        let start = Date()
        try process.run()
        let body = try JSONSerialization.data(withJSONObject: message)
        var length = UInt32(body.count).littleEndian
        stdin.fileHandleForWriting.write(Data(bytes: &length, count: 4) + body)
        try stdin.fileHandleForWriting.close()

        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertGreaterThanOrEqual(out.count, 4, "no framed reply")
        let size = out.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        let payload = out.dropFirst(4).prefix(Int(UInt32(littleEndian: size)))
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        return (reply, elapsed)
    }

    /// Plays the app on a background thread: waits for the request file, hands
    /// its envelope to `inspect`, claims it, and writes `verdict` (if any).
    private func playApp(verdict: (ext: String, body: [String: Any])?,
                         inspect: @escaping @Sendable ([String: Any]) -> Void = { _ in }) -> XCTestExpectation {
        let claimed = expectation(description: "app claimed the request")
        let dir = inbox!
        let verdictData = verdict.map { try! JSONSerialization.data(withJSONObject: $0.body) }
        let verdictExt = verdict?.ext
        Thread.detachNewThread {
            let fm = FileManager.default
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
                if let name = names.first(where: { $0.hasSuffix(".json") && !$0.hasPrefix(".") }) {
                    let stem = String(name.dropLast(5))
                    let file = dir.appendingPathComponent(name)
                    if let data = try? Data(contentsOf: file),
                       let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        inspect(object)
                    }
                    try? fm.moveItem(at: file, to: dir.appendingPathComponent("\(stem).claimed"))
                    if let verdictData, let verdictExt {
                        try? verdictData.write(to: dir.appendingPathComponent("\(stem).\(verdictExt)"), options: .atomic)
                    }
                    try? fm.removeItem(at: dir.appendingPathComponent("\(stem).claimed"))
                    claimed.fulfill()
                    return
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        return claimed
    }

    private func inboxFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? []).filter { !$0.hasPrefix(".") }
    }

    // MARK: - Tests

    func test_ping_answersVersion2_andWritesNoFile() throws {
        let (reply, _) = try runHost(message: ["kind": "ping"])
        XCTAssertEqual(reply["ok"] as? Bool, true)
        XCTAssertEqual(reply["version"] as? Int, 2)
        XCTAssertEqual(inboxFiles(), [])
    }

    func test_ack_answersOk() throws {
        let claimed = playApp(verdict: ("ack", ["ok": true]))
        let (reply, elapsed) = try runHost(message: Self.fileMessage)
        wait(for: [claimed], timeout: 5)
        XCTAssertEqual(reply["ok"] as? Bool, true)
        XCTAssertEqual(reply["version"] as? Int, 2)
        XCTAssertLessThan(elapsed, 3, "an ack should end the wait early")
        XCTAssertEqual(inboxFiles(), [], "the host deletes the verdict after reading it")
    }

    func test_nack_answersNotOk_withReason() throws {
        let claimed = playApp(verdict: ("nack", ["ok": false, "reason": "captureDisabled"]))
        let (reply, _) = try runHost(message: Self.fileMessage)
        wait(for: [claimed], timeout: 5)
        XCTAssertEqual(reply["ok"] as? Bool, false)
        XCTAssertEqual(reply["reason"] as? String, "captureDisabled")
        XCTAssertEqual(inboxFiles(), [])
    }

    func test_noVerdict_answersTimeout_andWithdrawsTheRequest() throws {
        let (reply, elapsed) = try runHost(message: Self.fileMessage)
        XCTAssertEqual(reply["ok"] as? Bool, false)
        XCTAssertEqual(reply["reason"] as? String, "timeout")
        XCTAssertEqual(inboxFiles().filter { $0.hasSuffix(".json") }, [], "the request must be withdrawn")
        XCTAssertGreaterThan(elapsed, 3.3)
        XCTAssertLessThan(elapsed, 4.5)
    }

    func test_envelope_carriesChromiumSender_fromArgv() throws {
        let seen = Box()
        let claimed = playApp(verdict: ("nack", ["ok": false, "reason": "invalid"])) { seen.value = $0 }
        _ = try runHost(args: Self.chromiumArgs, message: Self.fileMessage)
        wait(for: [claimed], timeout: 5)
        let envelope = try XCTUnwrap(seen.value)
        XCTAssertEqual(envelope["v"] as? Int, 2)
        let sender = try XCTUnwrap(envelope["sender"] as? [String: Any])
        XCTAssertEqual(sender["browser"] as? String, "chromium")
        XCTAssertEqual(sender["id"] as? String, "ldmhmgglgemkoogpokfcgplbpfokcejl")
        let request = try XCTUnwrap(envelope["request"] as? [String: Any])
        XCTAssertEqual(request["originalURL"] as? String, "https://site.example.com/get")
        let received = try XCTUnwrap(envelope["receivedAt"] as? Double)
        let deadline = try XCTUnwrap(envelope["deadline"] as? Double)
        XCTAssertEqual(deadline - received, 3.5, accuracy: 0.001)
    }

    func test_envelope_carriesFirefoxSender_fromArgv() throws {
        let seen = Box()
        let claimed = playApp(verdict: ("nack", ["ok": false, "reason": "invalid"])) { seen.value = $0 }
        _ = try runHost(args: Self.firefoxArgs, message: Self.fileMessage)
        wait(for: [claimed], timeout: 5)
        let sender = try XCTUnwrap(seen.value?["sender"] as? [String: Any])
        XCTAssertEqual(sender["browser"] as? String, "firefox")
        XCTAssertEqual(sender["id"] as? String, "macget@suryansh")
    }
}

extension CaptureHostTests {
    /// The reported bug, end to end: a download made while MacGet was not
    /// listening must stay in the browser, and turning capture on later must
    /// not replay it.
    @MainActor
    func test_captureWhileAppNotListening_staysInBrowser_andIsNotReplayedOnEnable() async throws {
        let (reply, _) = try runHost(message: Self.fileMessage)
        XCTAssertEqual(reply["ok"] as? Bool, false, "the extension must resume its own download")

        var accepted: [CaptureAction] = []
        var decided = 0
        let app = CaptureInbox(directory: inbox) { _ in
            decided += 1
            return .accept(.file(url: URL(string: "https://cdn.example.com/a.zip")!, filename: nil, headers: [:]))
        }
        app.onAccepted = { accepted.append($0) }
        app.setEnabled(true)
        await app.scanNow()

        XCTAssertEqual(decided, 0)
        XCTAssertEqual(accepted, [], "a capture made while MacGet was off was replayed")
        app.setEnabled(false)
    }
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: [String: Any]?
    var value: [String: Any]? {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
