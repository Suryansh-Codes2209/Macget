import XCTest
@testable import Macget

/// HEAD -> 405, GET -> 200 (Range ignored) whose body never finishes.
final class EndlessBodyURLProtocol: URLProtocol {
    nonisolated(unsafe) static let tally = RequestTally()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if request.httpMethod == "HEAD" {
            Self.tally.recordHead()
            let resp = HTTPURLResponse(url: request.url!, statusCode: 405, httpVersion: "HTTP/1.1", headerFields: [:])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        Self.tally.recordGet()
        let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Length": "92000000000"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 0, count: 65536))
        // never finishes: a 92 GB body is still arriving
    }
    override func stopLoading() {}
}

final class StuckReproTests: XCTestCase {

    private func stubSession(_ cls: AnyClass) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [cls]
        return URLSession(configuration: config)
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macget-stuck-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// H4: HEAD rejected + server ignores Range -> the probe buffers the whole body.
    func test_H4_probeDoesNotWaitForWholeBodyWhenRangeIgnored() async throws {
        EndlessBodyURLProtocol.tally.reset()
        let session = stubSession(EndlessBodyURLProtocol.self)
        let done = expectation(description: "probe returns")
        let task = Task {
            let r = try? await RangeProbe.probe(url: URL(string: "https://example.com/big.iso")!, session: session)
            print("H4 probe result total=\(String(describing: r?.totalBytes)) ranges=\(String(describing: r?.acceptsRanges))")
            done.fulfill()
        }
        let result = await XCTWaiter().fulfillment(of: [done], timeout: 5)
        print("H4 head=\(EndlessBodyURLProtocol.tally.headCount) get=\(EndlessBodyURLProtocol.tally.getCount)")
        task.cancel()
        XCTAssertEqual(result, .completed, "probe still waiting on the response body after 5 s")
    }
}
