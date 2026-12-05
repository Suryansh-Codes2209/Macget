import XCTest
@testable import Macget

/// The 64 hairline ticks under the hero: which parts of the file have landed
/// and where workers are writing right now.
final class PieceTicksTests: XCTestCase {

    /// `n` equal segments over a `size`-byte file.
    private func segments(_ n: Int, size: Int64, written: (Int) -> Int64 = { _ in 0 },
                          active: Set<Int> = []) -> [SegmentInfo] {
        let per = size / Int64(n)
        return (0..<n).map { i in
            let start = Int64(i) * per
            let chunk = Chunk(startByte: start, endByte: start + per - 1, bytesWritten: written(i))
            return SegmentInfo(chunk: chunk, isActive: active.contains(i))
        }
    }

    func test_noSegments_fallsBackToFraction() {
        let ticks = PieceTicks.reduce(segments: nil, fraction: 0.5)
        XCTAssertEqual(ticks.count, 64)
        XCTAssertEqual(ticks.filter { $0 == .landed }.count, 32)
        XCTAssertEqual(Array(ticks.prefix(32)), Array(repeating: .landed, count: 32))
        XCTAssertFalse(ticks.contains(.active))
        XCTAssertEqual(PieceTicks.reduce(segments: [], fraction: 1).filter { $0 == .landed }.count, 64)
    }

    func test_reducesManySegmentsTo64Buckets() {
        let segs = segments(256, size: 256 * 1024, written: { $0 < 128 ? 1024 : 0 })
        let ticks = PieceTicks.reduce(segments: segs, fraction: 0.5)
        XCTAssertEqual(ticks.count, 64)
        XCTAssertEqual(Array(ticks.prefix(32)), Array(repeating: .landed, count: 32))
        XCTAssertEqual(Array(ticks.suffix(32)), Array(repeating: .empty, count: 32))
    }

    func test_bucketIsLanded_onlyWhenAllItsSegmentsAreComplete() {
        // 128 segments: bucket 0 holds segments 0 and 1.
        let segs = segments(128, size: 128 * 1000, written: { $0 == 0 ? 1000 : ($0 == 1 ? 500 : 0) })
        let ticks = PieceTicks.reduce(segments: segs, fraction: 0.01)
        XCTAssertEqual(ticks[0], .empty)
        let done = segments(128, size: 128 * 1000, written: { $0 < 2 ? 1000 : 0 })
        XCTAssertEqual(PieceTicks.reduce(segments: done, fraction: 0.02)[0], .landed)
    }

    func test_inFlightSegment_marksItsBucketActive() {
        let segs = segments(64, size: 64 * 1000, written: { $0 == 10 ? 400 : 0 }, active: [10])
        let ticks = PieceTicks.reduce(segments: segs, fraction: 0.01)
        XCTAssertEqual(ticks[10], .active)
        XCTAssertEqual(ticks.filter { $0 == .active }.count, 1)
    }

    func test_fewerSegmentsThanTicks_stretches() {
        let segs = segments(4, size: 4000, written: { $0 == 0 ? 1000 : 0 })
        let ticks = PieceTicks.reduce(segments: segs, fraction: 0.25)
        XCTAssertEqual(Array(ticks.prefix(16)), Array(repeating: .landed, count: 16))
        XCTAssertEqual(Array(ticks.suffix(48)), Array(repeating: .empty, count: 48))
    }
}
