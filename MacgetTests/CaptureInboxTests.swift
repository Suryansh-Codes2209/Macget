import XCTest
@testable import Macget

/// The app's half of the inbox handshake: claim a request file, decide, write
/// `.ack` or `.nack`, clean up. A real temp directory stands in for the inbox
/// and a stub `decide` for the policy and probe.
@MainActor
final class CaptureInboxTests: XCTestCase {

    private var dir: URL!
    private var clock = Date(timeIntervalSince1970: 1_796_470_000)
    private var accepted: [CaptureAction] = []
    private var decided: [String] = []

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CaptureInboxTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        accepted = []
        decided = []
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private let zip = CaptureAction.file(url: URL(string: "https://cdn.example.com/a.zip")!,
                                         filename: nil, headers: [:])

    private func makeInbox(_ verdict: CaptureDecision) -> CaptureInbox {
        let inbox = CaptureInbox(directory: dir, now: { [unowned self] in self.clock }) { [unowned self] envelope in
            self.decided.append(envelope.id)
            return verdict
        }
        inbox.onAccepted = { [unowned self] action in self.accepted.append(action) }
        return inbox
    }

    @discardableResult
    private func drop(id: String = UUID().uuidString, ageSeconds: Double = 0.1,
                      url: String = "https://cdn.example.com/a.zip") throws -> String {
        let received = clock.timeIntervalSince1970 - ageSeconds
        let json = """
        {"v":2,"id":"\(id)","sender":{"browser":"chromium","id":"ldmhmgglgemkoogpokfcgplbpfokcejl"},
         "receivedAt":\(received),"deadline":\(received + 3.5),
         "request":{"kind":"file","url":"\(url)"}}
        """
        try Data(json.utf8).write(to: dir.appendingPathComponent("\(id).json"))
        return id
    }

    private func files() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    private func verdict(_ id: String, _ ext: String) throws -> [String: Any] {
        let data = try Data(contentsOf: dir.appendingPathComponent("\(id).\(ext)"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: -

    func test_acceptedCapture_writesAck_callsOnAccepted_andLeavesNoRequestFile() async throws {
        let inbox = makeInbox(.accept(zip))
        inbox.setEnabled(true)
        let id = try drop()
        await inbox.scanNow()

        XCTAssertEqual(try verdict(id, "ack")["ok"] as? Bool, true)
        XCTAssertEqual(accepted, [zip])
        XCTAssertEqual(files(), ["\(id).ack"], "request and claim files must be gone")
    }

    func test_rejectedCapture_writesNackWithReason_andDoesNotCallOnAccepted() async throws {
        let inbox = makeInbox(.reject(.captureDisabled))
        inbox.setEnabled(true)
        let id = try drop()
        await inbox.scanNow()

        let nack = try verdict(id, "nack")
        XCTAssertEqual(nack["ok"] as? Bool, false)
        XCTAssertEqual(nack["reason"] as? String, "captureDisabled")
        XCTAssertEqual(accepted, [])
        XCTAssertEqual(files(), ["\(id).nack"])
    }

    /// The reported bug: downloads made while capture was off were replayed
    /// when it was turned back on.
    func test_staleFile_isDeletedWithoutIngest_onEnable() async throws {
        try drop(ageSeconds: 121)
        try drop(ageSeconds: 600)
        let inbox = makeInbox(.accept(zip))
        inbox.setEnabled(true)
        await inbox.scanNow()

        XCTAssertEqual(accepted, [], "a capture made while MacGet was off must not be replayed")
        XCTAssertEqual(decided, [])
        XCTAssertEqual(files(), [])
    }

    func test_legacyV1File_isDiscarded() async throws {
        let legacy = dir.appendingPathComponent("\(UUID().uuidString).json")
        try Data(#"{"url":"https://cdn.example.com/a.zip","kind":"file"}"#.utf8).write(to: legacy)
        let inbox = makeInbox(.accept(zip))
        inbox.setEnabled(true)
        await inbox.scanNow()

        XCTAssertEqual(accepted, [])
        XCTAssertEqual(decided, [])
        XCTAssertEqual(files(), [])
    }

    func test_malformedFile_isNacked_notSilentlyDropped() async throws {
        let id = UUID().uuidString
        let received = clock.timeIntervalSince1970
        let json = #"{"v":2,"id":"\#(id)","sender":{"browser":"chromium","id":"x"},"receivedAt":\#(received),"deadline":\#(received + 3.5),"request":{"nourl":true}}"#
        try Data(json.utf8).write(to: dir.appendingPathComponent("\(id).json"))
        let inbox = makeInbox(.accept(zip))
        inbox.setEnabled(true)
        await inbox.scanNow()

        XCTAssertEqual(try verdict(id, "nack")["reason"] as? String, "invalid")
        XCTAssertEqual(accepted, [])
        XCTAssertEqual(files(), ["\(id).nack"])
    }

    func test_withdrawnFile_isSkipped() async throws {
        let inbox = makeInbox(.accept(zip))
        let id = try drop()
        // The host withdraws the request after the app listed the directory
        // but before it claimed the file.
        inbox.willClaim = { url in try? FileManager.default.removeItem(at: url) }
        inbox.setEnabled(true)
        await inbox.scanNow()

        XCTAssertEqual(accepted, [])
        XCTAssertEqual(decided, [])
        XCTAssertFalse(files().contains("\(id).ack"))
        XCTAssertFalse(files().contains("\(id).nack"))
    }

    func test_decisionPastDeadline_isNackedLate_evenIfDecideAccepted() async throws {
        var inbox: CaptureInbox!
        inbox = CaptureInbox(directory: dir, now: { [unowned self] in self.clock }) { [unowned self] _ in
            self.clock = self.clock.addingTimeInterval(5)   // a slow probe
            return .accept(self.zip)
        }
        inbox.onAccepted = { [unowned self] action in self.accepted.append(action) }
        let id = try drop()
        inbox.setEnabled(true)
        await inbox.scanNow()

        XCTAssertEqual(try verdict(id, "nack")["reason"] as? String, "late")
        XCTAssertEqual(accepted, [])
    }

    func test_disabledInbox_ignoresNewFiles() async throws {
        let inbox = makeInbox(.accept(zip))
        let id = try drop()
        await inbox.scanNow()

        XCTAssertEqual(accepted, [])
        XCTAssertEqual(decided, [])
        XCTAssertEqual(files(), ["\(id).json"], "a disabled inbox leaves the file for the host to withdraw")
    }
}
