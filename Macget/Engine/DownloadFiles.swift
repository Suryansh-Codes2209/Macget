import Foundation
import os

/// The steps around a transfer that don't depend on which engine moves the
/// bytes: naming, disk space, trusting a partial file, and moving the finished
/// file into place. Used by `RustDownloadJob`.
enum DownloadFiles {

    // MARK: Before the transfer

    /// Prefer the server's filename over the URL guess (signed/CDN links have
    /// junk paths), unless the user explicitly named the file. Then backfill a
    /// missing extension from the MIME type. Must happen before the partial is
    /// opened: `partialFileURL` derives from `filename`.
    static func applyServerName(_ download: inout Download, contentDispositionFilename: String?, mimeType: String?) {
        if !download.userSpecifiedFilename, let name = contentDispositionFilename {
            download.filename = FilenameResolver.sanitize(name)
        }
        download.filename = FilenameResolver.ensuringExtension(download.filename, mimeType: mimeType)
    }

    /// Throws `insufficientDiskSpace` when the rest of the file doesn't fit. A
    /// resume needs room only for what's left, but recorded progress counts only
    /// if its partial is really there (see `reconcilePartial`).
    static func checkDiskSpace(_ download: Download, total: Int64) throws {
        let alreadyWritten = fileSize(at: download.partialFileURL) == total ? download.bytesDownloaded : 0
        if let available = DiskSpaceChecker.availableBytes(at: download.destinationFolder),
           let required = preflightDiskShortfall(total: total, alreadyWritten: alreadyWritten, available: available) {
            throw DownloadFileError.insufficientDiskSpace(required: required, available: available)
        }
    }

    /// Bytes still needed when they don't fit in 95% of free space, else nil.
    static func preflightDiskShortfall(total: Int64, alreadyWritten: Int64, available: Int64) -> Int64? {
        let needed = max(0, total - max(0, alreadyWritten))
        return needed > Int64(Double(available) * 0.95) ? needed : nil
    }

    /// Mid-download check: another process can fill the volume. Nil while the
    /// rest still fits, else the error to pause the download with.
    static func runningOutOfSpace(_ download: Download) -> DownloadFileError? {
        guard let total = download.totalBytes else { return nil }  // unknown size: nothing to compare
        let remaining = max(0, total - download.bytesDownloaded)
        guard remaining > 0,
              let available = DiskSpaceChecker.availableBytes(at: download.destinationFolder),
              remaining > Int64(Double(available) * 0.98) else { return nil }
        Log.engine.warning("Low disk for \(download.filename): need \(remaining) more bytes, \(available) free. Pausing.")
        return .insufficientDiskSpace(required: remaining, available: available)
    }

    enum PartialState { case usable, alreadyFinished }

    /// Recorded progress is only real if the partial holding it is still there.
    /// A missing (or wrong-sized) partial would be recreated as a sparse file of
    /// zeros that the chunk records claim is downloaded, so those records reset.
    ///
    /// `alreadyFinished`: the file was moved into place but the state write was
    /// lost (crash/force-quit between the move and the save). Adopt it rather
    /// than "completing" a zero-filled "(2)" copy.
    static func reconcilePartial(_ download: inout Download, total: Int64) -> PartialState {
        guard download.bytesDownloaded > 0 else { return .usable }
        let partialSize = fileSize(at: download.partialFileURL)
        let name = download.filename  // log messages can't capture an inout
        guard partialSize != total else { return .usable }
        if partialSize == nil,
           download.chunks.allSatisfy(\.isComplete),
           fileSize(at: download.destinationURL) == total {
            Log.engine.info("\(name) is already at its destination — marking completed.")
            return .alreadyFinished
        }
        Log.engine.warning("Partial for \(name) is missing or the wrong size — re-downloading its recorded progress.")
        try? FileManager.default.removeItem(at: download.partialFileURL)
        for i in download.chunks.indices { download.chunks[i].bytesWritten = 0 }
        return .usable
    }

