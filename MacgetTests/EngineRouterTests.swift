import XCTest
@testable import Macget

final class EngineRouterTests: XCTestCase {

    private func choose(preferred: HTTPEngine = .rust, url: String = "https://example.com/f.bin", kind: DownloadKind = .httpFile,
                        proxy: ProxyRoute = .direct(perAddress: false), bonding: Bool = false) -> HTTPEngine {
        var download = Download(url: URL(string: url)!, destinationFolder: URL(fileURLWithPath: "/tmp"), filename: "f.bin")
        download.kind = kind
        var settings = AppSettings()
        settings.bonding.enabled = bonding
        return EngineRouter.choose(preferred: preferred, download: download, settings: settings, proxy: proxy)
    }

    func test_swiftUnlessAskedForRust() {
        XCTAssertEqual(choose(preferred: .swift), .swift)
        XCTAssertEqual(choose(), .rust)
        XCTAssertEqual(choose(url: "http://example.com/f.bin"), .rust)
        XCTAssertEqual(choose(url: "HTTPS://example.com/f.bin"), .rust)
    }

    func test_httpProxiesRunOnRust() {
        XCTAssertEqual(choose(proxy: .http(host: "proxy.local", port: 8080, perAddress: false)), .rust)
        XCTAssertEqual(choose(proxy: .direct(perAddress: true)), .rust)
    }

    func test_whatRustCannotDoStaysOnSwift() {
        XCTAssertEqual(choose(proxy: .other), .swift)
        XCTAssertEqual(choose(bonding: true), .swift)
        XCTAssertEqual(choose(url: "ftp://example.com/f.bin"), .swift)
        XCTAssertEqual(choose(kind: .media), .swift)
        XCTAssertEqual(choose(kind: .torrent), .swift)
    }
}
