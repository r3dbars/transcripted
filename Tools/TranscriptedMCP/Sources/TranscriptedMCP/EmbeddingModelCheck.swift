import CryptoKit
import Darwin
import Foundation

enum EmbeddingModelCheckFailure: Error, Equatable {
    case missing
    /// Not a regular file of the pinned size with the GGUF magic.
    case invalid
    /// Right size, wrong bytes. Carries the size and mtime of the file that
    /// failed, so the failure is remembered for that file only.
    case checksumMismatch(EmbeddingFileStamp)
}

/// The model opened read-only and checked for type, size and magic, not
/// yet hashed. The supervisor starts watching `descriptor` before hashing.
struct EmbeddingOpenedModel {
    let descriptor: Int32
    let device: Int64
    let inode: UInt64
    let stamp: EmbeddingFileStamp
}

/// An open, read-only descriptor on the model whose bytes matched the pin.
/// The server is handed this descriptor, so it reads the inode that was
/// hashed, not whatever the path points to later.
struct EmbeddingVerifiedModel {
    let descriptor: Int32
    let device: Int64
    let inode: UInt64
}

enum EmbeddingModelCheck {
    /// Opens the model without following symlinks and checks type, size and
    /// GGUF magic.
    static func open(layout: EmbeddingLayout) throws -> EmbeddingOpenedModel {
        let descriptor = Darwin.open(layout.modelURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw EmbeddingModelCheckFailure.missing }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              Int64(info.st_size) == layout.pin.bytes,
              hasGGUFMagic(descriptor) else {
            close(descriptor)
            throw EmbeddingModelCheckFailure.invalid
        }
        return EmbeddingOpenedModel(descriptor: descriptor, device: Int64(info.st_dev), inode: UInt64(info.st_ino),
                                    stamp: EmbeddingFileStamp(info))
    }

    /// The full SHA-256 against the pin. On a mismatch the descriptor is
    /// closed and the file is left alone: the app owns it.
    static func verify(_ opened: EmbeddingOpenedModel, layout: EmbeddingLayout) throws -> EmbeddingVerifiedModel {
        guard let digest = sha256(descriptor: opened.descriptor, size: layout.pin.bytes),
              digest == layout.pin.sha256.lowercased() else {
            close(opened.descriptor)
            throw EmbeddingModelCheckFailure.checksumMismatch(opened.stamp)
        }
        guard lseek(opened.descriptor, 0, SEEK_SET) == 0 else {
            close(opened.descriptor)
            throw EmbeddingModelCheckFailure.invalid
        }
        return EmbeddingVerifiedModel(descriptor: opened.descriptor, device: opened.device, inode: opened.inode)
    }

    static func openVerified(layout: EmbeddingLayout) throws -> EmbeddingVerifiedModel {
        try verify(open(layout: layout), layout: layout)
    }

    private static func hasGGUFMagic(_ descriptor: Int32) -> Bool {
        var magic = [UInt8](repeating: 0, count: 4)
        return pread(descriptor, &magic, 4, 0) == 4 && magic == [0x47, 0x47, 0x55, 0x46]
    }

    /// SHA-256 with `pread` in 4 MB chunks (the file offset is untouched).
    static func sha256(descriptor: Int32, size: Int64) -> String? {
        let chunk = 4 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buffer.deallocate() }
        var hash = SHA256()
        var offset: Int64 = 0
        while offset < size {
            let count = pread(descriptor, buffer, min(chunk, Int(size - offset)), off_t(offset))
            guard count > 0 else { return nil }
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: count))
            offset += Int64(count)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
