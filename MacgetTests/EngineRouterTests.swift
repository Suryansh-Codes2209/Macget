import XCTest
@testable import Macget

final class EngineRouterTests: XCTestCase {

    private func choose(preferred: HTTPEngine = .rust, url: String = "https://example.com/f.bin", kind: DownloadKind = .httpFile,
                        proxy: String? = nil, bonding: Bool = false, systemProxy: Bool = false) -> HTTPEngine {
        var download = Download(url: URL(string: url)!, destinationFolder: URL(fileURLWithPath: "/tmp"), filename: "f.bin")
        download.kind = kind
        var settings = AppSettings()
        settings.proxyHost = proxy
        settings.bonding.enabled = bonding
        return EngineRouter.choose(preferred: preferred, download: download, settings: settings,
                                   systemProxyActive: { _ in systemProxy })
    }

    func test_swiftUnlessAskedForRust() {
        XCTAssertEqual(choose(preferred: .swift), .swift)
        XCTAssertEqual(choose(), .rust)
        XCTAssertEqual(choose(url: "http://example.com/f.bin"), .rust)
        XCTAssertEqual(choose(url: "HTTPS://example.com/f.bin"), .rust)
    }

    func test_whatRustCannotDoStaysOnSwift() {
        XCTAssertEqual(choose(proxy: "proxy.local"), .swift)
        XCTAssertEqual(choose(systemProxy: true), .swift)
        XCTAssertEqual(choose(bonding: true), .swift)
        XCTAssertEqual(choose(url: "ftp://example.com/f.bin"), .swift)
        XCTAssertEqual(choose(kind: .media), .swift)
        XCTAssertEqual(choose(kind: .torrent), .swift)
    }
}
