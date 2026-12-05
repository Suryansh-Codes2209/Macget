import XCTest
@testable import Macget

/// `CapturePolicy` decides what the app does with one browser capture. It is
/// the gate between the extension and the engine: file captures need browser
/// capture on, media captures need the Firefox add-on, and nothing from a
/// Chromium extension ever reaches the media extractor.
final class CapturePolicyTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_796_470_000)

    private func envelope(
        url: String = "https://cdn.example.com/files/archive.zip",
        kind: CaptureKind? = .file,
        browser: CaptureSender.Browser = .chromium,
        senderID: String = "ldmhmgglgemkoogpokfcgplbpfokcejl",
        receivedAgo: Double = 0.1
    ) -> CaptureEnvelope {
        var request = CaptureRequest(url: url)
        request.kind = kind
        request.referer = "https://site.example.com/page"
        if kind == .media { request.pageURL = url; request.title = "Clip" }
        let received = now.timeIntervalSince1970 - receivedAgo
        return CaptureEnvelope(
            v: 2, id: UUID().uuidString,
            sender: CaptureSender(browser: browser, id: senderID),
            receivedAt: received, deadline: received + 3.5,
            request: request
        )
    }

    private func precheck(_ e: CaptureEnvelope, capture: Bool = true, media: Bool = false) -> CapturePrecheck {
        CapturePolicy.precheck(e, browserCaptureEnabled: capture, mediaExtractionEnabled: media, now: now)
    }

    private func probe(mime: String?) -> RangeProbeResult {
        RangeProbeResult(totalBytes: 50_000_000, acceptsRanges: true, etag: nil, lastModified: nil,
                         contentDispositionFilename: nil, suggestedFilename: nil, mimeType: mime)
    }

    // MARK: - precheck

    func test_fileCapture_whenBrowserCaptureOff_isRejectedAsCaptureDisabled() {
        XCTAssertEqual(precheck(envelope(), capture: false), .reject(.captureDisabled))
        // Media extraction being on keeps the bridge up, but must not let files through.
        XCTAssertEqual(precheck(envelope(), capture: false, media: true), .reject(.captureDisabled))
        XCTAssertEqual(precheck(envelope(kind: nil), capture: false, media: true), .reject(.captureDisabled))
    }

    func test_fileCapture_whenOn_needsProbe_withRequestHeaders() {
        guard case .needsProbe(.file(let url, let filename, let headers)) = precheck(envelope()) else {
            return XCTFail("expected a file probe")
        }
        XCTAssertEqual(url.absoluteString, "https://cdn.example.com/files/archive.zip")
        XCTAssertNil(filename)
        XCTAssertEqual(headers["Referer"], "https://site.example.com/page")
    }

    func test_fileCaptureOfYouTubeURL_isPlainFile_neverMedia() {
        let e = envelope(url: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")
        guard case .needsProbe(.file(let url, _, _)) = precheck(e, media: true) else {
            return XCTFail("a file capture must stay a file capture")
        }
        XCTAssertEqual(url.host, "www.youtube.com")
    }

    func test_mediaCapture_fromChromium_isRejected() {
        let e = envelope(url: "https://www.youtube.com/watch?v=abc", kind: .media, browser: .chromium)
        XCTAssertEqual(precheck(e, media: true), .reject(.mediaNotAllowed))
    }

    func test_mediaCapture_fromUnknownSender_isRejected() {
        let unknown = envelope(url: "https://www.youtube.com/watch?v=abc", kind: .media,
                               browser: .unknown, senderID: "")
        XCTAssertEqual(precheck(unknown, media: true), .reject(.mediaNotAllowed))
        let otherAddon = envelope(url: "https://www.youtube.com/watch?v=abc", kind: .media,
                                  browser: .firefox, senderID: "evil@example")
        XCTAssertEqual(precheck(otherAddon, media: true), .reject(.mediaNotAllowed))
    }

    func test_mediaCapture_fromFirefox_whenMediaEnabled_isAccepted() {
        let e = envelope(url: "https://www.youtube.com/watch?v=abc", kind: .media,
                         browser: .firefox, senderID: NativeMessagingInstaller.firefoxExtensionID)
        guard case .acceptMedia(.media(let page, let title, _)) = precheck(e, capture: false, media: true) else {
            return XCTFail("expected a media accept")
        }
        XCTAssertEqual(page.absoluteString, "https://www.youtube.com/watch?v=abc")
        XCTAssertEqual(title, "Clip")
    }

    func test_mediaCapture_fromFirefox_whenMediaOff_isRejected() {
        let e = envelope(url: "https://www.youtube.com/watch?v=abc", kind: .media,
                         browser: .firefox, senderID: NativeMessagingInstaller.firefoxExtensionID)
        XCTAssertEqual(precheck(e, capture: true, media: false), .reject(.mediaNotAllowed))
    }

    func test_pastDeadline_isRejectedAsLate() {
        XCTAssertEqual(precheck(envelope(receivedAgo: 3.3)), .reject(.late))
        XCTAssertEqual(precheck(envelope(receivedAgo: 10)), .reject(.late))
        guard case .needsProbe = precheck(envelope(receivedAgo: 3.1)) else {
            return XCTFail("still inside the budget")
        }
    }

    func test_invalidURL_isRejected() {
        XCTAssertEqual(precheck(envelope(url: "not a url")), .reject(.invalid))
        XCTAssertEqual(precheck(envelope(url: "ftp://example.com/a.zip")), .reject(.invalid))
    }

    // MARK: - judge

    private let fileAction = CaptureAction.file(
        url: URL(string: "https://cdn.example.com/a.zip")!, filename: nil, headers: [:]
    )

    func test_judge_htmlProbe_isNotAFile() {
        XCTAssertEqual(CapturePolicy.judge(fileAction, probe: .success(probe(mime: "text/html"))),
                       .reject(.notAFile))
        XCTAssertEqual(CapturePolicy.judge(fileAction, probe: .success(probe(mime: "Application/XHTML+XML"))),
                       .reject(.notAFile))
    }

    func test_judge_probeError_isProbeFailed() {
        XCTAssertEqual(CapturePolicy.judge(fileAction, probe: .failure(RangeProbeError.httpStatus(403))),
                       .reject(.probeFailed))
    }

    func test_judge_binaryProbe_isAccepted() {
        XCTAssertEqual(CapturePolicy.judge(fileAction, probe: .success(probe(mime: "application/zip"))),
                       .accept(fileAction))
        XCTAssertEqual(CapturePolicy.judge(fileAction, probe: .success(probe(mime: nil))),
                       .accept(fileAction))
    }

    // MARK: - wire format

    func test_envelopeDecodes_v2() throws {
        let json = #"""
        {"v":2,"id":"A1","sender":{"browser":"firefox","id":"macget@suryansh"},
         "receivedAt":1796470000.123,"deadline":1796470003.623,
         "request":{"kind":"file","url":"https://cdn.example.com/a.zip"}}
        """#.data(using: .utf8)!
        let e = try JSONDecoder().decode(CaptureEnvelope.self, from: json)
        XCTAssertEqual(e.v, 2)
        XCTAssertEqual(e.sender, CaptureSender(browser: .firefox, id: "macget@suryansh"))
        XCTAssertEqual(e.deadline, 1796470003.623, accuracy: 0.0001)
        XCTAssertEqual(e.request.url, "https://cdn.example.com/a.zip")
    }

    func test_requestDecodes_originalURL() throws {
        let json = #"{"url":"https://cdn.example.com/f/7.zip","originalURL":"https://site.example.com/get?id=7"}"#
            .data(using: .utf8)!
        let r = try JSONDecoder().decode(CaptureRequest.self, from: json)
        XCTAssertEqual(r.originalURL, "https://site.example.com/get?id=7")
    }
}
