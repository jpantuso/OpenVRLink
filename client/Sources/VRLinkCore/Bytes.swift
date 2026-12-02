// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// Little-endian byte packing utilities. All values on the SVL wire are little-endian.

public typealias Bytes = [UInt8]
/// Zero-copy slice of a `Bytes` array that shares the underlying buffer.
/// Slices preserve the parent array's indices, so index calculations must
/// offset from `startIndex` (as `integer(at:)` does).
public typealias ByteSlice = ArraySlice<UInt8>

public struct ByteReader {
    public let bytes: Bytes
    public var offset: Int

    public init(_ bytes: Bytes, at offset: Int = 0) {
        self.bytes = bytes
        self.offset = offset
    }

    public var remaining: Int { bytes.count - offset }

    public mutating func integer<T: FixedWidthInteger>(_ type: T.Type = T.self) -> T {
        let value: T = bytes.integer(at: offset)
        offset += MemoryLayout<T>.size
        return value
    }

    public mutating func float() -> Float { Float(bitPattern: integer(UInt32.self)) }
    public mutating func double() -> Double { Double(bitPattern: integer(UInt64.self)) }

    public mutating func take(_ count: Int) -> Bytes {
        guard count > 0, offset >= 0, offset <= bytes.count else { return [] }
        let end = min(offset + count, bytes.count)
        defer { offset = end }
        return Bytes(bytes[offset..<end])
    }

    public mutating func skip(_ count: Int) { offset += count }
}

public extension RandomAccessCollection where Element == UInt8, Index == Int {
    /// Reads a little-endian integer `offset` bytes from `startIndex`.
    /// Out-of-bounds bytes read as zero so truncated messages zero-pad instead of trapping.
    @inlinable
    func integer<T: FixedWidthInteger>(at offset: Int) -> T {
        guard offset >= 0 else { return 0 }
        let size = MemoryLayout<T>.size
        if offset + size <= count,
           let fast: T = withContiguousStorageIfAvailable({ buf in
               guard let base = buf.baseAddress else { return 0 }
               return T(littleEndian: UnsafeRawPointer(base).loadUnaligned(fromByteOffset: offset, as: T.self))
           }) {
            return fast
        }
        var value: T = 0
        for index in 0..<size where offset + index < count {
            value |= T(truncatingIfNeeded: self[startIndex + offset + index]) << T(index * 8)
        }
        return value
    }

    @inlinable
    func float(at offset: Int) -> Float { Float(bitPattern: integer(at: offset) as UInt32) }
}

public extension Array where Element == UInt8 {
    mutating func append<T: FixedWidthInteger>(integer value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }

    mutating func append(float value: Float) { append(integer: value.bitPattern) }
    mutating func append(double value: Double) { append(integer: value.bitPattern) }
    mutating func append(zeros count: Int) { append(contentsOf: Bytes(repeating: 0, count: count)) }

    /// Copies an RGBA8 pixel buffer into `destination` in a single pass, optionally swizzling R and B
    /// to BGRA8 without reading back from uncached/write-combining GPU staging memory.
    func copyRGBA8(into destination: UnsafeMutableRawPointer, swapRedBlue: Bool) {
        withUnsafeBytes { src in
            guard let srcBase = src.baseAddress, !src.isEmpty else { return }
            if !swapRedBlue {
                destination.copyMemory(from: srcBase, byteCount: src.count)
                return
            }
            let pixelCount = src.count / 4
            let dst32 = destination.assumingMemoryBound(to: UInt32.self)
            for i in 0..<pixelCount {
                let px = srcBase.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)
                dst32[i] = (px & 0xFF00_FF00) | ((px & 0x00FF_0000) >> 16) | ((px & 0x0000_00FF) << 16)
            }
        }
    }

    /// Appends a UTF-8 string into a fixed-size, null-padded field.
    mutating func append(text: String, fieldSize: Int) {
        var field = Bytes(text.utf8.prefix(fieldSize - 1))
        field.append(zeros: fieldSize - field.count)
        append(contentsOf: field)
    }

    var hex: String { map { String(format: "%02x", $0) }.joined() }

    init?(hex: String) {
        let digits = Array(hex.utf8)
        guard digits.count % 2 == 0 else { return nil }
        var out = Bytes()
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[index..<index + 2], as: UTF8.self), radix: 16)
            else { return nil }
            out.append(byte)
        }
        self = out
    }
}
