import XCTest
@testable import Macget

final class EngineRouterTests: XCTestCase {

    private func choose(preferred: HTTPEngine = .rust, url: String = "https://example.com/f.bin", kind: DownloadKind = .httpFile,
                        proxy: ProxyRoute = .direct(perAddress: false)) -> HTTPEngine {
        var download = Download(url: URL(string: url)!, destinationFolder: URL(fileURLWithPath: "/tmp"), filename: "f.bin")
        download.kind = kind
        return EngineRouter.choose(preferred: preferred, download: download, proxy: proxy)
    }

    func test_rustUnlessTheUserWentBack() throws {
        let name = "macget-engine-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(HTTPEngine.preferred(in: defaults), .rust)
        for (value, engine) in [("swift", HTTPEngine.swift), ("rust", .rust), ("nonsense", .rust)] {
            defaults.set(value, forKey: HTTPEngine.defaultsKey)
            XCTAssertEqual(HTTPEngine.preferred(in: defaults), engine, value)
        }
    }

    func test_httpDownloadsRunOnThePreferredEngine() {
        XCTAssertEqual(choose(preferred: .swift), .swift)
        XCTAssertEqual(choose(), .rust)
        XCTAssertEqual(choose(url: "http://example.com/f.bin"), .rust)
        XCTAssertEqual(choose(url: "HTTPS://example.com/f.bin"), .rust)
    }

    func test_httpAndSocksProxiesRunOnRust() {
        XCTAssertEqual(choose(proxy: .socks(host: "proxy.local", port: 1080, perAddress: true)), .rust)
        XCTAssertEqual(choose(proxy: .http(host: "proxy.local", port: 8080, perAddress: false)), .rust)
        XCTAssertEqual(choose(proxy: .direct(perAddress: true)), .rust)
    }

    func test_whatRustCannotDoStaysOnSwift() {
        XCTAssertEqual(choose(proxy: .other), .swift)
        XCTAssertEqual(choose(url: "ftp://example.com/f.bin"), .swift)
        XCTAssertEqual(choose(kind: .media), .swift)
        XCTAssertEqual(choose(kind: .torrent), .swift)
    }
}
