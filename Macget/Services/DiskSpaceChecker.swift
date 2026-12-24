import Foundation

enum DiskSpaceChecker {
    /// Free space in bytes on the volume that contains `url`, counting what
    /// macOS can free up. Returns nil if the system can't tell us.
    static func availableBytes(at url: URL) -> Int64? {
        let dirURL = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
        let important = try? dirURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        let plain = try? dirURL.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return available(important: important?.volumeAvailableCapacityForImportantUsage,
                         plain: plain?.volumeAvailableCapacity.map(Int64.init))
    }

    /// macOS answers 0 for important usage on volumes other than the startup
    /// disk, and when the service that works it out fails.
    static func available(important: Int64?, plain: Int64?) -> Int64? {
        if let important, important > 0 { return important }
        return plain
    }
}
