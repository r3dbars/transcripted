// DictationStoragePaths.swift
// Capture-library-backed storage layout for dictation markdown exports.

import Darwin
import Foundation

enum DictationStoragePaths {
    /// Root: <capture-library>/dictations/
    static var root: URL {
        FileManager.default.dictationSupportDir
    }

    /// Dictation captures live directly in the dictations folder.
    static var transcriptsFolder: URL {
        root
    }
}

/// Bulk POSIX directory scanners for `Dictations_*.md` day files.
/// Avoids per-file `NSURL`/`URLResourceValues` allocations when libraries hold
/// thousands of day files.
enum DictationDayFileBulkScanner {
    struct Entry {
        let name: String
        let path: String
        let modifiedAt: Date
        let size: Int
    }

    /// Splits `content` on raw UTF-8 LF (`0x0A`) bytes, preserving CRLF (`\r\n`)
    /// boundaries identically to `components(separatedBy: "\n")` without
    /// Swift extended-grapheme-cluster coalescing or `String` array allocations.
    static func splitUTF8Lines(_ content: String) -> [Substring] {
        var lines: [Substring] = []
        let utf8 = content.utf8
        var start = utf8.startIndex
        var i = start
        let end = utf8.endIndex
        while i < end {
            if utf8[i] == 0x0A {
                lines.append(content[start..<i])
                utf8.formIndex(after: &i)
                start = i
            } else {
                utf8.formIndex(after: &i)
            }
        }
        lines.append(content[start..<end])
        return lines
    }

    static func scanFilenames(in folder: URL, prefix: String) -> [String]? {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
            | UInt32(ATTR_CMN_NAME)
            | UInt32(ATTR_CMN_FLAGS)

        let bufferSize = 64 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buffer.deallocate() }
        let minHeader = MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size

