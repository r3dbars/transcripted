import Foundation

/// Measures and buckets the on-disk size of the capture library.
///
/// Retained meeting audio defaults to `AudioRetentionWindow.never`, so a busy
/// user's library grows without bound and nothing in the app ever says so. A
/// once-per-launch measurement (reported next to the retention setting) makes
/// that growth visible in the event log instead of being discovered only when
/// the disk fills.
enum CaptureLibrarySize {
    /// Measures the three capture folders from one library-root snapshot.
    /// Unrelated root contents and symlinked folders are excluded. Missing
    /// optional capture folders contribute zero. An unavailable root or a cancelled
    /// scan returns nil, so a partial inventory never supplies a size bucket.
    static func measureCaptureBytes(at root: URL, fileManager: FileManager = .default) -> Int64? {
        guard !Task.isCancelled else { return nil }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let rootValues = try? root.resourceValues(forKeys: keys),
              rootValues.isDirectory == true, rootValues.isSymbolicLink != true else { return nil }
        let directories = [
            FileManager.meetingsDirectory(in: root),
            FileManager.dictationsDirectory(in: root),
            FileManager.writingDirectory(in: root),
        ]
        var total: Int64 = 0
        for directory in directories {
            guard !Task.isCancelled else { return nil }
            guard fileManager.fileExists(atPath: directory.path) else { continue }
            guard let values = try? directory.resourceValues(forKeys: keys) else { return nil }
            if values.isSymbolicLink == true { continue }
            guard values.isDirectory == true,
                  let bytes = measureBytes(at: directory, fileManager: fileManager) else { return nil }
            total += bytes
        }
        return Task.isCancelled ? nil : total
    }

    /// Sum of regular-file sizes under `url`, skipping symlinks so a linked
    /// external folder is never double-counted or traversed. Returns nil when
    /// the directory cannot be enumerated.
    static func measureBytes(at url: URL, fileManager: FileManager = .default) -> Int64? {
        guard !Task.isCancelled else { return nil }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) else {
            return nil
        }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard !Task.isCancelled else { return nil }
            guard let values = try? fileURL.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            ) else { continue }
            if values.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            guard values.isRegularFile == true, let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return Task.isCancelled ? nil : total
    }

    /// Coarse size bucket safe for telemetry — never the exact byte count.
    static func bucketLabel(forBytes bytes: Int64) -> String {
        let gigabyte: Int64 = 1024 * 1024 * 1024
        switch bytes {
        case ..<(gigabyte): return "under_1gb"
        case ..<(5 * gigabyte): return "1_5gb"
        case ..<(20 * gigabyte): return "5_20gb"
        case ..<(50 * gigabyte): return "20_50gb"
        default: return "over_50gb"
        }
    }
}
