import Foundation

enum TickState: Equatable { case empty, landed, active }

/// Reduces a download's pieces (up to 512 of them) to the hero's 64 ticks.
///
/// A tick is landed only when every byte it covers is written, and active when
/// a worker's write head is inside it. Without segment data (torrents, media,
/// a download not yet planned) the ticks follow the overall fraction.
enum PieceTicks {
    static func reduce(segments: [SegmentInfo]?, fraction: Double, count: Int = 64) -> [TickState] {
        guard count > 0 else { return [] }
        guard let segments, !segments.isEmpty, segments.allSatisfy({ $0.totalBytes > 0 }),
              let fileEnd = segments.map(\.endByte).max(), let fileStart = segments.map(\.startByte).min()
        else {
            let landed = Int((min(max(fraction, 0), 1) * Double(count)).rounded(.down))
            return (0..<count).map { $0 < landed ? .landed : .empty }
        }

        let total = Double(fileEnd - fileStart + 1)
        func bucketRange(_ b: Int) -> (Int64, Int64) {     // [lo, hi) in bytes
            let lo = fileStart + Int64((Double(b) * total / Double(count)).rounded(.down))
            let hi = fileStart + Int64((Double(b + 1) * total / Double(count)).rounded(.down))
            return (lo, max(hi, lo + 1))
        }
        func bucket(of byte: Int64) -> Int {
            min(count - 1, max(0, Int(Double(byte - fileStart) / total * Double(count))))
        }

        var ticks = [TickState](repeating: .landed, count: count)
        let sorted = segments.sorted { $0.startByte < $1.startByte }
        for b in 0..<count {
            let (lo, hi) = bucketRange(b)
            var covered = true
            for s in sorted where s.startByte < hi && s.endByte + 1 > lo {
                let writtenEnd = s.startByte + s.bytesWritten           // exclusive
                if writtenEnd < min(hi, s.endByte + 1) { covered = false; break }
            }
            ticks[b] = covered ? .landed : .empty
        }
        for s in sorted where s.isActive && !s.isComplete {
            let b = bucket(of: s.startByte + s.bytesWritten)
            if ticks[b] != .landed { ticks[b] = .active }
        }
        return ticks
    }
}
