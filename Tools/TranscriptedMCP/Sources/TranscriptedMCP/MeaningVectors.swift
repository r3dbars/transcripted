import Accelerate
import Foundation

/// Small float-vector helpers for the meaning index. Vectors are stored and
/// compared as unit length, so a dot product is the cosine similarity.
enum VectorMath {
    /// L2-normalized copy. A zero vector is returned unchanged.
    static func normalized(_ v: [Float]) -> [Float] {
        var sum: Float = 0
        for x in v { sum += x * x }
        let norm = sum.squareRoot()
        guard norm > 0 else { return v }
        return v.map { $0 / norm }
    }

    /// Dot product of the common prefix. Equals cosine for unit vectors.
    static func dot(_ a: [Float], _ b: [Float]) -> Float {
        let n = min(a.count, b.count)
        var sum: Float = 0
        var i = 0
        while i < n {
            sum += a[i] * b[i]
            i += 1
        }
        return sum
    }

    /// A vector of exactly `dimensions` finite values with a nonzero length,
    /// normalized; nil for anything else (wrong size, NaN, infinity, zero).
    static func checked(_ v: [Float], dimensions: Int) -> [Float]? {
        guard dimensions > 0, v.count == dimensions, v.allSatisfy(\.isFinite) else { return nil }
        let unit = normalized(v)
        guard unit.contains(where: { $0 != 0 }) else { return nil }
        return unit
    }

    /// Packs a vector as little-endian Float32 for SQLite.
    static func blob(from v: [Float]) -> Data {
        v.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// Unpacks a Float32 blob.
    static func vector(from data: Data) -> [Float] {
        let count = data.count / MemoryLayout<Float>.stride
        guard count > 0 else { return [] }
        return data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self).prefix(count))
        }
    }

    /// `rows` x `dimensions` row-major matrix times `query`: one dot product
    /// per row.
    static func dots(matrix: [Float], rows: Int, dimensions: Int, query: [Float]) -> [Float] {
        guard rows > 0, dimensions > 0, query.count == dimensions, matrix.count >= rows * dimensions else { return [] }
        var out = [Float](repeating: 0, count: rows)
        matrix.withUnsafeBufferPointer { m in
            query.withUnsafeBufferPointer { q in
                out.withUnsafeMutableBufferPointer { o in
                    vDSP_mmul(m.baseAddress!, 1, q.baseAddress!, 1, o.baseAddress!, 1, vDSP_Length(rows), 1, vDSP_Length(dimensions))
                }
            }
        }
        return out
    }
}