        var names: [String] = []
        while true {
            if Task.isCancelled { return [] }
            let count = getattrlistbulk(fd, &attrList, buffer, bufferSize, 0)
            if count == 0 { break }
            if count < 0 { return nil }

            var consumed = 0
            for _ in 0..<count {
                guard consumed + minHeader <= bufferSize else { return nil }
                let entryPtr = buffer.advanced(by: consumed)
                let entryLength = Int(entryPtr.loadUnaligned(as: UInt32.self))
                guard entryLength >= minHeader, consumed + entryLength <= bufferSize else { return nil }
                defer { consumed += entryLength }

                var offset = MemoryLayout<UInt32>.size
                let returned = entryPtr.loadUnaligned(fromByteOffset: offset, as: attribute_set_t.self)
                offset += MemoryLayout<attribute_set_t>.size

                var name = ""
                if (returned.commonattr & UInt32(ATTR_CMN_NAME)) != 0 {
                    guard offset + MemoryLayout<attrreference_t>.size <= entryLength else { return nil }
                    let nameRef = entryPtr.loadUnaligned(fromByteOffset: offset, as: attrreference_t.self)
                    let nameStart = offset + Int(nameRef.attr_dataoffset)
                    let nameLen = Int(nameRef.attr_length)
                    guard nameRef.attr_dataoffset >= 0, nameLen > 0, nameStart >= offset, nameStart + nameLen <= entryLength else {
                        return nil
                    }
                    let slice = UnsafeBufferPointer(
                        start: entryPtr.advanced(by: nameStart).assumingMemoryBound(to: UInt8.self),
                        count: nameLen
                    )
                    let nulCount = slice.firstIndex(of: 0) ?? nameLen
                    name = String(decoding: slice[..<nulCount], as: UTF8.self)
                    offset += MemoryLayout<attrreference_t>.size
                }

                var flags: UInt32 = 0
                if (returned.commonattr & UInt32(ATTR_CMN_FLAGS)) != 0 {
                    guard offset + MemoryLayout<UInt32>.size <= entryLength else { return nil }
                    flags = entryPtr.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                }

                guard (flags & UInt32(UF_HIDDEN)) == 0,
                      !name.isEmpty,
                      name.utf8.first != UInt8(ascii: "."),
                      name.hasPrefix(prefix),
                      name.hasSuffix(".md") else { continue }
                names.append(name)
            }
        }
        return names
    }

    static func scanEntries(in folder: URL, prefix: String) -> [Entry]? {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        let standardizedDir = folder.standardizedFileURL.path
        let pathPrefix = standardizedDir.hasSuffix("/") ? standardizedDir : standardizedDir + "/"

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
            | UInt32(ATTR_CMN_NAME)
            | UInt32(ATTR_CMN_OBJTYPE)
            | UInt32(ATTR_CMN_MODTIME)
            | UInt32(ATTR_CMN_FLAGS)
        attrList.fileattr = UInt32(ATTR_FILE_DATALENGTH)

        let bufferSize = 64 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buffer.deallocate() }
        let minHeader = MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size

        var results: [Entry] = []
        let epochDelta = Date.timeIntervalBetween1970AndReferenceDate

        while true {
            if Task.isCancelled { return [] }
            let count = getattrlistbulk(fd, &attrList, buffer, bufferSize, 0)
            if count == 0 { break }
            if count < 0 { return nil }

            var consumed = 0
            for _ in 0..<count {
                guard consumed + minHeader <= bufferSize else { return nil }
                let entryPtr = buffer.advanced(by: consumed)
                let entryLength = Int(entryPtr.loadUnaligned(as: UInt32.self))
                guard entryLength >= minHeader, consumed + entryLength <= bufferSize else { return nil }
                defer { consumed += entryLength }

                var offset = MemoryLayout<UInt32>.size
                let returned = entryPtr.loadUnaligned(fromByteOffset: offset, as: attribute_set_t.self)
                offset += MemoryLayout<attribute_set_t>.size

                var name = ""
                if (returned.commonattr & UInt32(ATTR_CMN_NAME)) != 0 {
                    guard offset + MemoryLayout<attrreference_t>.size <= entryLength else { return nil }
                    let nameRef = entryPtr.loadUnaligned(fromByteOffset: offset, as: attrreference_t.self)
                    let nameStart = offset + Int(nameRef.attr_dataoffset)
                    let nameLen = Int(nameRef.attr_length)
                    guard nameRef.attr_dataoffset >= 0, nameLen > 0, nameStart >= offset, nameStart + nameLen <= entryLength else {
                        return nil
                    }
                    let slice = UnsafeBufferPointer(
                        start: entryPtr.advanced(by: nameStart).assumingMemoryBound(to: UInt8.self),
                        count: nameLen
                    )
                    let nulCount = slice.firstIndex(of: 0) ?? nameLen
                    name = String(decoding: slice[..<nulCount], as: UTF8.self)
                    offset += MemoryLayout<attrreference_t>.size
                }

                var objType: UInt32 = 0
                if (returned.commonattr & UInt32(ATTR_CMN_OBJTYPE)) != 0 {
                    guard offset + MemoryLayout<UInt32>.size <= entryLength else { return nil }
                    objType = entryPtr.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                    offset += MemoryLayout<UInt32>.size
                }

                var modTime: timespec?
                if (returned.commonattr & UInt32(ATTR_CMN_MODTIME)) != 0 {
                    guard offset + MemoryLayout<timespec>.size <= entryLength else { return nil }
                    modTime = entryPtr.loadUnaligned(fromByteOffset: offset, as: timespec.self)
                    offset += MemoryLayout<timespec>.size
                }

                var flags: UInt32 = 0
                if (returned.commonattr & UInt32(ATTR_CMN_FLAGS)) != 0 {
                    guard offset + MemoryLayout<UInt32>.size <= entryLength else { return nil }
                    flags = entryPtr.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                    offset += MemoryLayout<UInt32>.size
                }

                var dataLength: Int64 = 0
                if (returned.fileattr & UInt32(ATTR_FILE_DATALENGTH)) != 0 {
                    guard offset + MemoryLayout<Int64>.size <= entryLength else { return nil }
                    dataLength = entryPtr.loadUnaligned(fromByteOffset: offset, as: Int64.self)
                }

                guard (flags & UInt32(UF_HIDDEN)) == 0,
                      !name.isEmpty,
                      name.utf8.first != UInt8(ascii: "."),
                      name.hasPrefix(prefix),
                      name.hasSuffix(".md") else {
                    continue
                }

                let fullPath = pathPrefix + name
                if objType == UInt32(VREG.rawValue) {
                    guard let modTime else { continue }
                    let modDate = Date(
                        timeIntervalSinceReferenceDate: (Double(modTime.tv_sec) - epochDelta)
                            + Double(modTime.tv_nsec) * 1e-9
                    )
                    results.append(Entry(name: name, path: fullPath, modifiedAt: modDate, size: Int(dataLength)))
                } else if objType == UInt32(VLNK.rawValue) {
                    var targetStat = stat()
                    guard stat(fullPath, &targetStat) == 0,
                          (targetStat.st_mode & S_IFMT) == S_IFREG else {
                        continue
                    }
                    let modDate = Date(
                        timeIntervalSinceReferenceDate: (Double(targetStat.st_mtimespec.tv_sec) - epochDelta)
                            + Double(targetStat.st_mtimespec.tv_nsec) * 1e-9
                    )
                    results.append(Entry(name: name, path: fullPath, modifiedAt: modDate, size: Int(targetStat.st_size)))
                }
            }
        }

        return results
    }

    /// Exact byte match for `^## \d{1,2}:\d{2} [AP]M - .+` without regex overhead.
    static func isEntryHeadingBytes<C: Collection>(_ utf8: C) -> Bool where C.Element == UInt8 {
        var i = utf8.startIndex
        let end = utf8.endIndex
        @inline(__always) func next() -> UInt8? {
            guard i < end else { return nil }
            let b = utf8[i]
            utf8.formIndex(after: &i)
            return b
        }
        @inline(__always) func isDigit(_ b: UInt8) -> Bool { b >= 48 && b <= 57 }

        guard next() == 35, next() == 35, next() == 32 else { return false }
        guard let d1 = next(), isDigit(d1) else { return false }
        guard let b2 = next() else { return false }
        if isDigit(b2) {
            guard next() == 58 else { return false }
        } else if b2 != 58 {
            return false
        }
        guard let m1 = next(), isDigit(m1), let m2 = next(), isDigit(m2) else { return false }
        guard next() == 32 else { return false }
        guard let ap = next(), ap == 65 || ap == 80 else { return false }
        guard next() == 77, next() == 32, next() == 45, next() == 32 else { return false }
        guard let tail = next(), tail != 10 && tail != 13 else { return false }
        return true
    }
}

