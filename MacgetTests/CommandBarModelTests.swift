import XCTest
@testable import Macget

/// One field for links, magnets and search. It reads a pasted link before the
/// user commits: type, size, whether it resumes, and how many connections.
@MainActor
final class CommandBarModelTests: XCTestCase {

    // MARK: classify

    func test_classify_emptyTextIsEmpty() {
        XCTAssertEqual(CommandInput.classify(""), .empty)
        XCTAssertEqual(CommandInput.classify("   \n"), .empty)
    }

    func test_classify_plainWordsAreSearch() {
        XCTAssertEqual(CommandInput.classify("moby dick"), .search("moby dick"))
    }

    func test_classify_httpURLIsLink() {
        XCTAssertEqual(CommandInput.classify(" https://cdimage.debian.org/x/debian.iso "),
                       .link(URL(string: "https://cdimage.debian.org/x/debian.iso")!))
    }

    func test_classify_magnetIsMagnet() {
        let m = "magnet:?xt=urn:btih:9f2c0000000000000000000000000000000000aa&dn=sintel"
        XCTAssertEqual(CommandInput.classify(m), .magnet(URL(string: m)!))
    }

    func test_classify_bareHostIsSearch() {
        XCTAssertEqual(CommandInput.classify("example.com"), .search("example.com"))
    }

    func test_classify_localTorrentFile() {
        XCTAssertEqual(CommandInput.classify("/Users/me/Downloads/sintel.torrent"),
                       .torrentFile(URL(fileURLWithPath: "/Users/me/Downloads/sintel.torrent")))
    }

    // MARK: detection

    private func result(total: Int64?, ranges: Bool) -> RangeProbeResult {
        RangeProbeResult(totalBytes: total, acceptsRanges: ranges, etag: nil, lastModified: nil,
                         contentDispositionFilename: nil, suggestedFilename: nil, mimeType: nil)
    }

    private func settle(_ model: CommandBarModel) async {
        for _ in 0..<50 {
            if case .detecting = model.phase { try? await Task.sleep(for: .milliseconds(10)) } else { return }
        }
    }

    func test_link_probesAfterDebounce_andReportsTypeSizeResumable() async {
        let model = CommandBarModel(probe: { _ in self.result(total: 3_900_000_000, ranges: true) },
                                    defaultThreads: { 16 }, debounce: .zero)
        let url = URL(string: "https://cdimage.debian.org/debian-13.2-arm64-DVD-1.iso")!
        model.text = url.absoluteString
        model.textChanged()
        XCTAssertEqual(model.phase, .detecting(url))
        await settle(model)
        XCTAssertEqual(model.phase, .detected(url, LinkDetection(typeLabel: "ISO", sizeText: "3.9 GB",
                                                                 resumable: true, connections: 16)))
    }

    func test_changingText_cancelsTheOldProbe() async {
        let probed = ProbeLog()
        let model = CommandBarModel(probe: { url in
            await probed.add(url)
            return self.result(total: 10, ranges: false)
        }, defaultThreads: { 8 }, debounce: .milliseconds(80))
        model.text = "https://a.example.com/one.zip"
        model.textChanged()
        model.text = "https://a.example.com/two.zip"
        model.textChanged()
        try? await Task.sleep(for: .milliseconds(300))
        let urls = await probed.urls
        XCTAssertEqual(urls.map(\.lastPathComponent), ["two.zip"])
        XCTAssertEqual(model.phase, .detected(URL(string: "https://a.example.com/two.zip")!,
                                              LinkDetection(typeLabel: "ZIP", sizeText: "10 bytes",
                                                            resumable: false, connections: 1)))
    }

    func test_probeFailure_isUnreachable_butStillAddable() async {
        let model = CommandBarModel(probe: { _ in throw URLError(.cannotFindHost) },
                                    defaultThreads: { 8 }, debounce: .zero)
        let url = URL(string: "https://nowhere.invalid/file.bin")!
        model.text = url.absoluteString
        model.textChanged()
        await settle(model)
        XCTAssertEqual(model.phase, .unreachable(url))
        XCTAssertEqual(model.addableURL, url)
    }

    func test_mediaURL_isDetectedAsVideo_withoutProbing() async {
        let model = CommandBarModel(probe: { _ in XCTFail("probed a media URL"); throw URLError(.badURL) },
                                    defaultThreads: { 8 }, debounce: .zero)
        let url = URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")!
        model.text = url.absoluteString
        model.textChanged()
        XCTAssertEqual(model.phase, .detected(url, LinkDetection(typeLabel: "Video", sizeText: nil,
                                                                 resumable: nil, connections: nil)))
    }

    func test_magnet_isDetectedAsTorrent_withoutProbing() {
        let model = CommandBarModel(probe: { _ in XCTFail("probed a magnet"); throw URLError(.badURL) },
                                    defaultThreads: { 8 }, debounce: .zero)
        let m = "magnet:?xt=urn:btih:9f2c0000000000000000000000000000000000aa&dn=sintel"
        model.text = m
        model.textChanged()
        XCTAssertEqual(model.phase, .detected(URL(string: m)!, LinkDetection(typeLabel: "Torrent", sizeText: nil,
                                                                             resumable: nil, connections: nil)))
        XCTAssertEqual(model.addableURL, URL(string: m)!)
    }

    func test_searchQuery_isEmptyWhileALinkIsTyped() {
        let model = CommandBarModel(probe: { _ in self.result(total: 1, ranges: true) },
                                    defaultThreads: { 8 }, debounce: .seconds(10))
        model.text = "moby"
        model.textChanged()
        XCTAssertEqual(model.phase, .searching)
        XCTAssertEqual(model.searchQuery, "moby")
        model.text = "https://example.com/moby.epub"
        model.textChanged()
        XCTAssertEqual(model.searchQuery, "")
        model.text = ""
        model.textChanged()
        XCTAssertEqual(model.phase, .idle)
        XCTAssertNil(model.addableURL)
    }
}

private actor ProbeLog {
    private(set) var urls: [URL] = []
    func add(_ url: URL) { urls.append(url) }
}
