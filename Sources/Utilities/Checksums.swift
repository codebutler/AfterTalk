// Checksums.swift
// Utilities
//
// CRC-32 and Adler-32, used by ZIP, StuffIt 5, PNG and zlib.

/// CRC-32 of IEEE 802.3: reflected polynomial `0xEDB88320`, initial value and final XOR
/// `0xFFFFFFFF` (ISO/IEC 15948 Annex D, RFC 1952 §8).
///
/// Check value: the CRC-32 of the ASCII text `123456789` is `0xCBF43926`.
public struct CRC32: Sendable {
    private static let table: [UInt32] = (0..<256).map { index in
        var c = UInt32(index)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    private var state: UInt32 = 0xFFFF_FFFF

    public init() {}

    /// Add bytes. Data in several parts gives the same result as in one.
    public mutating func update(_ bytes: some Sequence<UInt8>) {
        var crc = state
        for byte in bytes { crc = Self.table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        state = crc
    }

    /// The checksum of the bytes added so far.
    public var value: UInt32 { state ^ 0xFFFF_FFFF }

    /// The checksum of `bytes`.
    public static func checksum(_ bytes: some Sequence<UInt8>) -> UInt32 {
        var crc = CRC32()
        crc.update(bytes)
        return crc.value
    }

    /// The checksum of a PNG chunk, which covers its type and its data (ISO/IEC 15948 §5.3).
    public static func pngChunk(type: some Sequence<UInt8>, data: some Sequence<UInt8>) -> UInt32 {
        var crc = CRC32()
        crc.update(type)
        crc.update(data)
        return crc.value
    }
}

/// Adler-32 of `bytes` (RFC 1950 §8.2 and §9), the trailer of a zlib stream.
public func adler32(_ bytes: some Sequence<UInt8>) -> UInt32 {
    var s1: UInt32 = 1
    var s2: UInt32 = 0
    // The sums of 5552 bytes still fit 32 bits, so the slow remainder can wait that long.
    var pending = 0
    for byte in bytes {
        s1 &+= UInt32(byte)
        s2 &+= s1
        pending += 1
        if pending == 5552 {
            s1 %= 65521
            s2 %= 65521
            pending = 0
        }
    }
    return ((s2 % 65521) << 16) | (s1 % 65521)
}