struct DictationFileStats {
    let entries: Int
    let words: Int
}

final class DictationFileStatsCache: @unchecked Sendable {
    struct Signature: Hashable {
        let path: String
        let modifiedAt: Date
        let size: Int

        init(path: String, modifiedAt: Date, size: Int) {
            self.path = path
            self.modifiedAt = modifiedAt
            self.size = size
        }

        init?(url: URL) {
            let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile != false,
                  let modifiedAt = values.contentModificationDate,
                  let size = values.fileSize else {
                return nil
            }
            self.path = url.standardizedFileURL.path
            self.modifiedAt = modifiedAt
            self.size = size
        }
    }

    private struct Entry {
        let signature: Signature
        let stats: DictationFileStats
    }

    private let lock = NSLock()
    private var entriesByPath: [String: Entry] = [:]
    private var missCount = 0

    var misses: Int {
        lock.lock()
        defer { lock.unlock() }
        return missCount
    }

    func lookupBatch<T>(_ items: [(item: T, signature: Signature)]) -> (hits: [(T, Signature, DictationFileStats)], misses: [(T, Signature)]) {
        var hits: [(T, Signature, DictationFileStats)] = []
        var misses: [(T, Signature)] = []
        hits.reserveCapacity(items.count)
        lock.lock()
        for (item, sig) in items {
            if let cached = entriesByPath[sig.path], cached.signature == sig {
                hits.append((item, sig, cached.stats))
            } else {
                misses.append((item, sig))
            }
        }
        lock.unlock()
        return (hits, misses)
    }

    func storeBatch(_ items: [(Signature, DictationFileStats)]) {
        guard !items.isEmpty else { return }
        lock.lock()
        for (signature, stats) in items {
            entriesByPath[signature.path] = Entry(signature: signature, stats: stats)
        }
        missCount += items.count
        lock.unlock()
    }

    /// Cached stats for `signature`, loading and caching them on a miss.
    /// A nil load (the read stopped early, e.g. on cancel) is returned as nil
    /// and never cached, so partial counts can't stick for the session.
    func stats(for signature: Signature, load: () -> DictationFileStats?) -> DictationFileStats? {
        lock.lock()
        let cached = entriesByPath[signature.path]
        lock.unlock()
        if cached?.signature == signature, let stats = cached?.stats {
            return stats
        }
        guard let stats = load() else { return nil }
        lock.lock()
        entriesByPath[signature.path] = Entry(signature: signature, stats: stats)
        missCount += 1
        lock.unlock()
        return stats
    }

    func prune(keeping paths: Set<String>) {
        lock.lock()
        entriesByPath = entriesByPath.filter { paths.contains($0.key) }
        lock.unlock()
    }

    func reset() {
        lock.lock()
        entriesByPath.removeAll()
        missCount = 0
        lock.unlock()
    }
}