    /// Waits until everything written to the partial so far is on the disk, so
    /// records taken before this call never claim bytes a power cut can lose.
    /// Uses its own descriptor and a background queue, so the engine's writes
    /// carry on meanwhile. False when the partial isn't there (any more).
    static func flushPartial(_ download: Download) async -> Bool {
        let path = download.partialFileURL.path
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let fd = open(path, O_RDONLY)
                guard fd >= 0 else { return continuation.resume(returning: false) }
                defer { close(fd) }
                continuation.resume(returning: fsync(fd) == 0)
            }
        }
    }

    static func fileSize(at url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return nil }
        return size.int64Value
    }

    // MARK: After the transfer

    /// Verifies the finished partial, moves it to its final name (in a
    /// type-based subfolder when `autoSortByType`) and marks the download
    /// completed. Throws without touching the status; a checksum mismatch leaves
    /// the partial in place for inspection rather than handing the user a
    /// silently-wrong file.
    static func finalize(_ download: inout Download, autoSortByType: Bool) throws {
        try verifyChecksum(download, at: download.partialFileURL)
        let folder = destinationFolder(for: download, autoSortByType: autoSortByType)
        let finalURL = FilenameResolver.uniqueURL(in: folder, preferredName: download.filename)
        do {
            if FileManager.default.fileExists(atPath: finalURL.path) {
                try FileManager.default.removeItem(at: finalURL)
            }
            try FileManager.default.moveItem(at: download.partialFileURL, to: finalURL)
        } catch {
            throw DownloadFileError.finalizeFailed(error.localizedDescription)
        }
        // Keep destinationFolder/filename consistent so destinationURL (Open /
        // Reveal) points at the real location after categorization.
        download.destinationFolder = folder
        download.filename = finalURL.lastPathComponent
        download.completedAt = Date()
        markCompleted(&download)
    }

    /// Completes a download whose file `reconcilePartial` found in place.
    static func adoptFinishedFile(_ download: inout Download) throws {
        try verifyChecksum(download, at: download.destinationURL)
        download.completedAt = download.completedAt ?? Date()
        markCompleted(&download)
    }

    private static func markCompleted(_ download: inout Download) {
        download.status = .completed
        download.error = nil
        collapseChunks(&download)
    }

    private static func verifyChecksum(_ download: Download, at url: URL) throws {
        guard let expected = download.expectedChecksum, let algorithm = download.checksumAlgorithm else { return }
        try ChecksumVerifier.verify(fileAt: url, expectedHex: expected, algorithm: algorithm)
    }

    /// Replace the per-piece array with a single complete chunk once the file has
    /// been finalized.
    ///
    /// The pieces only exist to drive resume, and a finished download can't
    /// resume. Keeping up to 512 of them forever costs ~33 KB
    /// of JSON *per completed download* in a queue file the store rewrites whole.
    /// The replacement preserves `bytesDownloaded` exactly — it's derived by
    /// summing `bytesWritten`, so the collapsed chunk has to carry the same total.
    private static func collapseChunks(_ download: inout Download) {
        guard download.chunks.count > 1 else { return }
        let total = download.bytesDownloaded
        guard total > 0 else { return }
        download.chunks = [Chunk(startByte: 0, endByte: total - 1, bytesWritten: total)]
    }

    /// The type-based subfolder when auto-sort is on and the file has a known
    /// category, else the destination root (also when it can't be created).
    private static func destinationFolder(for download: Download, autoSortByType: Bool) -> URL {
        guard autoSortByType, let sub = CategoryFolder.subfolder(for: download.filename) else {
            return download.destinationFolder
        }
        let folder = download.destinationFolder.appendingPathComponent(sub, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        } catch {
            Log.engine.warning("Auto-sort: couldn't create \(sub, privacy: .public), using root: \(error.localizedDescription)")
            return download.destinationFolder
        }
    }
}

enum DownloadFileError: Error, LocalizedError {
    case insufficientDiskSpace(required: Int64, available: Int64)
    case finalizeFailed(String)

    var errorDescription: String? {
        switch self {
        case .insufficientDiskSpace(let r, let a):
            return "Not enough disk space. Need \(r) bytes, have \(a)."
        case .finalizeFailed(let s):
            return "Could not move file to destination: \(s)"
        }
    }
}
